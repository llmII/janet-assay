# Test Execution Module
#
# Shared test execution code used by all worker types.
# This is the single source of truth for running a test combo.
#
# By centralizing this code, we:
# 1. Eliminate duplication between combo-worker-ext and suite-worker-ext
# 2. Ensure consistent behavior across fiber/thread/subprocess
# 3. Make it easy to update test execution logic in one place

(import spork/path)

#
# Blocked IO for test isolation
#

(def blocked-io
  "Blocked IO table to prevent tests from using stdin/stdout/stderr directly."
  @{:read (fn [& _] (error "Tests cannot read from stdin"))
    :write (fn [& _] (error "Tests cannot write to stdout/stderr - use log-message"))
    :flush (fn [& _] nil)
    :close (fn [& _] nil)})

#
# Memory tracking - loaded on first call to avoid module-level state
#

(defn- load-memory-fn
  "Load a function from the native memory module."
  [name]
  (try
    (let [m (require "assay/memory")]
      (get-in m [name :value]))
    ([_] nil)))

(defn get-memory-usage
  "Get current process memory usage.
   Uses native module if available, falls back to ps.
   Returns table with :rss (resident set size in bytes) or nil on error."
  []
  (if-let [info-fn (load-memory-fn 'info)]
    # Use native module - more efficient, no subprocess spawn
    (try
      (info-fn)
      ([_] nil))
    # Fallback to ps
    (try
      (with [proc (os/spawn ["ps" "-o" "rss=" "-p" (string (os/getpid))]
                            :p {:out :pipe})]
        (def out-buf @"")
        (:read (proc :out) :all out-buf)
        (os/proc-wait proc)
        (def rss-kb (scan-number (string/trim (string out-buf))))
        (when rss-kb
          @{:rss (* rss-kb 1024)}))
      ([_] nil))))

(defn sample-memory
  "Quick memory sample - returns RSS in bytes or 0.
   More efficient for repeated sampling during tests."
  []
  (if-let [sample-fn (load-memory-fn 'sample)]
    (try
      (sample-fn)
      ([_] 0))
    (if-let [info (get-memory-usage)]
      (get info :rss 0)
      0)))

#
# Stacktrace helper
#

(defn get-stacktrace-string
  "Get stacktrace from fiber as a string."
  [fib err]
  (def buf @"")
  (with-dyns [:err buf]
    (debug/stacktrace fib err ""))
  (string buf))

#
# Expected failure checking
#

(defn is-expected-fail?
  "Check if a combo matches any expected-fail case.
   
   fail-cases is an array of tables, each specifying key-value pairs that must match.
   Returns true if combo matches ANY fail-case (OR logic)."
  [combo fail-cases]
  (when fail-cases
    (each fail-case fail-cases
      (var match true)
      (eachp [k v] fail-case
        (when (not= (get combo k) v)
          (set match false)
          (break)))
      (when match
        (break true))))
  false)

#
# Result building
#

(defn make-result
  "Create a test result table with all standard fields."
  [status &named name combo error error-msg stack-trace expected-fail skip-reason
   duration start-time end-time error-source memory reported-data test-body
   bound-vars log-messages pid worker-id spawn-type test-name]
  (def result
    @{:status status
      :name (or name test-name)
      :combo combo
      :duration duration
      :start-time start-time
      :end-time end-time
      :worker-id worker-id
      :spawn-type spawn-type
      :pid (or pid (os/getpid))})

  (when (or error error-msg)
    (put result :error (or error error-msg)))
  (when stack-trace
    (put result :stack-trace stack-trace))
  (when error-source
    (put result :error-source error-source))
  (when expected-fail
    (put result :expected-fail expected-fail))
  (when skip-reason
    (put result :skip-reason skip-reason))
  (when memory
    (put result :memory memory))
  (when reported-data
    (put result :reported-data reported-data))
  (when log-messages
    (put result :log-messages log-messages))
  (when test-body
    (put result :test-body test-body))
  (when (and bound-vars (not (empty? bound-vars)))
    (put result :bound-vars bound-vars))
  (when (and combo (not (empty? combo)))
    (put result :bound-vars combo))
  (when test-name
    (put result :test-name test-name))

  result)

#
# Core test execution
#

(defn run-combo
  "Execute a single test combo and return result.
   
   Note: run-fn already catches errors and returns a result table with :status.
   This function just runs it and adds metadata (memory, worker-id, etc).
   
   Parameters:
   - run-fn: the test function to execute
   - config: test configuration table
   - combo: matrix combination values (or empty table for simple tests)
   - harness: optional harness function that wraps run-fn
   - test-name: name of the test
   
   Options (keyword args):
   - :timeout - timeout in seconds (nil = no timeout)
   - :graceful-timeout - seconds before hard timeout to signal graceful shutdown
   - :track-memory - whether to track memory usage
   - :expected-fail - whether test is expected to fail
   - :fail-cases - array of expected-fail case patterns
   - :test-body - source of test body for error display
   - :worker-id - ID of worker running this test
   - :spawn-type - how this test was spawned (:serial, :fiber, :thread, :subprocess)"
  [run-fn config combo harness test-name
   &named timeout graceful-timeout track-memory expected-fail fail-cases
   test-body worker-id spawn-type]

  (def start-time (os/clock :monotonic))
  (def mem-before (when track-memory (get-memory-usage)))

  # Check expected-fail from fail-cases if not already set
  (def effective-expected-fail
    (or expected-fail (is-expected-fail? combo fail-cases)))

  # Calculate graceful timeout times
  (def hard-kill-time (when timeout (+ start-time timeout)))
  (def graceful-stop-time
    (when (and timeout graceful-timeout)
      (+ start-time (- timeout graceful-timeout))))

  # Set up test context for scratch-dir, should-stop?, time-remaining, etc.
  (def test-context
    @{:test-name test-name
      :combo combo
      :config config
      :start-time start-time
      :hard-kill-time hard-kill-time
      :graceful-stop-time graceful-stop-time
      :scratch-root (config :scratch-root)})

  # Extend config with timing info for test body access
  # This allows test bodies to access timing without dyns
  (def extended-config
    (merge config
           @{:_graceful-stop-time graceful-stop-time
             :_hard-kill-time hard-kill-time
             :_test-name test-name}))

  # Run the test function and get result
  # run-fn returns a result table with :status, not an exception
  (var result nil)
  (var timed-out false)

  (try
    (with-dyns [:out blocked-io :err blocked-io :in blocked-io]
      (if timeout
        (ev/with-deadline timeout
          (set result (run-fn extended-config combo harness)))
        (set result (run-fn extended-config combo harness))))
    ([err fib]
      # This catches the deadline timeout or any other unexpected error
      (if (and (string? err) (string/find "deadline" (string err)))
        (do
          (set timed-out true)
          (set result (make-result :timeout
                                   :name test-name
                                   :combo combo
                                   :error-msg (string "Test timed out after " timeout " seconds"))))
        (do
          (set result (make-result :fail
                                   :name test-name
                                   :combo combo
                                   :error-msg (string err)
                                   :stack-trace (get-stacktrace-string fib err)))))))

  (def end-time (os/clock :monotonic))
  (def duration (- end-time start-time))
  (def mem-after (when track-memory (get-memory-usage)))

  # Build memory info
  (def memory
    (when (and mem-before mem-after)
      @{:before (mem-before :rss)
        :after (mem-after :rss)
        :delta (- (mem-after :rss) (mem-before :rss))}))

  # Calculate full name with combo for display
  (def full-name (if (or (nil? combo) (empty? combo))
                   test-name
                   (string test-name " " (string/format "%j" combo))))

  # Update result with metadata
  (put result :name full-name)
  (put result :combo combo)
  (unless (result :duration) (put result :duration duration))
  (put result :start-time start-time)
  (put result :end-time end-time)
  (put result :worker-id worker-id)
  (put result :spawn-type spawn-type)
  (when memory (put result :memory memory))
  (when test-body (put result :test-body test-body))
  (when (and combo (not (empty? combo)))
    (put result :bound-vars combo))
  (put result :test-name test-name)

  # Handle expected failures
  # Result already has :status from run-fn (could be :pass, :fail, or :timeout)
  (when effective-expected-fail
    (put result :expected-fail effective-expected-fail)
    # A fail or timeout is considered expected-fail if marked as such
    (if (or (= (result :status) :fail) (= (result :status) :timeout) timed-out)
      (put result :status :expected-fail)
      (put result :status :unexpected-pass)))

  result)

#
# Suite loading helper for subprocess workers
#

(defn load-suite-test
  "Load a suite file and find a test's run-fn.
   
   Returns {:run-fn fn :harness fn :test-body str :suite-state table} or throws on error."
  [suite-file test-name]
  # Extract directory and filename
  (def suite-dir (path/dirname suite-file))
  (def suite-filename (path/basename suite-file))

  # Change to suite directory for relative imports, then load by filename
  (when (and suite-dir (> (length suite-dir) 0))
    (os/cd suite-dir))

  # Load the suite - use filename if we changed dir, otherwise full path
  (def load-path (if (and suite-dir (> (length suite-dir) 0))
                   suite-filename
                   suite-file))
  (def suite-env (dofile load-path))

  # Get suite-state
  (def suite-state-binding (get suite-env 'suite-state))
  (unless suite-state-binding
    (error (string "Suite has no suite-state: " suite-file)))
  (def suite-state (suite-state-binding :value))

  # Find the test
  (var test-info nil)
  (each t (suite-state :tests)
    (when (= (t :name) test-name)
      (set test-info t)
      (break)))

  (unless test-info
    (error (string "Test not found: " test-name " in " suite-file)))

  (unless (test-info :run-fn)
    (error (string "Test has no run-fn: " test-name)))

  @{:run-fn (test-info :run-fn)
    :harness (test-info :harness)
    :test-body (test-info :test-body)
    :suite-state suite-state})

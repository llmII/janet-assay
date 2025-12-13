# Combo Worker Extension
#
# Handles :run-combo and :run-batch commands for ALL worker types.
#
# For fiber/thread workers: run-fn is passed directly in command
# For subprocess workers: suite-file + test-name provided, loads and finds run-fn
#
# Commands:
# - :run-combo - Run a single test combo
# - :run-batch - Run multiple combos in sequence

(import ./worker)
(import ./test-exec)

#
# Helper to get run-fn (either passed directly or loaded from suite)
#

(defn- resolve-run-fn
  "Resolve run-fn - either from cmd directly or by loading suite file."
  [cmd state]
  (def run-fn (cmd :run-fn))
  (def harness (cmd :harness))
  (def test-body (cmd :test-body))
  (def suite-file (cmd :suite-file))
  (def test-name (cmd :test-name))

  (if run-fn
    # Direct function (fiber/thread mode)
    @{:run-fn run-fn :harness harness :test-body test-body}
    # Load from suite file (subprocess mode)
    (if suite-file
      (do
        # Cache loaded suite in state to avoid reloading
        (unless (state :loaded-suites)
          (put state :loaded-suites @{}))

        (def cached (get (state :loaded-suites) suite-file))
        (if cached
          # Find test in cached suite
          (do
            (var test-info nil)
            (each t (cached :tests)
              (when (= (t :name) test-name)
                (set test-info t)
                (break)))
            (if test-info
              @{:run-fn (test-info :run-fn)
                :harness (test-info :harness)
                :test-body (test-info :test-body)}
              (error (string "Test not found: " test-name))))
          # Load suite - load-suite-test now returns suite-state too
          (do
            (def loaded (test-exec/load-suite-test suite-file test-name))
            # Cache the suite-state for future lookups
            (when-let [ss (loaded :suite-state)]
              (put (state :loaded-suites) suite-file ss))
            loaded)))
      (error "No run-fn or suite-file provided"))))

#
# Command handlers
#

(defn- handle-run-combo
  "Handle :run-combo command - run a single test combo.
   
   Works for ALL worker types:
   - fiber/thread: run-fn passed directly in cmd
   - subprocess: suite-file + test-name in cmd, loads suite to find run-fn"
  [state ipc cmd]
  (def test-name (cmd :test-name))
  (def combo (or (cmd :combo) @{}))
  (def config (or (cmd :config) @{}))
  (def timeout (cmd :timeout))
  (def graceful-timeout (cmd :graceful-timeout))
  (def track-memory (cmd :track-memory))
  (def expected-fail (cmd :expected-fail))
  (def fail-cases (or (cmd :fail-cases) @[]))
  (def worker-id (or (cmd :worker-id) (state :id)))
  (def spawn-type (or (state :type) :fiber))

  (try
    (do
      # Resolve run-fn (direct or from suite)
      (def resolved (resolve-run-fn cmd state))
      (def run-fn (resolved :run-fn))
      (def harness (resolved :harness))
      (def test-body (resolved :test-body))

      # Run the combo using shared test-exec
      (def result (test-exec/run-combo
                    run-fn config combo harness test-name
                    :timeout timeout
                    :graceful-timeout graceful-timeout
                    :track-memory track-memory
                    :expected-fail expected-fail
                    :fail-cases fail-cases
                    :test-body test-body
                    :worker-id worker-id
                    :spawn-type spawn-type))

      (put result :test-name test-name)
      (worker/send-to-parent state result))
    ([err]
      (worker/send-to-parent state
                             @{:type :error
                               :error (string err)
                               :test-name test-name
                               :spawn-type spawn-type}))))

(defn- handle-run-batch
  "Handle :run-batch command - run multiple combos in sequence.
   
   Works for ALL worker types."
  [state ipc cmd]
  (def specs (cmd :specs))
  (def config (or (cmd :config) @{}))
  (def timeout (cmd :timeout))
  (def track-memory (cmd :track-memory))
  (def spawn-type (or (state :type) :fiber))

  (def results @[])
  (each spec specs
    (def test-name (spec :test-name))
    (def combo (or (spec :combo) @{}))
    (def expected-fail (spec :expected-fail))
    (def fail-cases (or (spec :fail-cases) @[]))
    (def graceful-timeout (spec :graceful-timeout))
    (def worker-id (or (spec :worker-id) (state :id)))

    (try
      (do
        # Resolve run-fn for this spec
        (def resolved (resolve-run-fn spec state))
        (def run-fn (resolved :run-fn))
        (def harness (resolved :harness))
        (def test-body (resolved :test-body))

        (def result (test-exec/run-combo
                      run-fn config combo harness test-name
                      :timeout timeout
                      :graceful-timeout graceful-timeout
                      :track-memory track-memory
                      :expected-fail expected-fail
                      :fail-cases fail-cases
                      :test-body test-body
                      :worker-id worker-id
                      :spawn-type spawn-type))

        (put result :test-name test-name)
        (array/push results result))
      ([err]
        (array/push results
                    @{:status :fail
                      :name test-name
                      :error (string err)
                      :spawn-type spawn-type}))))

  (worker/send-to-parent state @{:type :batch-result :results results}))

#
# Registration
#

(defn register
  "Register combo worker commands."
  [state]
  (worker/register-handler state :run-combo handle-run-combo)
  (worker/register-handler state :run-batch handle-run-batch))

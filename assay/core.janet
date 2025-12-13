# Core module - def-suite and def-test macros
#
# Design principles:
# 1. No global vars - all state passed explicitly via tables/closures
# 2. Macros use gensym for hygiene, except for vars tests need to see
# 3. Matrix vars bound with 'def' (immutable from test perspective)
# 4. def-suite wraps entire suite - NO endsuite
# 5. No dyn/setdyn - pass things explicitly in tables
# 6. Suites are NOT directly runnable - runner calls assay-main via subprocess

(import ./jdn)
(import ./wire)
(import ./coordinated)
(import ./worker-pool)
(import ./worker)
(import ./worker-ipc :as ipc)
(import ./test-exec)
(import ./timing)
(import ./filter)
(import ./core/matrix :as matrix)
(import ./core/harness :as harness)

# Local references for macro use
(def- coordinated-make-emit-fn coordinated/make-emit-fn)
(def- coordinated-make-await-fn coordinated/make-await-fn)
(def- coordinated-make-report-fn coordinated/make-report-fn)
(def- coordinated-make-log-fn coordinated/make-log-fn)

# Re-export matrix functions for macro use
(def generate-combinations matrix/generate-combinations)
(def dedup-combinations matrix/dedup-combinations)
(def combo-matches-case? matrix/combo-matches-case?)
(def sample-combinations matrix/sample-combinations)
(def should-skip-combo? matrix/should-skip-combo?)
(def get-skip-reason matrix/get-skip-reason)
(def is-expected-fail? matrix/is-expected-fail?)
(def get-fail-reason matrix/get-fail-reason)
(def snapshot-combo matrix/snapshot-combo)
(def check-mutation matrix/check-mutation)
(def parse-matrix-sample matrix/parse-matrix-sample)
(def get-sample-size-for-test matrix/get-sample-size-for-test)

# Re-export harness functions
(def run-harness-setup harness/run-harness-setup)
(def run-harness-teardown harness/run-harness-teardown)
(def get-stacktrace-string harness/get-stacktrace-string)

# Use test-exec's make-result for consistency
(def- make-result test-exec/make-result)

#
# Memory collection
#

(def- get-memory-usage test-exec/get-memory-usage)

#
# IO Blocking for Tests
#
# Tests MUST NOT read stdin or write stdout/stderr as it would break
# the wire protocol used for subprocess IPC. Instead, tests should use
# log-message or report-data to send data to the runner.
#

# Use test-exec's blocked-io for consistency
(def- blocked-file test-exec/blocked-io)

#
# Test logging and data reporting (for simple/matrix tests)
# These functions are injected into the test scope via let bindings.
# Log messages have a minimum level of 3 (tests cannot set lower verbosity).
#

(defn- make-simple-log-fn
  "Create a log-message function for simple/matrix tests.
   Accumulates messages into the provided array.
   Level is clamped to minimum of 3."
  [log-array test-name combo]
  (fn log-message [level message]
    (def effective-level (max 3 level))
    (array/push log-array
                @{:level effective-level
                  :message message
                  :test-name test-name
                  :combo combo
                  :timestamp (os/clock :monotonic)})))

(defn- make-simple-report-fn
  "Create a report-data function for simple/matrix tests.
   Accumulates data into the provided table."
  [data-table test-name combo]
  (fn report-data [key value]
    (put data-table key value)))

#
# Test context functions (scratch-dir, should-stop?, time-remaining)
# These are created as closures at test execution time and bound to local names
#

(import ./scratch)

(defn- make-scratch-dir-fn
  "Create a scratch-dir function that returns the test's scratch directory.
   The directory is created on first call if it doesn't exist."
  [config test-name combo]
  (var cached-path nil)
  (fn scratch-dir []
    (if cached-path
      cached-path
      (do
        (def scratch-root (config :scratch-root))
        (unless scratch-root
          (error "scratch directory not configured - ensure runner has scratch enabled"))
        (set cached-path (scratch/ensure-test-dir scratch-root test-name combo))
        cached-path))))

(defn- make-should-stop-fn
  "Create a should-stop? function that checks if graceful shutdown has started.
   Returns a function that checks the current time against graceful-stop-time."
  [graceful-stop-time]
  (if graceful-stop-time
    (fn should-stop? []
      (>= (os/clock :monotonic) graceful-stop-time))
    (fn should-stop? []
      false)))

(defn- make-time-remaining-fn
  "Create a time-remaining function that returns seconds until hard kill.
   Returns nil if no timeout configured."
  [hard-kill-time]
  (if hard-kill-time
    (fn time-remaining []
      (max 0 (- hard-kill-time (os/clock :monotonic))))
    (fn time-remaining []
      nil)))

#
# Test execution
#

(defn- parse-matrix-filter
  "Parse a matrix filter string like 'key:value' or 'matrix-name:Name'.
   Returns {:key string :value string :is-name-filter bool}."
  [filter-str]
  (def parts (string/split ":" filter-str 0 2))
  (if (= (length parts) 2)
    {:key (parts 0)
     :value (parts 1)
     :is-name-filter (= (parts 0) "matrix-name")}
    nil))

(defn- get-matrix-name-filters
  "Extract matrix-name filters from filter array."
  [filters]
  (when filters
    (filter |(let [f (parse-matrix-filter $)]
               (and f (f :is-name-filter)))
            filters)))

(defn- get-combo-filters
  "Extract combo (key:value) filters from filter array."
  [filters]
  (when filters
    (filter |(let [f (parse-matrix-filter $)]
               (and f (not (f :is-name-filter))))
            filters)))

(defn- test-matches-name-filters?
  "Check if test name matches all matrix-name filters."
  [test-name filters]
  (def name-filters (get-matrix-name-filters filters))
  (if (or (nil? name-filters) (empty? name-filters))
    true
    (some |(let [f (parse-matrix-filter $)]
             (when f
               (string/find (f :value) test-name)))
          name-filters)))

(defn- combo-matches-filters?
  "Check if a combo matches all matrix filters (excluding name filters)."
  [combo filters]
  (def combo-filters (get-combo-filters filters))
  (if (or (nil? combo-filters) (empty? combo-filters))
    true
    (all |(let [f (parse-matrix-filter $)]
            (when f
              (= (string (combo (keyword (f :key)))) (f :value))))
         combo-filters)))

#
# Unified filter helpers (uses filter.janet)
#

(defn- should-run-test?
  "Check if a test should run using unified filter system.
   Returns {:run bool :reason keyword :settings table}
   
   category: Category name (from suite config or directory)
   suite-name: Suite name (from def-suite :name)
   test-name: Test name
   combo: Optional combo table for matrix tests
   filters: Array of parsed filter structs from config"
  [category suite-name test-name filters &opt combo]
  (when (or (nil? filters) (empty? filters))
    (break {:run true :settings @{}}))

  (def spec (filter/make-test-spec category suite-name test-name combo))
  (filter/should-run? spec filters))

(defn- apply-filter-settings
  "Apply filter settings to a combo, returning modified combo.
   Settings from filters can override default combo values."
  [combo filter-settings]
  (if (or (nil? filter-settings) (empty? filter-settings))
    combo
    (filter/apply-filter-to-combo combo filter-settings)))

(defn- expand-filter-settings
  "Expand filter settings with expansion arrays into multiple combos.
   If settings has :matrix-expansion or :coordinated-expansion, generate
   all combinations of those values and merge with base settings.
   Returns array of expanded settings tables."
  [settings]
  (when (or (nil? settings) (empty? settings))
    (break @[@{}]))

  # Collect expansions from both matrix and coordinated
  (def expansion-spec @{})
  (when-let [me (settings :matrix-expansion)]
    (eachp [k v] me
      (put expansion-spec k v)))
  (when-let [ce (settings :coordinated-expansion)]
    (eachp [k v] ce
      (put expansion-spec k v)))

  (if (empty? expansion-spec)
    # No expansions - just return settings as single-element array
    @[settings]
    # Generate combinations of expansion values
    (let [base-settings (table/clone settings)]
      (put base-settings :matrix-expansion nil)
      (put base-settings :coordinated-expansion nil)
      (def combos (generate-combinations expansion-spec))
      (map (fn [exp-combo]
             (def merged (table/clone base-settings))
             (eachp [k v] exp-combo
               (put merged k v))
             merged)
           combos))))

# run-with-timeout and run-single-combo removed - use test-exec/run-combo instead

(defn- process-combo-result
  "Process a combo result and update counters.
   Returns the processed result."
  [result results matrix-tracker]
  (def expected-fail (result :expected-fail))

  # Handle timeout - mark as timed-out and convert to fail
  # Only count as timed-out if NOT expected to fail
  (when (= (result :status) :timeout)
    (put result :timed-out true)
    (put result :status :fail)
    (when (not expected-fail)
      (++ (results :timed-out))))

  # Process status and update counters
  # Note: test-exec may have already set :expected-fail or :unexpected-pass status
  (cond
    # Already marked expected-fail (from test-exec)
    (= (result :status) :expected-fail)
    (do
      (++ (results :expected-failed))
      (when matrix-tracker (++ (matrix-tracker :expected-failed))))

    # Already marked unexpected-pass (from test-exec)
    (= (result :status) :unexpected-pass)
    (do
      (++ (results :unexpected-passed))
      (++ (results :failed))
      (when matrix-tracker (++ (matrix-tracker :failed))))

    # Standard fail with expected-fail flag -> convert to expected-fail
    (and expected-fail (= (result :status) :fail))
    (do
      (put result :status :expected-fail)
      (++ (results :expected-failed))
      (when matrix-tracker (++ (matrix-tracker :expected-failed))))

    # Standard pass with expected-fail flag -> convert to unexpected-pass
    (and expected-fail (= (result :status) :pass))
    (do
      (put result :status :unexpected-pass)
      (++ (results :unexpected-passed))
      (++ (results :failed))
      (when matrix-tracker (++ (matrix-tracker :failed))))

    (= (result :status) :pass)
    (do
      (++ (results :passed))
      (when matrix-tracker (++ (matrix-tracker :passed))))

    (= (result :status) :fail)
    (do
      (++ (results :failed))
      (when matrix-tracker (++ (matrix-tracker :failed)))))

  (array/push (results :tests) result)
  result)

#
# Test Spec Builder and Parallelism Mode Helper
#

(defn- build-test-spec
  "Build a test spec for execution."
  [test-name combo run-fn harness config timeout graceful-timeout track-memory
   expected-fail fail-cases test-body matrix-tracker]
  @{:test-name test-name
    :combo combo
    :run-fn run-fn
    :harness harness
    :config config
    :timeout timeout
    :graceful-timeout graceful-timeout
    :track-memory track-memory
    :expected-fail (or expected-fail (is-expected-fail? combo fail-cases))
    :fail-cases fail-cases
    :test-body test-body
    :matrix-tracker matrix-tracker})

(defn- count-filtered-combos
  "Count combos that would be filtered for a test."
  [matrix dedup-groups]
  (def combos (generate-combinations matrix))
  (def deduped (if (and dedup-groups (not (empty? dedup-groups)))
                 (dedup-combinations combos dedup-groups)
                 combos))
  (max 1 (length deduped)))

(defn- check-test-filter
  "Check if test passes filter. Returns {:run bool :reason kw :settings table}."
  [category suite-name test-name unified-filters test-filter matrix-filter use-unified]
  (if use-unified
    (should-run-test? category suite-name test-name unified-filters)
    (cond
      (and test-filter (not (string/find test-filter test-name)))
      {:run false :reason :filtered}
      (and matrix-filter (not (test-matches-name-filters? test-name matrix-filter)))
      {:run false :reason :filtered}
      {:run true :settings @{}})))

(defn- check-combo-filter
  "Check if combo passes filter. Returns {:run bool :reason kw :settings table}."
  [category suite-name test-name unified-filters matrix-filter combo use-unified]
  (if use-unified
    (should-run-test? category suite-name test-name unified-filters combo)
    (if (and matrix-filter (not (combo-matches-filters? combo matrix-filter)))
      {:run false :reason :filtered}
      {:run true :settings @{}})))

(defn- handle-skipped-combo
  "Handle a skipped combo - add to results and update tracker."
  [results matrix-tracker full-name combo reason]
  (array/push (results :tests)
              (make-result :skip :name full-name :combo combo :skip-reason reason))
  (++ (results :skipped))
  (when matrix-tracker (++ (matrix-tracker :skipped))))

(defn- handle-filtered-combo
  "Handle a filtered combo - update counts."
  [results matrix-tracker]
  (++ (results :filtered))
  (when matrix-tracker (++ (matrix-tracker :filtered))))

(defn- process-expanded-combo
  "Process a single expanded combo - either skip or add to specs."
  [specs results matrix-tracker test-name combo skip-cases run-fn harness config
   timeout graceful-timeout track-memory expected-fail fail-cases test-body]
  (def full-name (if (empty? combo)
                   test-name
                   (string test-name " " (string/format "%j" combo))))
  (if (should-skip-combo? combo skip-cases)
    (handle-skipped-combo results matrix-tracker full-name combo
                          (get-skip-reason combo skip-cases))
    (array/push specs
                (build-test-spec test-name combo run-fn harness config
                                 timeout graceful-timeout track-memory
                                 expected-fail fail-cases test-body
                                 matrix-tracker))))

(defn- process-combo
  "Process a single combo from a test's combinations."
  [specs results matrix-tracker test-name combo skip-cases ensured-cases
   unified-filters matrix-filter category suite-name use-unified
   run-fn harness config timeout graceful-timeout track-memory
   expected-fail fail-cases test-body ensured-only]
  (def combo-filter-result
    (check-combo-filter category suite-name test-name unified-filters
                        matrix-filter combo use-unified))

  (cond
    # Filtered out
    (not (combo-filter-result :run))
    (handle-filtered-combo results matrix-tracker)

    # Ensured-only mode and not in ensured set
    (and ensured-only
         (not (empty? ensured-cases))
         (not (some |(combo-matches-case? combo $) ensured-cases)))
    (handle-filtered-combo results matrix-tracker)

    # Should skip based on skip-cases
    (should-skip-combo? combo skip-cases)
    (let [full-name (if (empty? combo)
                      test-name
                      (string test-name " " (string/format "%j" combo)))]
      (handle-skipped-combo results matrix-tracker full-name combo
                            (get-skip-reason combo skip-cases)))

    # Process with filter settings expansion
    (let [expanded-settings (expand-filter-settings (combo-filter-result :settings))]
      (each exp-settings expanded-settings
        (def effective-combo (apply-filter-settings combo exp-settings))
        (process-expanded-combo specs results matrix-tracker test-name effective-combo
                                skip-cases run-fn harness config timeout graceful-timeout
                                track-memory expected-fail fail-cases test-body)))))

(defn- determine-parallelism-mode
  "Determine which parallelism mode to use for a test based on test config and runner config.
   Returns [:mode limit] or [:sequential 0] if no parallelism."
  [test-parallel runner-subprocess runner-thread runner-fiber has-suite-file]
  # Priority: subprocess > thread > fiber based on runner config preference
  # But test must allow the mode
  (cond
    # Subprocess - best isolation, requires suite-file
    (and has-suite-file
         (or (and test-parallel (test-parallel :subprocess))
             (and (nil? test-parallel) runner-subprocess))
         runner-subprocess)
    (let [test-limit (when test-parallel (test-parallel :subprocess))
          effective (if test-limit
                      (if (= test-limit -1) runner-subprocess (min test-limit runner-subprocess))
                      runner-subprocess)]
      [:subprocess effective])

    # Thread - good isolation
    (and (or (and test-parallel (test-parallel :thread))
             (and (nil? test-parallel) runner-thread))
         runner-thread)
    (let [test-limit (when test-parallel (test-parallel :thread))
          effective (if test-limit
                      (if (= test-limit -1) runner-thread (min test-limit runner-thread))
                      runner-thread)]
      [:thread effective])

    # Fiber - shared memory but fast
    (and (or (and test-parallel (test-parallel :fiber))
             (and (nil? test-parallel) runner-fiber))
         runner-fiber)
    (let [test-limit (when test-parallel (test-parallel :fiber))
          effective (if test-limit
                      (if (= test-limit -1) runner-fiber (min test-limit runner-fiber))
                      runner-fiber)]
      [:fiber effective])

    # No parallelism allowed or configured
    [:sequential 0]))

#
# Unified Test Collection and Execution
#
# These functions are the single path for all test execution modes.
# No duplication between sequential and parallel - both use the same collection logic.
#

(defn- process-test-info
  "Process a single test-info entry. Updates specs, results, and matrix-trackers."
  [test-info specs results matrix-trackers config
   unified-filters test-filter matrix-filter use-unified
   suite-name category sample-config ensured-only global-timeout track-memory]
  (def test-name (test-info :name))
  (def matrix (test-info :matrix))
  (def harness (test-info :harness))
  (def skip-cases (or (test-info :skip-cases) @[]))
  (def fail-cases (or (test-info :fail-cases) @[]))
  (def ensured-cases (or (test-info :ensured-cases) @[]))
  (def dedup-groups (or (test-info :dedup-groups) @[]))
  (def skip-reason (test-info :skip-reason))
  (def test-expected-fail (test-info :expected-fail))
  (def test-timeout (test-info :timeout))
  (def test-graceful-timeout (test-info :graceful-timeout))
  (def run-fn (test-info :run-fn))
  (def test-body (test-info :test-body))
  (def effective-timeout (or test-timeout global-timeout))

  # Create matrix tracker if needed
  (def matrix-tracker
    (when (and matrix (not (empty? matrix)))
      (def tracker @{:name test-name :total 0 :passed 0 :failed 0
                     :skipped 0 :expected-failed 0 :filtered 0})
      (put matrix-trackers test-name tracker)
      tracker))

  # Check test-level filter
  (def test-filter-result
    (check-test-filter category suite-name test-name unified-filters
                       test-filter matrix-filter use-unified))

  (cond
    # Test filtered out entirely
    (not (test-filter-result :run))
    (let [combo-count (count-filtered-combos matrix dedup-groups)]
      (+= (results :filtered) combo-count)
      (when matrix-tracker
        (put matrix-tracker :total combo-count)
        (put matrix-tracker :filtered combo-count)))

    # Test has skip-reason (unconditional skip)
    skip-reason
    (do
      (array/push (results :tests)
                  (make-result :skip :name test-name :skip-reason skip-reason))
      (++ (results :skipped)))

    # Process combinations
    (do
      (var combinations (generate-combinations matrix))
      (when (and dedup-groups (not (empty? dedup-groups)))
        (set combinations (dedup-combinations combinations dedup-groups)))

      (when matrix-tracker
        (put matrix-tracker :total (length combinations)))

      # Apply sampling if configured
      (when (and sample-config (> (length combinations) 1))
        (def sample-size (get-sample-size-for-test test-name sample-config))
        (when sample-size
          (set combinations (sample-combinations combinations sample-size ensured-cases))))

      # Process each combo
      (each combo combinations
        (process-combo specs results matrix-tracker test-name combo skip-cases ensured-cases
                       unified-filters matrix-filter category suite-name use-unified
                       run-fn harness config effective-timeout test-graceful-timeout track-memory
                       test-expected-fail fail-cases test-body ensured-only)))))

(defn- collect-test-specs
  "Collect all runnable test specs from suite-state, applying filters and skip rules.
   Returns {:specs @[] :results results-table :matrix-trackers @{}}
   
   This is the SINGLE place where filtering/skipping logic lives.
   Both sequential and parallel execution use this."
  [suite-state config]
  (def test-filter (config :test-filter))
  (def matrix-filter (config :matrix-filter))
  (def unified-filters (or (config :filters) @[]))
  (def use-unified (not (empty? unified-filters)))
  (def suite-name (or (suite-state :name) "unknown"))
  (def category (or (config :category) "default"))
  (def sample-config (parse-matrix-sample (config :matrix-sample)))
  (def ensured-only (config :ensured-only))
  (def global-timeout (config :timeout))
  (def track-memory (config :memory))

  (def results @{:passed 0 :failed 0 :skipped 0 :expected-failed 0
                 :unexpected-passed 0 :timed-out 0 :filtered 0
                 :tests @[] :matrix-summaries @[]})
  (def specs @[])
  (def matrix-trackers @{})

  (each test-info (suite-state :tests)
    (process-test-info test-info specs results matrix-trackers config
                       unified-filters test-filter matrix-filter use-unified
                       suite-name category sample-config ensured-only
                       global-timeout track-memory))

  {:specs specs :results results :matrix-trackers matrix-trackers})

(defn- finalize-matrix-summaries
  "Build final matrix summaries from trackers and add to results."
  [results matrix-trackers]
  (eachp [name tracker] matrix-trackers
    (when (> (tracker :total) 0)
      (def run-count (+ (tracker :passed) (tracker :failed)
                        (tracker :expected-failed) (tracker :skipped)))
      (put tracker :status
           (cond
             (> (tracker :failed) 0) :fail
             (and (> run-count 0) (= (tracker :passed) 0)) :partial
             :pass))
      (array/push (results :matrix-summaries) tracker))))

(defn execute-tests
  "Execute all registered tests with the given config.
   Returns results table.
   
   This is the SINGLE entry point for test execution.
   Handles both sequential and parallel modes using the same spec collection.
   
   worker-state is optional - if provided, :graceful-stop flag is checked
   to allow early termination with partial results."
  [suite-state config &opt worker-state]

  # Helper to check if we should stop gracefully
  (defn should-stop? []
    (and worker-state (worker-state :graceful-stop)))

  # Collect all runnable specs (single place for filter/skip logic)
  (def {:specs specs :results results :matrix-trackers matrix-trackers}
    (collect-test-specs suite-state config))

  (def parallel-config (config :parallel))
  (def track-memory (config :memory))
  (def global-timeout (config :timeout))
  (def suite-file (config :suite-file))

  (if parallel-config
    # Parallel execution - route specs to appropriate pools
    (do
      (def subprocess-limit (when parallel-config (parallel-config :subprocess)))
      (def thread-limit (when parallel-config (parallel-config :thread)))
      (def fiber-limit (when parallel-config (parallel-config :fiber)))

      # Group specs by parallelism mode
      (def subprocess-specs @[])
      (def thread-specs @[])
      (def fiber-specs @[])
      (def sequential-specs @[])

      (each spec specs
        (def test-parallel (when-let [ti (spec :config)] (ti :test-parallel)))
        (def [mode _] (determine-parallelism-mode
                        test-parallel subprocess-limit thread-limit fiber-limit suite-file))
        (case mode
          :subprocess (array/push subprocess-specs spec)
          :thread (array/push thread-specs spec)
          :fiber (array/push fiber-specs spec)
          :sequential (array/push sequential-specs spec)))

      # Run subprocess specs through worker pool
      (when (and (> (length subprocess-specs) 0) suite-file)
        (try
          (do
            (def pool (worker-pool/create-pool :subprocess subprocess-limit suite-file))
            (defer (worker-pool/destroy-pool pool)
              (def pool-results (worker-pool/run-parallel
                                  pool subprocess-specs config global-timeout track-memory))
              (each result pool-results
                (def tracker (when (result :combo)
                               (get matrix-trackers (result :test-name))))
                (process-combo-result result results tracker))))
          ([err]
            # On pool error, run tests sequentially as fallback
            (each spec subprocess-specs
              (def result (test-exec/run-combo
                            (spec :run-fn) (spec :config) (spec :combo)
                            (spec :harness) (spec :test-name)
                            :timeout (spec :timeout)
                            :graceful-timeout (spec :graceful-timeout)
                            :track-memory (spec :track-memory)
                            :expected-fail (spec :expected-fail)
                            :fail-cases (spec :fail-cases)
                            :test-body (spec :test-body)
                            :spawn-type :sequential))
              (process-combo-result result results (spec :matrix-tracker))))))

      # Run thread specs through worker pool
      (when (> (length thread-specs) 0)
        (def pool (worker-pool/create-pool :thread thread-limit))
        (defer (worker-pool/destroy-pool pool)
          (def pool-results (worker-pool/run-parallel
                              pool thread-specs config global-timeout track-memory))
          (each result pool-results
            (def tracker (when (result :combo)
                           (get matrix-trackers (result :test-name))))
            (process-combo-result result results tracker))))

      # Run fiber specs through worker pool  
      (when (> (length fiber-specs) 0)
        (def pool (worker-pool/create-pool :fiber fiber-limit))
        (defer (worker-pool/destroy-pool pool)
          (def pool-results (worker-pool/run-parallel
                              pool fiber-specs config global-timeout track-memory))
          (each result pool-results
            (def tracker (when (result :combo)
                           (get matrix-trackers (result :test-name))))
            (process-combo-result result results tracker))))

      # Run sequential specs directly
      (each spec sequential-specs
        (def result (test-exec/run-combo
                      (spec :run-fn) (spec :config) (spec :combo) (spec :harness) (spec :test-name)
                      :timeout (spec :timeout)
                      :graceful-timeout (spec :graceful-timeout)
                      :track-memory (spec :track-memory)
                      :expected-fail (spec :expected-fail)
                      :fail-cases (spec :fail-cases)
                      :test-body (spec :test-body)
                      :spawn-type :sequential))
        (process-combo-result result results (spec :matrix-tracker))))

    # Sequential execution - run all specs directly
    (each spec specs
      # Check for graceful stop before each test
      (when (should-stop?)
        (put results :graceful-stopped true)
        (break))
      (def result (test-exec/run-combo
                    (spec :run-fn) (spec :config) (spec :combo) (spec :harness) (spec :test-name)
                    :timeout (spec :timeout)
                    :graceful-timeout (spec :graceful-timeout)
                    :track-memory (spec :track-memory)
                    :expected-fail (spec :expected-fail)
                    :fail-cases (spec :fail-cases)
                    :test-body (spec :test-body)
                    :spawn-type :sequential))
      (process-combo-result result results (spec :matrix-tracker))))

  # Finalize matrix summaries
  (finalize-matrix-summaries results matrix-trackers)

  results)

#
# Argument parsing helpers for macros
#

(defn- parse-def-suite-args
  "Parse def-suite arguments: :name \"Suite Name\" [:category \"cat\"] body...
   Supports :name (required) and :category (optional) keyword arguments."
  [args]
  (var name nil)
  (var category nil)
  (var i 0)

  # Parse keyword arguments
  (while (< i (length args))
    (def arg (args i))
    (if (keyword? arg)
      (do
        (case arg
          :name (do (set name (args (+ i 1))) (++ i))
          :category (do (set category (args (+ i 1))) (++ i))
          # Unknown keyword - assume start of body
          (break))
        (++ i))
      # Non-keyword - start of body
      (break)))

  (when (nil? name)
    (error "def-suite requires :name"))

  {:name name
   :category category
   :body (tuple/slice args i)})

(defn- parse-def-test-args
  "Parse def-test arguments."
  [args]
  (def result @{:name nil
                :type :simple
                :matrix nil
                :harness nil
                :skip-cases @[]
                :fail-cases @[]
                :ensured-cases @[]
                :dedup-groups @[]
                :skip-reason nil
                :expected-fail nil # For simple tests: reason string
                :timeout nil
                :count nil
                :spawn-type nil
                :parallel nil
                :body nil})

  # First arg is always the test name
  (put result :name (args 0))

  # Parse keyword arguments
  (var i 1)
  (while (< i (length args))
    (def arg (args i))
    (if (keyword? arg)
      (do
        (case arg
          :type (do (put result :type (args (+ i 1))) (++ i))
          :matrix (do (put result :matrix (args (+ i 1))) (++ i))
          :harness (do (put result :harness (args (+ i 1))) (++ i))
          :skip-cases (do (put result :skip-cases (args (+ i 1))) (++ i))
          :fail-cases (do (put result :fail-cases (args (+ i 1))) (++ i))
          :ensured-cases (do (put result :ensured-cases (args (+ i 1))) (++ i))
          :dedup-groups (do (put result :dedup-groups (args (+ i 1))) (++ i))
          :skip-reason (do (put result :skip-reason (args (+ i 1))) (++ i))
          :expected-fail (do (put result :expected-fail (args (+ i 1))) (++ i))
          :timeout (do (put result :timeout (args (+ i 1))) (++ i))
          :graceful-timeout (do (put result :graceful-timeout (args (+ i 1))) (++ i))
          :count (do (put result :count (args (+ i 1))) (++ i))
          :spawn-type (do (put result :spawn-type (args (+ i 1))) (++ i))
          :parallel (do (put result :parallel (args (+ i 1))) (++ i))
          # Unknown keyword - start of body
          (do
            (put result :body (tuple/slice args i))
            (break)))
        (++ i))
      (do
        # Non-keyword - start of body
        (put result :body (tuple/slice args i))
        (break))))

  result)

#
# Code generation helpers for def-test
#

(defn- is-def-test-form?
  "Check if a form is a def-test call."
  [form]
  (and (tuple? form)
       (>= (length form) 2)
       (symbol? (first form))
       (string/has-suffix? "def-test" (string (first form)))))

(defn- has-nested-def-test?
  "Check if body contains any nested def-test forms."
  [body]
  (when body
    (some is-def-test-form? body)))

(defn- extract-nested-def-tests
  "Extract nested def-test forms from body, returning [non-test-forms test-forms]."
  [body]
  (def non-tests @[])
  (def tests @[])
  (when body
    (each form body
      (if (is-def-test-form? form)
        (array/push tests form)
        (array/push non-tests form))))
  [non-tests tests])

(defn- merge-matrices
  "Merge two matrix specs into one."
  [outer-matrix inner-matrix]
  (def result (if outer-matrix (table ;(kvs outer-matrix)) @{}))
  (when inner-matrix
    (each [k v] (pairs inner-matrix)
      (put result k v)))
  result)

(defn- merge-skip-cases
  "Merge skip cases from outer and inner."
  [outer-cases inner-cases]
  (def result @[])
  (when outer-cases (array/concat result outer-cases))
  (when inner-cases (array/concat result inner-cases))
  result)

(defn- merge-harness
  "Merge harness from outer and inner (outer runs first)."
  [outer-harness inner-harness]
  (def result @[])
  (when outer-harness (array/concat result outer-harness))
  (when inner-harness (array/concat result inner-harness))
  (if (empty? result) nil result))

(defn- build-simple-test-body
  "Build the run function body for a simple test.
   Injects log-message and report-data functions into the test scope."
  [body harness test-name]
  (with-syms [config combo harness-arg start-time duration setup-result
              harness-vals teardown-result log-msgs reported-data]
    (var result-body ~(do ,;body))

    # Add harness var bindings if present
    (when harness
      (var idx (- (/ (length harness) 2) 1))
      (while (>= idx 0)
        (def var-name (harness (* idx 2)))
        (def sym-var (symbol var-name))
        (set result-body
             ~(let [,sym-var (in ,harness-vals ,idx)]
                ,result-body))
        (-- idx)))

    # Wrap with log-message, report-data, and test context bindings
    (set result-body
         ~(let [log-message (,make-simple-log-fn ,log-msgs ,test-name nil)
                report-data (,make-simple-report-fn ,reported-data ,test-name nil)
                scratch-dir (,make-scratch-dir-fn ,config ,test-name nil)
                should-stop? (,make-should-stop-fn (,config :_graceful-stop-time))
                time-remaining (,make-time-remaining-fn (,config :_hard-kill-time))]
            ,result-body))

    # Wrap result body in IO blocking (tests cannot use print/stdin/stdout/stderr)
    (set result-body
         ~(with-dyns [:out ,blocked-file :err ,blocked-file :in ,blocked-file]
            ,result-body))

    # Wrap in timing and error handling with error source tracking
    ~(fn [,config ,combo ,harness-arg]
       (def ,log-msgs @[])
       (def ,reported-data @{})
       (def ,start-time (os/clock :monotonic))
       (def ,setup-result (,run-harness-setup ,harness-arg ,combo))

       # Check for setup error
       (if (,setup-result :error)
         (do
           (def ,duration (- (os/clock :monotonic) ,start-time))
           # Still run teardown for partial setup
           (,run-harness-teardown ,harness-arg (,setup-result :values))
           (,make-result :fail
                         :error-msg (,setup-result :error)
                         :stack-trace (,setup-result :stack-trace)
                         :error-source :setup-error
                         :duration ,duration
                         :log-messages ,log-msgs
                         :reported-data ,reported-data))
         # Setup succeeded - run test
         (do
           (def ,harness-vals (,setup-result :values))
           (try
             (do
               ,result-body
               (def ,duration (- (os/clock :monotonic) ,start-time))
               (def ,teardown-result (,run-harness-teardown ,harness-arg ,harness-vals))
               # Check for teardown error (test passed but teardown failed)
               (if (,teardown-result :error)
                 (,make-result :fail
                               :error-msg (,teardown-result :error)
                               :stack-trace (,teardown-result :stack-trace)
                               :error-source :teardown-error
                               :duration ,duration
                               :log-messages ,log-msgs
                               :reported-data ,reported-data)
                 (,make-result :pass
                               :duration ,duration
                               :log-messages ,log-msgs
                               :reported-data ,reported-data)))
             ([err fib]
               (def ,duration (- (os/clock :monotonic) ,start-time))
               (,run-harness-teardown ,harness-arg ,harness-vals)
               (,make-result :fail
                             :error-msg (string err)
                             :stack-trace (,get-stacktrace-string fib err)
                             :error-source :test-error
                             :duration ,duration
                             :log-messages ,log-msgs
                             :reported-data ,reported-data))))))))

(defn- build-matrix-test-body
  "Build the run function body for a matrix test with var bindings.
   Injects log-message and report-data functions into the test scope."
  [body matrix harness test-name]
  (with-syms [config combo harness-arg start-time duration setup-result
              harness-vals teardown-result combo-snapshot mutation-err
              log-msgs reported-data]
    (var result-body ~(do ,;body))

    # Add harness var bindings (innermost)
    (when harness
      (var idx (- (/ (length harness) 2) 1))
      (while (>= idx 0)
        (def var-name (harness (* idx 2)))
        (def sym-var (symbol var-name))
        (set result-body
             ~(let [,sym-var (in ,harness-vals ,idx)]
                ,result-body))
        (-- idx)))

    # Add matrix var bindings (outer - these are what user sees)
    (when matrix
      (each k (reverse (keys matrix))
        (def sym-k (symbol k))
        (set result-body
             ~(let [,sym-k (,combo ,k)]
                ,result-body))))

    # Wrap with log-message, report-data, and test context bindings
    (set result-body
         ~(let [log-message (,make-simple-log-fn ,log-msgs ,test-name ,combo)
                report-data (,make-simple-report-fn ,reported-data ,test-name ,combo)
                scratch-dir (,make-scratch-dir-fn ,config ,test-name ,combo)
                should-stop? (,make-should-stop-fn (,config :_graceful-stop-time))
                time-remaining (,make-time-remaining-fn (,config :_hard-kill-time))]
            ,result-body))

    # Wrap result body in IO blocking (tests cannot use print/stdin/stdout/stderr)
    (set result-body
         ~(with-dyns [:out ,blocked-file :err ,blocked-file :in ,blocked-file]
            ,result-body))

    # Wrap in timing, mutation detection, and error handling with error source tracking
    ~(fn [,config ,combo ,harness-arg]
       (def ,log-msgs @[])
       (def ,reported-data @{})
       (def ,start-time (os/clock :monotonic))
       (def ,combo-snapshot (,snapshot-combo ,combo))
       (def ,setup-result (,run-harness-setup ,harness-arg ,combo))

       # Check for setup error
       (if (,setup-result :error)
         (do
           (def ,duration (- (os/clock :monotonic) ,start-time))
           (,run-harness-teardown ,harness-arg (,setup-result :values))
           (,make-result :fail
                         :error-msg (,setup-result :error)
                         :stack-trace (,setup-result :stack-trace)
                         :error-source :setup-error
                         :duration ,duration
                         :log-messages ,log-msgs
                         :reported-data ,reported-data))
         # Setup succeeded - run test
         (do
           (def ,harness-vals (,setup-result :values))
           (try
             (do
               ,result-body
               (def ,duration (- (os/clock :monotonic) ,start-time))
               (def ,teardown-result (,run-harness-teardown ,harness-arg ,harness-vals))
               # Check for mutation first
               (if-let [,mutation-err (,check-mutation ,combo-snapshot ,combo)]
                 (,make-result :fail
                               :error-msg ,mutation-err
                               :error-source :test-error
                               :duration ,duration
                               :log-messages ,log-msgs
                               :reported-data ,reported-data)
                 # Check for teardown error
                 (if (,teardown-result :error)
                   (,make-result :fail
                                 :error-msg (,teardown-result :error)
                                 :stack-trace (,teardown-result :stack-trace)
                                 :error-source :teardown-error
                                 :duration ,duration
                                 :log-messages ,log-msgs
                                 :reported-data ,reported-data)
                   (,make-result :pass
                                 :duration ,duration
                                 :log-messages ,log-msgs
                                 :reported-data ,reported-data))))
             ([err fib]
               (def ,duration (- (os/clock :monotonic) ,start-time))
               (,run-harness-teardown ,harness-arg ,harness-vals)
               (,make-result :fail
                             :error-msg (string err)
                             :stack-trace (,get-stacktrace-string fib err)
                             :error-source :test-error
                             :duration ,duration
                             :log-messages ,log-msgs
                             :reported-data ,reported-data))))))))

(defn- build-coordinated-test-body
  "Build the run function body for a coordinated test.
   Coordinated tests have inner def-tests as participants that run concurrently.
   
   Each participant's body gets local bindings for `emit`, `await`, and `report-data`
   that close over the coordinator and participant name - NO global vars.
   
   If spawn-type is provided as an array (e.g., [:fiber :thread :subprocess]),
   it acts as a matrix dimension - the coordinated test runs once for each spawn type.
   
   Matrix variables from the coordinated test's :matrix are bound as local variables
   in each participant body (e.g., :protocol becomes `protocol`).
   
   For subprocess mode:
   - Participants are registered with -register-participant- at suite load time
   - The subprocess worker loads the suite and calls run-participant by name
   - NO source code capture/serialization needed
   
   suite-file: Path to the suite file (captured at macro expansion time)
   parallel-limits: Optional table {:fiber N :thread M :subprocess K}
   matrix-keys: Array of matrix key symbols to bind in participant bodies"
  [test-name participants harness spawn-types suite-file matrix-keys
   &opt parallel-limits]
  (with-syms [config combo harness-arg start-time duration setup-result
              harness-vals teardown-result coordinator p-results current-spawn-type]
    # Build participant registration calls and run function specs
    (def registration-calls @[])
    (def participant-specs @[])

    (each p participants
      (def p-parsed (parse-def-test-args (tuple/slice p 1)))
      (def p-name (p-parsed :name))
      (def p-body (p-parsed :body))
      (def p-count (p-parsed :count))

      # Build the participant's run function
      # This function receives emit/await/report-data/log-message as params
      # (set by run-participant). Also bind matrix variables from cfg.
      (var wrapped-body ~(do ,;p-body))

      # Add scratch-dir, should-stop?, time-remaining bindings
      (set wrapped-body
           ~(let [scratch-dir (,make-scratch-dir-fn cfg (cfg :test-name) pname)
                  should-stop? (,make-should-stop-fn (cfg :_graceful-stop-time))
                  time-remaining (,make-time-remaining-fn (cfg :_hard-kill-time))]
              ,wrapped-body))

      # Bind matrix variables from cfg (extract each matrix key)
      (when (and matrix-keys (> (length matrix-keys) 0))
        (var bindings @[])
        (each key matrix-keys
          (def sym-key (symbol key))
          (array/push bindings sym-key)
          (array/push bindings ~(get cfg ,key)))
        (set wrapped-body
             ~(let [,;bindings]
                ,wrapped-body)))

      (def p-run-fn
        ~(fn [cfg coord pname emit await report-data log-message]
           ,wrapped-body))

      # Register the participant with suite-state for subprocess access
      # The registration key is "test-name/participant-name"
      (def reg-key (string test-name "/" p-name))
      (array/push registration-calls
                  ~(-register-participant- ,test-name ,p-name ,p-run-fn))

      # Build participant spec for run-coordinated-test
      # For subprocess mode, coordinated.janet will need the suite-file path
      # Also include test-name so subprocess can find the right participant
      # Note: count is stored as :default-count - actual count resolved at runtime from combo
      # using <participant-name>-count key (e.g., server-count, client-host-count)
      (def count-key (keyword (string p-name "-count")))
      (array/push participant-specs
                  ~@{:name ,p-name
                     :run-fn ,p-run-fn
                     :default-count ,(or p-count 1)
                     :count-key ,count-key
                     :test-name ,test-name}))

    # If spawn-types is provided, get the spawn-type from combo
    # Otherwise default to :fiber
    (def spawn-type-expr
      (if spawn-types
        ~(,combo :spawn-type)
        :fiber))

    # The generated code includes:
    # 1. Registration calls at definition time (so participants are in suite-state)
    # 2. The run function that executes the coordinated test
    ~(do
       # Register participants for subprocess access
       ,;registration-calls

       # Return the run function
       (fn [,config ,combo ,harness-arg]
         (def ,start-time (os/clock :monotonic))
         (def ,setup-result (,run-harness-setup ,harness-arg ,combo))

         # Check for setup error
         (if (,setup-result :error)
           (do
             (def ,duration (- (os/clock :monotonic) ,start-time))
             (,run-harness-teardown ,harness-arg (,setup-result :values))
             (,make-result :fail
                           :error-msg (,setup-result :error)
                           :stack-trace (,setup-result :stack-trace)
                           :error-source :setup-error
                           :duration ,duration))
           # Setup succeeded - run coordinated test
           (do
             (def ,harness-vals (,setup-result :values))
             (try
               (do
                 # Get spawn type from combo (if spawn-type matrix) or default
                 (def ,current-spawn-type ,spawn-type-expr)

                 # Build participant list with counts resolved from combo
                 # Filter settings can override counts via <server-count=2,client-host-count=4>
                 (def participant-list [,;participant-specs])
                 (each p participant-list
                   # Resolve count from combo, falling back to default-count
                   (def count-key (p :count-key))
                   (def resolved-count (or (,combo count-key) (p :default-count) 1))
                   (put p :count resolved-count)
                   # For subprocess mode, pass current file path so worker can load suite
                   (when (= ,current-spawn-type :subprocess)
                     (put p :suite-file ,suite-file)))

                 # Merge combo values into config so participants can access matrix vars
                 (def merged-config (,merge ,config ,combo))

                 # Run coordinated test with all participants (with optional parallel limits)
                 (def ,p-results (,coordinated/run-coordinated-test
                                   participant-list
                                   merged-config
                                   ,current-spawn-type
                                   ,parallel-limits))
                 (def ,duration (- (os/clock :monotonic) ,start-time))
                 (def ,teardown-result (,run-harness-teardown ,harness-arg ,harness-vals))

                 # Check for teardown error
                 (if (,teardown-result :error)
                   (,make-result :fail
                                 :error-msg (,teardown-result :error)
                                 :stack-trace (,teardown-result :stack-trace)
                                 :error-source :teardown-error
                                 :duration ,duration)
                   # Convert coordinated result to test result
                   # Include reported-data from coordinated participants
                   (if (= (,p-results :status) :pass)
                     (,make-result :pass
                                   :duration ,duration
                                   :reported-data (,p-results :reported-data))
                     (,make-result :fail
                                   :error-msg "One or more coordinated participants failed"
                                   :error-source :test-error
                                   :duration ,duration
                                   :reported-data (,p-results :reported-data)))))
               ([err fib]
                 (def ,duration (- (os/clock :monotonic) ,start-time))
                 (,run-harness-teardown ,harness-arg ,harness-vals)
                 (,make-result :fail
                               :error-msg (string err)
                               :stack-trace (,get-stacktrace-string fib err)
                               :error-source :test-error
                               :duration ,duration)))))))))


#
# Public Macros
#

(defn- build-nested-test-registration
  "Build registration code for a potentially nested test.
   This is a helper that can recursively handle nested def-test forms."
  [outer-name outer-matrix outer-harness outer-skip-cases outer-fail-cases
   outer-ensured-cases outer-dedup-groups outer-timeout outer-expected-fail body]

  # Check for nested def-test forms
  (def [non-test-body nested-tests] (extract-nested-def-tests body))

  (if (empty? nested-tests)
    # No nesting - build the run function and register
    (let [merged-matrix (if (or outer-matrix (not (empty? non-test-body))) outer-matrix nil)
          run-fn (if merged-matrix
                   (build-matrix-test-body non-test-body merged-matrix outer-harness outer-name)
                   (build-simple-test-body non-test-body outer-harness outer-name))
          # Store test body as quoted form for failed-form display
          body-str (string/format "%j" non-test-body)]
      ~(-register-test-
         @{:name ,outer-name
           :type ,(if merged-matrix :matrix :simple)
           :matrix ',merged-matrix
           :harness ,outer-harness
           :skip-cases ,outer-skip-cases
           :fail-cases ,outer-fail-cases
           :ensured-cases ,outer-ensured-cases
           :dedup-groups ,outer-dedup-groups
           :timeout ,outer-timeout
           :expected-fail ,outer-expected-fail # For simple expected failures
           :test-body ,body-str
           :run-fn ,run-fn}))

    # Has nested def-test forms - recursively process each
    (do
      (def registrations @[])

      # Add any non-def-test body forms as setup that runs before nested tests
      # For now, we'll require nested tests to not have sibling expressions
      # (the body should only contain def-test forms)
      (when (not (empty? non-test-body))
        (errorf (string "nested def-test: outer test '%s' has non-def-test "
                        "forms mixed with nested def-test. Move setup to harness.")
                outer-name))

      # Process each nested def-test
      (each nested nested-tests
        (def inner-parsed (parse-def-test-args (tuple/slice nested 1)))
        (def inner-name (inner-parsed :name))
        (def inner-matrix (inner-parsed :matrix))
        (def inner-harness (inner-parsed :harness))
        (def inner-skip-cases (or (inner-parsed :skip-cases) @[]))
        (def inner-fail-cases (or (inner-parsed :fail-cases) @[]))
        (def inner-ensured-cases (or (inner-parsed :ensured-cases) @[]))
        (def inner-dedup-groups (or (inner-parsed :dedup-groups) @[]))
        (def inner-timeout (inner-parsed :timeout))
        (def inner-expected-fail (inner-parsed :expected-fail))
        (def inner-body (inner-parsed :body))

        # Merge outer and inner
        (def combined-name (string outer-name "/" inner-name))
        (def combined-matrix (merge-matrices outer-matrix inner-matrix))
        (def combined-harness (merge-harness outer-harness inner-harness))
        (def combined-skip (merge-skip-cases outer-skip-cases inner-skip-cases))
        (def combined-fail (merge-skip-cases outer-fail-cases inner-fail-cases))
        (def combined-ensured (merge-skip-cases outer-ensured-cases inner-ensured-cases))
        (def combined-dedup (merge-skip-cases outer-dedup-groups inner-dedup-groups))
        # Inner timeout overrides outer
        (def combined-timeout (or inner-timeout outer-timeout))
        # Inner expected-fail overrides outer
        (def combined-expected-fail (or inner-expected-fail outer-expected-fail))

        # Recursively build (handles deeply nested cases)
        (array/push registrations
                    (build-nested-test-registration
                      combined-name combined-matrix combined-harness
                      combined-skip combined-fail combined-ensured combined-dedup
                      combined-timeout combined-expected-fail inner-body)))

      ~(do ,;registrations))))

(defmacro def-test
  ``Define a test within a suite.
   
   Supports nesting: inner def-test inherits outer's matrix, harness, etc.
   Supports coordinated: inner def-tests run as coordinated participants.
   
   Usage:
     (def-test "test name"
       :type :simple|:matrix|:coordinated
       :matrix {:var1 [val1 val2] :var2 [val3 val4]}
       :harness [:varname {:setup (fn [cfg ctx] ...) :close (fn [val] ...)}]
       :skip-cases [{:var1 val1} "reason"]
       :fail-cases [{:var1 val2} "expected failure reason"]
       :skip-reason "why skipped"
       body...)
   
   Nested example:
     (def-test "outer"
       :type :matrix
       :matrix {:a [1 2]}
       (def-test "inner"
         :type :matrix
         :matrix {:b [3 4]}
         (assert (< a b))))  ; sees both a and b
   
   Coordinated example:
     (def-test "server-client"
       :type :coordinated
       (def-test "server"
         (emit :ready)
         (serve))
       (def-test "client"
         (await :server :ready)
         (connect)))
   
   Coordinated with spawn-type matrix:
     (def-test "multi-spawn echo"
       :type :coordinated
       :spawn-type [:fiber :thread]  ; runs test with each spawn type
       (def-test "server" ...)
       (def-test "client" ...))``
  [& args]
  (def parsed (parse-def-test-args args))
  (def test-name (parsed :name))
  (def test-type (or (parsed :type) :simple))
  (def matrix (parsed :matrix))
  (def harness (parsed :harness))
  (def skip-cases (or (parsed :skip-cases) @[]))
  (def fail-cases (or (parsed :fail-cases) @[]))
  (def ensured-cases (or (parsed :ensured-cases) @[]))
  (def dedup-groups (or (parsed :dedup-groups) @[]))
  (def timeout (parsed :timeout))
  (def skip-reason (parsed :skip-reason))
  (def expected-fail (parsed :expected-fail)) # For simple tests
  (def spawn-type (parsed :spawn-type))
  (def parallel-limits (parsed :parallel))
  (def body (parsed :body))

  # Handle skip at top level
  (if skip-reason
    ~(-register-test-
       @{:name ,test-name
         :type :simple
         :skip-reason ,skip-reason
         :run-fn (fn [cfg combo harness] nil)})

    # Handle different test types
    (case test-type
      :coordinated
      # Coordinated test - inner def-tests are participants
      (let [[non-tests participants] (extract-nested-def-tests body)]
        (when (not (empty? non-tests))
          (errorf "coordinated test '%s' should only contain participant def-tests" test-name))
        (when (empty? participants)
          (errorf "coordinated test '%s' requires at least one participant def-test" test-name))

        # If spawn-type is provided as array, create a matrix with it
        (def effective-matrix
          (if spawn-type
            (if matrix
              (merge matrix @{:spawn-type spawn-type})
              @{:spawn-type spawn-type})
            matrix))

        # Capture suite file at macro expansion time (in the suite file context)
        (def suite-file-for-subprocess (dyn :current-file))

        # Extract matrix keys to bind in participant bodies
        (def matrix-keys (when effective-matrix (keys effective-matrix)))

        (def run-fn
          (build-coordinated-test-body test-name participants harness
                                       spawn-type suite-file-for-subprocess
                                       matrix-keys parallel-limits))

        # If we have a matrix (either from spawn-type or explicit), register as matrix test
        (if effective-matrix
          ~(-register-test-
             @{:name ,test-name
               :type :matrix # Matrix because of spawn-type dimension
               :matrix ',effective-matrix
               :harness ,harness
               :skip-cases ,skip-cases
               :fail-cases ,fail-cases
               :timeout ,timeout
               :parallel ,parallel-limits
               :run-fn ,run-fn})
          ~(-register-test-
             @{:name ,test-name
               :type :coordinated
               :harness ,harness
               :timeout ,timeout
               :parallel ,parallel-limits
               :run-fn ,run-fn})))

      # Default: use nested handler which detects and processes nested def-tests
      (build-nested-test-registration
        test-name matrix harness skip-cases fail-cases ensured-cases
        dedup-groups timeout expected-fail body))))

(defmacro def-suite
  ``Define a test suite. Wraps entire suite body - no endsuite needed.
   
   Suites are NOT directly runnable. The runner imports the suite module
   and calls assay-main via subprocess.
   
   For coordinated tests with :spawn-type :subprocess, the worker subprocess
   imports this suite and calls run-participant to execute a specific participant.
   
   Usage:
     (def-suite :name "My Suite"
       (def-test "test 1" ...)
       (def-test "test 2" ...))``
  [& args]
  (def parsed (parse-def-suite-args args))
  (def suite-name (parsed :name))
  (def body (parsed :body))

  # Note: We use literal 'suite-state' symbol (not gensym) so that
  # suite-worker-ext can find it when loading the suite module.
  # Suites are modules, NOT executables - no main function.
  ~(upscope
     # Create suite state - exported as 'suite-state' for worker to find
     (def suite-state
       @{:name ,suite-name
         :tests @[]
         :participants @{} # For coordinated test subprocess support
         :config @{}})

     # Define test registration function for this suite
     (defn -register-test- [test-info]
       (array/push (suite-state :tests) test-info))

     # Define participant registration for coordinated subprocess tests
     # Called by def-test :type :coordinated to register participant run functions
     (defn -register-participant- [test-name participant-name run-fn]
       (def key (string test-name "/" participant-name))
       (put (suite-state :participants) key run-fn))

     # Execute the suite body (registers tests)
     ,;body

     # run-participant: Entry point for subprocess workers running coordinated tests
     # Worker calls this with participant info to execute a specific participant
     (defn run-participant [participant-key instance config coordinator]
       "Run a registered participant by name. Called by coordinated-worker subprocess.
        participant-key can be:
        - Full key: 'test-name/participant-name' (exact match)
        - Just participant name: 'sender' (suffix match for backwards compat)"
       # Find the participant run function
       # Participants are registered as "test-name/participant-name"
       # First try exact match, then fall back to suffix match
       (var run-fn nil)

       # Exact match first
       (set run-fn (get (suite-state :participants) participant-key))

       # If no exact match, try suffix match (backwards compat for just "sender")
       (unless run-fn
         (each [key fn] (pairs (suite-state :participants))
           (when (string/has-suffix? (string "/" participant-key) key)
             (set run-fn fn)
             (break))))

       (unless run-fn
         (error (string "Unknown participant: " participant-key
                        ". Available: " (string/join (keys (suite-state :participants)) ", "))))

       # Extract the simple participant name from the key for emit/await
       (def simple-name
         (if-let [idx (string/find "/" participant-key)]
           (string/slice participant-key (+ idx 1))
           participant-key))

       # Create local coordination functions bound to this coordinator/participant
       (def instance-name (if (and instance (> instance 0))
                            (string simple-name "#" instance)
                            simple-name))
       (def emit (,coordinated-make-emit-fn coordinator instance-name))
       (def await (,coordinated-make-await-fn coordinator))
       (def report-data (,coordinated-make-report-fn coordinator instance-name))
       (def log-message (,coordinated-make-log-fn coordinator instance-name))

       # Run the participant with IO blocked (consistency with fiber/thread modes)
       # Uses test-exec/blocked-io for consistency
       (with-dyns [:out ,test-exec/blocked-io :err ,test-exec/blocked-io :in ,test-exec/blocked-io]
         (run-fn config coordinator instance-name emit await report-data log-message)))))

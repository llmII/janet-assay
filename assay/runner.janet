# Runner module - def-runner macro
#
# The runner:
# 1. Parses CLI args
# 2. Discovers suite files
# 3. Launches each suite via unified worker (subprocess)
# 4. Sends command via worker IPC, receives results
# 5. Aggregates and displays results
#
# CRITICAL: Suites ALWAYS run in subprocesses via unified worker. This is non-negotiable.

(import ./jdn)
(import ./wire)
(import ./worker)
(import ./worker-ipc :as ipc)
(import ./output)
(import ./config)
(import ./json)
(import ./scratch)
(import ./filter :as test-filter)
(import spork/path)

#
# Suite discovery
#

(defn- discover-suites
  "Find all .janet files in a directory, excluding dot-files.
   Does NOT recurse into subdirectories."
  [dir]
  (def files @[])
  (when (os/stat dir)
    (each entry (os/dir dir)
      (when (and (string/has-suffix? ".janet" entry)
                 (not (string/has-prefix? "." entry)))
        (array/push files (string dir "/" entry)))))
  files)

(defn- discover-suites-with-pattern
  "Find suite files matching a path pattern.
   Pattern can be:
   - A directory path: 'suites/unit' -> finds all *.janet in that dir
   - A glob pattern: 'suites/unit/*.janet' -> matches that pattern
   Does NOT recurse into subdirectories."
  [pattern]
  (cond
    # If pattern ends with *.janet, treat as glob
    (string/has-suffix? "*.janet" pattern)
    (let [dir (string/slice pattern 0 (- (length pattern) 8)) # Remove "/*.janet"
          files @[]]
      (when (os/stat dir)
        (each entry (os/dir dir)
          (when (and (string/has-suffix? ".janet" entry)
                     (not (string/has-prefix? "." entry)))
            (array/push files (string dir "/" entry)))))
      files)

    # If pattern is a specific file
    (string/has-suffix? ".janet" pattern)
    (if (os/stat pattern) @[pattern] @[])

    # Otherwise treat as directory
    (discover-suites pattern)))

(defn- discover-categories
  "Find all subdirectories of the suites directory.
   Does NOT recurse into subdirectories."
  [suites-dir]
  (def categories @[])
  (when (os/stat suites-dir)
    (each entry (os/dir suites-dir)
      (def path (string suites-dir "/" entry))
      (def stat (os/stat path))
      (when (and stat
                 (= (stat :mode) :directory)
                 (not (string/has-prefix? "." entry)))
        (array/push categories entry))))
  categories)

(defn- normalize-categories
  "Normalize categories to consistent format.
   Input can be:
   - nil: auto-discover from suites-dir
   - array: ['unit' 'integration'] - auto-construct paths from suites-dir
   - table: {:unit 'suites/unit' :coverage 'suites/coverage/*.janet'}
   Returns: array of {:name 'unit' :pattern 'suites/unit'}
   
   For table/struct format, patterns are prefixed with base-dir if not absolute."
  [categories suites-dir &opt base-dir]
  (default base-dir "")
  (cond
    # Table format: {:unit "path" ...}
    (table? categories)
    (seq [[k v] :pairs categories]
      {:name (string k)
       :pattern (if (path/abspath? v) v (path/join base-dir v))})

    (struct? categories)
    (seq [[k v] :pairs categories]
      {:name (string k)
       :pattern (if (path/abspath? v) v (path/join base-dir v))})

    # Array format: ["unit" "integration"]  
    (indexed? categories)
    (map |(do {:name $ :pattern (path/join suites-dir $)}) categories)

    # nil: auto-discover
    (let [discovered (discover-categories suites-dir)]
      (map |(do {:name $ :pattern (string suites-dir "/" $)}) discovered))))

#
# Parallel config parsing
#

(defn- parse-parallel-config
  "Parse --parallel value into a config table.
   Accepts:
   - A number: '4' -> {:subprocess 4}  (subprocess is default for isolation)
   - A spec: 'fiber:4,thread:2,subprocess:2' -> {:fiber 4 :thread 2 :subprocess 2}
   Returns nil if input is nil."
  [val]
  (when val
    (if (string/find ":" val)
      # Complex format: fiber:N,thread:N,subprocess:N
      (do
        (def result @{})
        (each part (string/split "," val)
          (def parts (string/split ":" part))
          (when (= (length parts) 2)
            (def [key num] parts)
            (when (and key num)
              (put result (keyword key) (scan-number num)))))
        (if (empty? result) nil result))
      # Simple number format -> default to subprocess (best isolation)
      (let [n (scan-number val)]
        (when n {:subprocess n})))))

#
# Subprocess execution via unified worker - CORE FUNCTIONALITY
#

(defn run-suite-subprocess
  "Launch a suite in a subprocess via unified worker, send command, receive results.
   
   This spawns a generic worker subprocess, loads suite-worker-ext extension,
   then sends :load-suite to load the suite module.
   
   Suites are modules (NOT executables) - they export suite-state and functions.
   The worker loads the suite module and calls the exported functions."
  [suite-file cmd &opt config]
  # Make the suite file path absolute for reliable execution
  (def abs-suite-file (path/abspath suite-file))

  # Add suite-file to config for subprocess parallelism support
  (def full-config (if config
                     (merge config @{:suite-file abs-suite-file})
                     @{:suite-file abs-suite-file}))

  # Extension paths - use module-style paths that work via require
  # The worker subprocess inherits JANET_PATH and module/paths
  (def suite-ext-path "assay/suite-worker-ext")
  (def combo-ext-path "assay/combo-worker-ext")

  # Spawn a generic worker subprocess with suite and combo extensions
  (def w (worker/spawn :subprocess :extensions [suite-ext-path combo-ext-path]))

  (defer (do
           (:shutdown w)
           (:close w))
    (try
      (do
        # First load the suite module
        (def load-result (:call w :load-suite 30 :file abs-suite-file))
        (unless (and load-result (= (load-result :status) :ok))
          (break @{:passed 0
                   :failed 1
                   :skipped 0
                   :tests @[@{:status :fail
                              :name suite-file
                              :error (string "Failed to load suite: "
                                             (or (load-result :error) "unknown error"))}]
                   :suite-file suite-file}))

        # Now send the actual command
        # Suite run timeout should be generous - large suites can take a long time
        (def suite-timeout (or (full-config :suite-timeout) 3600)) # Default 1 hour
        (def suite-graceful (or (full-config :suite-graceful) -30)) # Default 30s before timeout

        # Calculate graceful stop time (negative means before timeout)
        (def graceful-delay
          (if (< suite-graceful 0)
            (max 0 (+ suite-timeout suite-graceful)) # e.g., 3600 + (-30) = 3570
            suite-graceful)) # Positive = explicit delay before graceful signal

        # For :run command, set up graceful timeout signaling
        (var results nil)
        (var graceful-sent false)

        (case cmd
          :get-name (set results (:call w :get-name 30))
          :list (set results (:call w :list 30 :config full-config))
          :run
          (do
            # Send run command
            (:send w {:cmd :run :config full-config})

            # Start graceful timer if there's time for it
            (when (and (> graceful-delay 0) (< graceful-delay suite-timeout))
              (ev/spawn
                (ev/sleep graceful-delay)
                (when (not graceful-sent)
                  (set graceful-sent true)
                  (try
                    (:send w {:cmd :graceful-stop})
                    ([_] nil))))) # Ignore errors if worker already gone

            # Wait for response with full timeout
            (set results (:recv w suite-timeout)))

          # Default case
          (set results (:call w cmd 120 :config full-config)))

        (if results
          (do
            # Convert struct to table if needed (JDN decode returns structs)
            (def results-table (if (struct? results) (table ;(kvs results)) results))
            (put results-table :suite-file suite-file)
            results-table)
          # Failed to get results - create error result
          @{:passed 0
            :failed 1
            :skipped 0
            :tests @[@{:status :fail
                       :name suite-file
                       :error "Failed to get results from subprocess (timeout)"}]
            :suite-file suite-file}))
      ([err]
        # Error during communication
        @{:passed 0
          :failed 1
          :skipped 0
          :tests @[@{:status :fail
                     :name suite-file
                     :error (string "Subprocess communication error: " err)}]
          :suite-file suite-file}))))

(defn get-suite-name
  "Get the def-suite :name from a suite file by querying via subprocess."
  [suite-file]
  (def result (run-suite-subprocess suite-file :get-name))
  (if (result :name)
    (result :name)
    # Fallback to filename if query failed
    (path/basename suite-file)))

#
# Display functions - delegate to output module
#

(defn- print-test-result-item
  "Print a single test result using output module."
  [result]
  (output/print-test-result result))

(defn- print-suite-results
  "Print results for a single suite."
  [results]
  (def suite-file (results :suite-file))
  (def passed (or (results :passed) 0))
  (def failed (or (results :failed) 0))
  (def skipped (or (results :skipped) 0))
  (def expected-failed (or (results :expected-failed) 0))
  (def filtered (or (results :filtered) 0))
  (def name (or (results :name) suite-file))

  # Calculate total suite timing from individual tests
  (var suite-timing 0)
  (when (results :tests)
    (each result (results :tests)
      (when (result :duration)
        (+= suite-timing (result :duration)))))

  # Print suite header and individual test results
  (when (output/show-combos?)
    (output/print-suite-header name)
    (when (results :tests)
      (each result (results :tests)
        (print-test-result-item result))))

  # Print matrix summaries (per-suite)
  (when (results :matrix-summaries)
    (each summary (results :matrix-summaries)
      (output/print-matrix-summary summary)))

  # Print suite summary with timing
  (output/print-suite-result name passed failed skipped expected-failed filtered
                             (when (> suite-timing 0) suite-timing))

  # Print suite memory summary if memory tracking enabled
  (when (output/memory-tracking-enabled?)
    (var suite-mem-before 0)
    (var suite-mem-after 0)
    (var test-count 0)
    (when (results :tests)
      (each result (results :tests)
        (when (result :memory)
          (def mem (result :memory))
          (when (and (mem :before) (mem :after))
            (+= suite-mem-before (mem :before))
            (+= suite-mem-after (mem :after))
            (++ test-count)))))
    (when (> test-count 0)
      (output/print-suite-memory-summary name suite-mem-before suite-mem-after test-count))))

(defn- aggregate-results
  "Aggregate results from all suites including timing and memory."
  [all-results]
  (var total-passed 0)
  (var total-failed 0)
  (var total-skipped 0)
  (var total-expected-failed 0)
  (var total-timed-out 0)
  (var total-filtered 0)
  (var total-timing 0)
  (var total-mem-before 0)
  (var total-mem-after 0)
  (var total-test-count 0)
  (var total-suite-count 0)

  (each results all-results
    (++ total-suite-count)
    (+= total-passed (or (results :passed) 0))
    (+= total-failed (or (results :failed) 0))
    (+= total-skipped (or (results :skipped) 0))
    (+= total-expected-failed (or (results :expected-failed) 0))
    (+= total-timed-out (or (results :timed-out) 0))
    (+= total-filtered (or (results :filtered) 0))
    # Sum timing and memory from all tests in this suite
    (when (results :tests)
      (each test (results :tests)
        (++ total-test-count)
        (when (test :duration)
          (+= total-timing (test :duration)))
        (when (test :memory)
          (def mem (test :memory))
          (when (and (mem :before) (mem :after))
            (+= total-mem-before (mem :before))
            (+= total-mem-after (mem :after)))))))

  {:passed total-passed
   :failed total-failed
   :skipped total-skipped
   :expected-failed total-expected-failed
   :timed-out total-timed-out
   :filtered total-filtered
   :timing total-timing
   :mem-before total-mem-before
   :mem-after total-mem-after
   :test-count total-test-count
   :suite-count total-suite-count})

(defn- print-final-summary
  "Print final summary of all results.
   wall-clock-duration is actual elapsed time from runner start to end.
   filtered-tests is the count of test combos filtered out at the runner level."
  [all-results &opt category-count wall-clock-duration filtered-tests]
  (def totals (aggregate-results all-results))

  # Add runner-level filtered tests to the filtered count
  (def total-filtered (+ (or (totals :filtered) 0) (or filtered-tests 0)))

  # Print total memory summary FIRST if memory tracking enabled
  (when (output/memory-tracking-enabled?)
    (when (and (> (totals :mem-before) 0) (> (totals :test-count) 0))
      (output/print-total-memory-summary
        (totals :mem-before)
        (totals :mem-after)
        (or category-count 1)
        (totals :suite-count)
        (totals :test-count))))

  # Then print the final totals and pass/fail message
  (output/print-final-summary
    (totals :passed)
    (totals :failed)
    (totals :skipped)
    (totals :expected-failed)
    (totals :timed-out)
    total-filtered
    (totals :timing)
    wall-clock-duration)

  (= (totals :failed) 0))

(defn- list-suites
  "List available suites with their def-suite names."
  [suites-dir categories]
  (each cat categories
    (printf "\n%s:" cat)
    (def suites (discover-suites (path/join suites-dir cat)))
    (each suite suites
      (def name (get-suite-name suite))
      (def filename (path/basename suite))
      (printf "  %s (%s)" name filename))))

(defn- list-categories-mode
  "Print category listing."
  [categories get-name-fn]
  (var total 0)
  (print "Categories:")
  (each cat categories
    (++ total)
    (printf "  %s" (get-name-fn cat)))
  (printf "\nTotal: %d categories" total))

(defn- list-suites-mode
  "Print suite listing."
  [categories get-name-fn get-suites-fn run-suite-fn suite-filter]
  (var total-categories 0)
  (var total-suites 0)
  (var filtered-suites 0)

  (each cat categories
    (++ total-categories)
    (printf "\n[%s]" (get-name-fn cat))
    (def suites (get-suites-fn cat))
    (each suite suites
      (def name (run-suite-fn suite :get-name))
      (def suite-name (or (name :name) (path/basename suite)))
      (++ total-suites)
      (if (and suite-filter (not (string/find suite-filter suite-name)))
        (++ filtered-suites)
        (printf "  %s" suite-name))))

  (printf "\nTotal: %d suites" total-suites)
  (when (> filtered-suites 0)
    (printf " (%d filtered)" filtered-suites)))

(defn- list-tests-mode
  "Print test listing."
  [categories get-name-fn get-suites-fn run-suite-fn config show-combos]
  (def suite-filter (config :suite-filter))
  (def test-filter (config :test-filter))

  (var total-categories 0)
  (var total-suites 0)
  (var total-tests 0)
  (var filtered-suites 0)
  (var filtered-tests 0)

  (each cat categories
    (++ total-categories)
    (printf "\n[%s]" (get-name-fn cat))
    (def suites (get-suites-fn cat))
    (each suite suites
      (def info (run-suite-fn suite :list config))
      (def suite-name (or (info :name) (path/basename suite)))
      (++ total-suites)
      (if (and suite-filter (not (string/find suite-filter suite-name)))
        (do
          (++ filtered-suites)
          (+= filtered-tests (length (or (info :tests) @[]))))
        (do
          (printf "  %s:" suite-name)
          (each test (or (info :tests) @[])
            (def test-name (test :name))
            (def combo-count (or (test :combo-count) 1))
            (++ total-tests)
            (if (and test-filter (not (string/find test-filter test-name)))
              (++ filtered-tests)
              (if (and show-combos (> combo-count 1))
                (printf "    %s [%d combos]" test-name combo-count)
                (printf "    %s" test-name))))))))

  (printf "\nTotal: %d tests in %d suites" total-tests total-suites)
  (when (or (> filtered-suites 0) (> filtered-tests 0))
    (printf " (filtered: %d suites, %d tests)" filtered-suites filtered-tests)))

(defn- list-enhanced-impl
  "Unified implementation of enhanced listing.
   get-name-fn: function to get category name from cat
   get-suites-fn: function to get suites from cat"
  [categories config mode run-suite-fn get-name-fn get-suites-fn]
  (def suite-filter (config :suite-filter))

  (case mode
    "categories" (list-categories-mode categories get-name-fn)
    "suites" (list-suites-mode categories get-name-fn get-suites-fn run-suite-fn suite-filter)
    "tests" (list-tests-mode categories get-name-fn get-suites-fn run-suite-fn config false)
    "all" (list-tests-mode categories get-name-fn get-suites-fn run-suite-fn config true)
    # Default: same as suites
    (list-suites-mode categories get-name-fn get-suites-fn run-suite-fn suite-filter)))

(defn- list-enhanced
  "Enhanced listing with different modes.
   mode: categories|suites|tests|all"
  [suites-dir categories config mode run-suite-fn]
  (list-enhanced-impl
    categories config mode run-suite-fn
    identity # categories are already strings
    |(discover-suites (string suites-dir "/" $))))

(defn- list-enhanced-normalized
  "Enhanced listing with different modes using normalized category format.
   mode: categories|suites|tests|all
   categories: array of {:name 'unit' :pattern 'suites/unit'}"
  [categories config mode run-suite-fn]
  (list-enhanced-impl
    categories config mode run-suite-fn
    |($ :name)
    |(discover-suites-with-pattern ($ :pattern))))

#
# Runner helper functions (extracted for reduced complexity)
#

(defn- make-argparse-params
  "Build the argparse parameters table."
  []
  {"list" {:kind :option :short "l"
           :help "List mode: categories|suites|tests|all (no arg = suites)"}
   "filter" {:kind :option :short "f"
             :help "Unified filter: category/suite/test[matrix]<coordinated>"}
   "skip" {:kind :option
           :help "Skip filter (same syntax as --filter, tests matching skipped)"}
   "matrix-sample" {:kind :option :help "Sample N combos or name:N per matrix"}
   "verbosity" {:kind :option
                :help "Verbosity level 0-6 (use --verbosity help for details)"}
   "display" {:kind :option :help "Display mode: pretty (Unicode) or plain (ASCII)"}
   "show" {:kind :accumulate :help "Set display group level (group:level)"}
   "json" {:kind :option :help "Write JSON output to file"}
   "output-dir" {:kind :option :short "o" :help "Directory for all output files"}
   "scratch-dir" {:kind :option
                  :help "Scratch directory for test temp files"}
   "wrapper" {:kind :option :help "Wrapper command (e.g., valgrind)"}
   "parallel" {:kind :option :short "j"
               :help "Test parallelism: N or fiber:N,thread:N,subprocess:N"}
   "dry-run" {:kind :flag :help "Show what would run without running"}
   "ensured-only" {:kind :flag :help "Run only ensured combos (quick smoke test)"}
   "timeout" {:kind :option :help "Global test timeout in seconds"}
   "show-forms" {:kind :flag :help "Show failing assertion forms"}
   "memory" {:kind :flag :help "Track memory usage per test"}
   "suite-timeout" {:kind :option :help "Suite timeout in seconds (default: 3600)"}
   "suite-graceful" {:kind :option
                     :help "Seconds before suite timeout to signal graceful shutdown"}
   "configure-symlink" {:kind :option
                        :help "Create BEJ symlink config (format: name:k=v,k=v)"}
   "read-symlink" {:kind :option :help "Read and display BEJ symlink config"}
   "filter-help" {:kind :flag :help "Show unified filter syntax help"}
   :default {:kind :accumulate}})

(def- filter-help-text
  ``Unified Filter Syntax
=====================

Basic format: category/suite/test[matrix]<coordinated>

Path segments:
  category       - Filter by category name
  suite          - Filter by suite name (def-suite name)
  test           - Filter by test name (def-test name)
  subtest/...    - Filter nested subtests

Wildcards:
  *              - Match any characters
  ?              - Match single character

Grouping with {}:
  unit/{tls,dtls}        - Match tls OR dtls in unit
  {unit,regression}/tls  - Match tls in unit OR regression

Multiple filters with ,:
  unit/tls,regression/*  - Run unit/tls AND all regression

Matrix params in [...]:
  [size=1024]            - Exact value
  [size=1,2,4,8]         - List of values
  [size=1..10]           - Range (inclusive)
  [size=1024,mode=:fast] - Multiple params

Coordinated params in <...>:
  <parallel=:subprocess>                    - Spawn type
  <parallel=:subprocess,server=1,client=3>  - Participant counts

Negation with !:
  !unit/tls              - Skip tls suite in unit
  Use --skip flag for clearer skip filters

Examples:
  unit                          All tests in unit category
  */tls/*handshake*             Any handshake test in any tls suite
  unit/buffer[size=1..100]      Buffer tests with size 1-100
  unit/{tls,dtls}/perf<parallel=:subprocess>  Perf tests as subprocesses``)

(def- verbosity-help-text
  ``Verbosity Levels:
  0: Summary only (totals)
  1: + Suite results (pass/fail per suite)
  2: + Categories, timing, memory stats, matrix summaries
  4: + Skip reasons, expected-fail reasons
  5: + Individual test/combo results
  6: + Stack traces, failing assertion forms

Display Groups (for --show flag):
  summary        (default level 0)
  suites         (default level 1)
  categories     (default level 2)
  timing         (default level 2)
  memory         (default level 2, requires --memory)
  matrix-summary (default level 2)
  skip-reasons   (default level 4)
  fail-reasons   (default level 4)
  combos         (default level 5)
  stacktraces    (default level 6)
  failing-forms  (default level 6)``)

(defn- handle-symlink-read
  "Handle --read-symlink command and exit."
  [symlink-path]
  (def result (config/read-symlink-config symlink-path))
  (if result
    (do
      (print "Symlink Configuration:")
      (print (string "  Source: " (result :bej-path)))
      (print "  Config:")
      (print (config/format-config-for-display (result :config))))
    (print (string "No BEJ configuration found in: " symlink-path)))
  (os/exit 0))

(defn- handle-symlink-create
  "Handle --configure-symlink command and exit."
  [spec name]
  (def parts (string/split ":" spec 2))
  (def link-name (parts 0))
  (def cfg-spec (if (> (length parts) 1) (parts 1) ""))

  (def cfg @{})
  (when (> (length cfg-spec) 0)
    (each pair (string/split "," cfg-spec)
      (def kv (string/split "=" pair 2))
      (when (= (length kv) 2)
        (def k (keyword (kv 0)))
        (def v-str (kv 1))
        (def v (or (scan-number v-str)
                   (try (jdn/decode v-str) ([_] nil))
                   v-str))
        (put cfg k v))))

  (def base-name (or name "runner"))
  (try
    (do
      (def link-path (config/create-bej-symlink cfg base-name link-name))
      (print (string "Created BEJ symlink: " link-path))
      (print "Configuration:")
      (print (config/format-config-for-display cfg)))
    ([err]
      (eprint (string "Error creating symlink: " err))
      (os/exit 1)))
  (os/exit 0))

(defn- build-cli-config
  "Build CLI config from parsed args and verbosity-from-v."
  [parsed verbosity-from-v parse-parallel-fn config-parse-fn]
  # Parse unified filter if provided
  (def parsed-filters
    (when (parsed "filter")
      (config-parse-fn (parsed "filter"))))

  # Parse skip filter (same syntax but with :negate true)
  (def parsed-skip-filters
    (when (parsed "skip")
      (def filters (config-parse-fn (parsed "skip")))
      # Mark all skip filters as negated
      (each f filters
        (put f :negate true))
      filters))

  # Combine filters and skip filters
  (def all-filters
    (cond
      (and parsed-filters parsed-skip-filters)
      (array/concat @[] parsed-filters parsed-skip-filters)
      parsed-filters parsed-filters
      parsed-skip-filters parsed-skip-filters
      nil))

  @{:verbosity (if (> verbosity-from-v 0)
                 verbosity-from-v
                 (when (parsed "verbosity")
                   (scan-number (parsed "verbosity"))))
    :filters (when (and all-filters (> (length all-filters) 0)) all-filters)
    :matrix-sample (parsed "matrix-sample")
    :json-output (parsed "json")
    :output-dir (parsed "output-dir")
    :scratch-dir (parsed "scratch-dir")
    :wrapper (parsed "wrapper")
    :parallel (parse-parallel-fn (parsed "parallel"))
    :display (when (parsed "display") (keyword (parsed "display")))
    :show (parsed "show")
    :dry-run (parsed "dry-run")
    :ensured-only (parsed "ensured-only")
    :timeout (when (parsed "timeout") (scan-number (parsed "timeout")))
    :suite-timeout (when (parsed "suite-timeout") (scan-number (parsed "suite-timeout")))
    :suite-graceful (when (parsed "suite-graceful") (scan-number (parsed "suite-graceful")))
    :show-forms (parsed "show-forms")
    :memory (parsed "memory")})

(defn- configure-output
  "Configure output module from config."
  [config output-mod]
  ((output-mod 'set-verbosity) (or (config :verbosity) 0))
  (when (config :display)
    ((output-mod 'set-display-mode) (config :display)))
  (when (config :show)
    ((output-mod 'apply-show-flags) (config :show)))
  (when (config :show-forms)
    ((output-mod 'enable-failing-forms)))
  (when (config :memory)
    ((output-mod 'enable-memory-tracking))))

(defn- category-matches-filters
  "Check if category matches any include filter (and no exclude filters).
   
   Note: exclude filters with :suite or :test patterns do NOT exclude at category level
   (they exclude at more specific levels)"
  [cat-name filters]
  (if (empty? filters)
    true # No filters = include all
    (do
      (var included false)
      (var excluded false)
      (each f filters
        (when (f :category)
          (if (test-filter/matches-any-pattern? cat-name (f :category))
            (if (f :negate)
              # Exclude filter - only exclude category if NO suite/test patterns
              (unless (or (f :suite) (f :test))
                (set excluded true))
              (set included true)))))
      # If no include category filter specified at all, include everything
      (def has-include-category-filter (some |(and ($ :category) (not ($ :negate))) filters))
      (and (not excluded)
           (or (not has-include-category-filter) included)))))

(defn- suite-matches-filters
  "Check if suite matches filters (considering category context).
   
   A suite is included if:
   - No include filters exist, OR at least one include filter matches
   - AND no suite-level exclude filter matches
   
   Note: exclude filters with :test patterns do NOT exclude the whole suite
   (they exclude specific tests within the suite)"
  [cat-name suite-name filters]
  (if (empty? filters)
    true # No filters = include all
    (do
      (var included false)
      (var excluded false)
      (each f filters
        # Check if this filter applies to this category
        (def cat-matches (or (nil? (f :category))
                             (test-filter/matches-any-pattern? cat-name (f :category))))
        (when cat-matches
          (if (f :suite)
            # Filter has suite pattern - check it
            (when (test-filter/matches-any-pattern? suite-name (f :suite))
              (if (f :negate)
                # Exclude filter - only exclude suite if NO test pattern
                # (if it has a test pattern, it excludes tests, not suites)
                (unless (f :test)
                  (set excluded true))
                (set included true)))
            # Filter has no suite pattern but matches category - include
            (unless (f :negate)
              (set included true)))))
      # If no include suite filter specified at all, include everything
      (def has-include-suite-filter (some |(and ($ :suite) (not ($ :negate))) filters))
      (and (not excluded)
           (or (not has-include-suite-filter) included)))))

(defn- run-suite-jobs
  "Run suite jobs and collect results with category grouping.
   Uses output module functions directly (not via table lookup)."
  [suite-jobs run-suite-fn get-suite-name-fn]
  (def results @[])
  (var current-cat nil)
  (var cat-passed 0)
  (var cat-failed 0)
  (var cat-skipped 0)
  (var cat-expected-failed 0)
  (var cat-filtered 0)
  (var cat-suite-count 0)
  (var cat-timing 0)
  (var cat-mem-before 0)
  (var cat-mem-after 0)
  (var cat-test-count 0)

  (defn print-cat-summary []
    (when current-cat
      (output/print-category-summary
        current-cat cat-passed cat-failed cat-skipped
        cat-expected-failed cat-filtered cat-suite-count cat-timing)
      (when (output/memory-tracking-enabled?)
        (when (> cat-test-count 0)
          (output/print-category-memory-summary
            current-cat cat-mem-before cat-mem-after
            cat-suite-count cat-test-count)))))

  (each [suite-file cfg cat] suite-jobs
    (when (not= cat current-cat)
      (print-cat-summary)
      (set current-cat cat)
      (set cat-passed 0)
      (set cat-failed 0)
      (set cat-skipped 0)
      (set cat-expected-failed 0)
      (set cat-filtered 0)
      (set cat-suite-count 0)
      (set cat-timing 0)
      (set cat-mem-before 0)
      (set cat-mem-after 0)
      (set cat-test-count 0)
      (output/print-category-header cat))

    (def suite-cfg (merge cfg @{:category cat}))
    (def suite-results (run-suite-fn suite-file :run suite-cfg))
    (put suite-results :name (get-suite-name-fn suite-file))
    (put suite-results :category cat)
    (array/push results suite-results)
    (print-suite-results suite-results)

    (++ cat-suite-count)
    (+= cat-passed (or (suite-results :passed) 0))
    (+= cat-failed (or (suite-results :failed) 0))
    (+= cat-skipped (or (suite-results :skipped) 0))
    (+= cat-expected-failed (or (suite-results :expected-failed) 0))
    (+= cat-filtered (or (suite-results :filtered) 0))
    (when (suite-results :tests)
      (each test (suite-results :tests)
        (++ cat-test-count)
        (when (test :duration)
          (+= cat-timing (test :duration)))
        (when (test :memory)
          (def mem (test :memory))
          (when (and (mem :before) (mem :after))
            (+= cat-mem-before (mem :before))
            (+= cat-mem-after (mem :after)))))))

  (print-cat-summary)
  results)

#
# Main runner generation
#

(defn run-test-runner
  "Main runtime function for test runner. Called by generated main function."
  [runner-config argv]
  (def {:name name
        :suites-dir suites-dir
        :categories categories
        :env-prefix env-prefix
        :script-path script-path} runner-config)

  # Load argparse dynamically
  (def argparse-mod (require "spork/argparse"))
  (def argparse-fn ((argparse-mod 'argparse) :value))

  # Pre-process -v flags before argparse
  (var verbosity-from-v 0)
  (def filtered-argv @[script-path])
  (each arg argv
    (if (peg/match ~(* "-" (some "v") -1) arg)
      (set verbosity-from-v (- (length arg) 1))
      (array/push filtered-argv arg)))

  # Parse args
  (def argparse-params (merge (make-argparse-params) {:args filtered-argv}))
  (def parsed (argparse-fn (string name " - Janet Test Runner") ;(kvs argparse-params)))
  (unless parsed (os/exit 1))

  # Handle help flags (exit early)
  (when (parsed "filter-help")
    (print filter-help-text)
    (os/exit 0))

  (when (= (parsed "verbosity") "help")
    (print verbosity-help-text)
    (os/exit 0))

  # Handle symlink commands (exit early)
  (when (parsed "read-symlink")
    (handle-symlink-read (parsed "read-symlink")))

  (when (parsed "configure-symlink")
    (handle-symlink-create (parsed "configure-symlink") name))

  # Build CLI config
  (def cli-config (build-cli-config parsed verbosity-from-v
                                    parse-parallel-config
                                    config/parse-unified-filter))

  # Resolve full config with priority: CLI > symlink > env > defaults
  (def defaults @{:verbosity 0})
  (def resolved-config (config/resolve-full-config
                         cli-config script-path env-prefix defaults))

  # Configure output module directly
  (output/set-verbosity (or (resolved-config :verbosity) 0))
  (when (resolved-config :display)
    (output/set-display-mode (resolved-config :display)))
  (when (resolved-config :show)
    (output/apply-show-flags (resolved-config :show)))
  (when (resolved-config :show-forms)
    (output/enable-failing-forms))
  (when (resolved-config :memory)
    (output/enable-memory-tracking))

  # Parse filter from env/symlink if not already parsed from CLI
  # Do this BEFORE print-config so parsed filters show correctly
  (def filters
    (cond
      (resolved-config :filters) (resolved-config :filters)
      (resolved-config :filter) (config/parse-unified-filter (resolved-config :filter))
      @[]))
  (put resolved-config :filters filters)

  # Print configuration at startup
  (output/print-config resolved-config defaults)

  # Determine base directory from script location
  (def base-dir
    (if (= script-path "")
      "./"
      (let [dir-part (path/dirname script-path)]
        (if (or (nil? dir-part) (= dir-part "")) "./" (string dir-part "/")))))

  (def full-suites-dir (path/join base-dir suites-dir))

  # Normalize categories
  (def all-categories (normalize-categories categories full-suites-dir base-dir))

  # Handle --list
  (when (parsed "list")
    (def list-mode (if (= (parsed "list") true) "suites" (parsed "list")))
    (list-enhanced-normalized all-categories resolved-config list-mode run-suite-subprocess)
    (os/exit 0))

  # Filter categories (filters already parsed above)
  (def filters (resolved-config :filters))
  (def categories-to-run
    (filter |(category-matches-filters ($ :name) filters) all-categories))

  # Setup output directory
  (def out-dir (or (resolved-config :output-dir) "."))
  (when (and (resolved-config :output-dir) (not (os/stat (resolved-config :output-dir))))
    (os/mkdir (resolved-config :output-dir)))

  # Initialize scratch directory
  (def scratch-base (or (resolved-config :scratch-dir) base-dir))
  (def scratch-state (scratch/init scratch-base))
  (put resolved-config :scratch-root (scratch/root scratch-state))

  # Collect suite jobs and track filtered suites/tests
  (def suite-jobs @[])
  (var filtered-suite-count 0)
  (var filtered-test-count 0)
  (each cat-info categories-to-run
    (def cat-name (cat-info :name))
    (def suites (discover-suites-with-pattern (cat-info :pattern)))
    (each suite-file suites
      (def suite-name (get-suite-name suite-file))
      (if (suite-matches-filters cat-name suite-name filters)
        (array/push suite-jobs [suite-file resolved-config cat-name])
        # Suite filtered - count its tests/combos
        (do
          (++ filtered-suite-count)
          # Query suite for test count to get accurate filtered count
          (try
            (do
              (def info (run-suite-subprocess suite-file :list resolved-config))
              (when (info :tests)
                (each t (info :tests)
                  # Add combo count if matrix, else 1
                  (+= filtered-test-count (or (t :combo-count) 1)))))
            ([_]
              # If we can't query, count as 1 test
              (++ filtered-test-count)))))))

  # Handle --dry-run
  (when (resolved-config :dry-run)
    (print "DRY RUN - Would execute:")
    (var total 0)
    (each [sf _ cat] suite-jobs
      (++ total)
      (printf "  [%s] %s" cat (get-suite-name sf)))
    (printf "\nTotal: %d suites would run" total)
    (os/exit 0))

  # Track wall-clock start time
  (def run-start-time (os/clock :monotonic))

  # Run suites and collect results
  (def all-results (run-suite-jobs suite-jobs run-suite-subprocess get-suite-name))

  # Calculate wall-clock duration
  (def wall-clock-duration (- (os/clock :monotonic) run-start-time))

  # Print final summary - pass filtered test count (not suite count)
  (def success
    (print-final-summary all-results (length categories-to-run)
                         wall-clock-duration filtered-test-count))

  # Write JSON output if requested
  (when (resolved-config :json-output)
    (def json-path
      (if (path/abspath? (resolved-config :json-output))
        (resolved-config :json-output)
        (path/join out-dir (resolved-config :json-output))))
    (spit json-path (json/encode-pretty all-results)))

  # Cleanup scratch
  (scratch/cleanup scratch-state)

  (os/exit (if success 0 1)))

(defn build-runner-main
  "Build the main function for a runner.
   Returns quoted code for the main function."
  [name suites-dir categories env-prefix]
  ~(defn main [& argv]
     (,run-test-runner
       {:name ,name
        :suites-dir ,suites-dir
        :categories ',categories
        :env-prefix ,env-prefix
        :script-path (or (dyn :current-file) "")}
       argv)))

#
# Public Macro
#

(defmacro def-runner
  ``Define a test runner.
   
   Usage:
     (def-runner
       :name "My Test Runner"
       :suites-dir "suites"
       :categories ["unit" "integration"]
       :env-prefix "MYTEST")
   
   Categories can be specified as:
   - Array of names: ["unit" "integration"] (auto-discovers in suites-dir/name)
   - Table with explicit paths: {:unit "suites/unit" :integration "suites/integration"}
   - Table with glob patterns: {:unit "suites/unit/*.janet"}
   
   Discovery does NOT recurse into subdirectories.
   Dotfiles (files starting with '.') are excluded.``
  [& args]

  # Parse arguments
  (var name "Test Runner")
  (var suites-dir "suites")
  (var categories nil)
  (var env-prefix "ASSAY")

  (var i 0)
  (while (< i (length args))
    (def arg (args i))
    (case arg
      :name (do (set name (args (+ i 1))) (++ i))
      :suites-dir (do (set suites-dir (args (+ i 1))) (++ i))
      :categories (do (set categories (args (+ i 1))) (++ i))
      :env-prefix (do (set env-prefix (args (+ i 1))) (++ i)))
    (++ i))

  (build-runner-main name suites-dir categories env-prefix))

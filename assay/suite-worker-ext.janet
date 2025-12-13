# Suite Worker Extension
#
# This extension adds suite-specific commands to a base worker.
# Commands added:
# - :load-suite - Load a suite file and cache its state
# - :run - Run all tests in suite
# - :list - List tests in suite
# - :get-name - Get suite name
#
# Note: :run-combo is handled by combo-worker-ext which supports all worker types.
# Suite workers that need :run-combo should also load combo-worker-ext.

(import ./worker)
(import ./worker-ipc :as ipc)

#
# Result helpers
#

(defn- make-error
  "Create an error message."
  [error-msg & kvs]
  (merge @{:type :error :error error-msg} (table ;kvs)))

#
# Command handlers
#

(defn- handle-load-suite
  "Handle :load-suite command - load suite file and store state."
  [state ipc cmd]
  (def suite-file (cmd :file))
  (try
    (do
      # Resolve suite file path - try as-is first, then with .janet extension
      (var resolved-path nil)
      (cond
        (os/stat suite-file)
        (set resolved-path suite-file)

        (os/stat (string suite-file ".janet"))
        (set resolved-path (string suite-file ".janet"))

        # Try relative to cwd
        (let [cwd-path (string (os/cwd) "/" suite-file)]
          (when (os/stat cwd-path)
            (set resolved-path cwd-path)))

        (let [cwd-path (string (os/cwd) "/" suite-file ".janet")]
          (when (os/stat cwd-path)
            (set resolved-path cwd-path))))

      (unless resolved-path
        (worker/send-to-parent state (make-error (string "Suite file not found: " suite-file)))
        (break))

      # Load the suite using dofile
      (def suite-env (dofile resolved-path))

      # Look for suite-state
      (var suite-state nil)
      (when-let [ss (get suite-env 'suite-state)]
        (set suite-state (ss :value)))

      (if suite-state
        (do
          (put state :suite-state suite-state)
          (put state :suite-file resolved-path)
          # Also store in loaded-suites for combo-worker-ext compatibility
          (unless (state :loaded-suites)
            (put state :loaded-suites @{}))
          (put (state :loaded-suites) resolved-path suite-state)
          (worker/send-to-parent state
                                 (ipc/make-result :ok :suite-file resolved-path
                                                  :name (suite-state :name))))
        (worker/send-to-parent state (make-error "Suite has no suite-state"))))
    ([err]
      (worker/send-to-parent state
                             (make-error (string "Failed to load suite: " err))))))

(defn- handle-get-name
  "Handle :get-name command."
  [state ipc cmd]
  (def suite-state (state :suite-state))
  (if suite-state
    (worker/send-to-parent state @{:name (suite-state :name)})
    (worker/send-to-parent state (make-error "No suite loaded"))))

(defn- handle-list
  "Handle :list command - return test listing."
  [state ipc cmd]
  (def suite-state (state :suite-state))
  (unless suite-state
    (worker/send-to-parent state (make-error "No suite loaded"))
    (break))

  # Build test info list
  (def tests-info @[])
  (each t (suite-state :tests)
    (def info @{:name (t :name)
                :type (or (t :type) :simple)})
    # Calculate combo count for matrix tests
    (when (t :matrix)
      # Generate combinations to count
      (defn generate-combinations [matrix]
        (var combos @[@{}])
        (eachp [key values] matrix
          (def new-combos @[])
          (each combo combos
            (each val values
              (def new-combo (table/clone combo))
              (put new-combo key val)
              (array/push new-combos new-combo)))
          (set combos new-combos))
        combos)
      (def combos (generate-combinations (t :matrix)))
      (put info :combo-count (length combos)))
    (array/push tests-info info))

  (worker/send-to-parent state @{:name (suite-state :name)
                                 :tests tests-info}))

(defn- handle-run
  "Handle :run command - run all tests (delegates to execute-tests)."
  [state ipc cmd]
  (def suite-state (state :suite-state))
  (unless suite-state
    (worker/send-to-parent state (make-error "No suite loaded"))
    (break))

  (def config (or (cmd :config) @{}))

  # Initialize graceful stop flag
  (put state :graceful-stop false)

  # Import core module's execute-tests
  (try
    (do
      (def core (require "./core"))
      (def execute-tests ((get core 'execute-tests) :value))
      # Pass state so execute-tests can check :graceful-stop
      (def results (execute-tests suite-state config state))
      (worker/send-to-parent state results))
    ([err]
      (worker/send-to-parent state (make-error (string "Failed to execute tests: " err))))))

(defn- handle-graceful-stop
  "Handle :graceful-stop command - signal suite to wind down."
  [state ipc cmd]
  # Set the graceful-stop flag - execute-tests should check this
  (put state :graceful-stop true))
# No response - this is a signal, not a request/reply

#
# Registration
#

(defn register
  "Register suite commands with worker."
  [state]
  (worker/register-handler state :load-suite handle-load-suite)
  (worker/register-handler state :get-name handle-get-name)
  (worker/register-handler state :list handle-list)
  (worker/register-handler state :run handle-run)
  (worker/register-handler state :graceful-stop handle-graceful-stop))

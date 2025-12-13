# Worker Pool Module (Unified)
#
# Manages persistent worker pools for parallel test execution.
# Uses the unified worker module for ALL worker types (fiber/thread/subprocess).
#
# Key design:
# - Workers are per-suite (destroyed when suite ends)
# - All workers use worker/spawn regardless of type
# - Subprocess workers load suite-worker-ext for :run-combo
# - Fiber/thread workers load combo-worker-ext for :run-combo
# - Results collected via standard worker IPC

(import ./worker)

#
# Constants
#

(def- default-batch-size 10)
(def- liveliness-timeout 5)

#
# Pool Worker Wrapper
#
# Wraps a unified worker handle with pool-specific state
#

(defn- make-pool-worker
  "Create a pool worker wrapper around a unified worker handle."
  [worker-handle pool-type worker-id]
  @{:worker worker-handle
    :id worker-id
    :type pool-type
    :status :idle
    :current-batch nil
    :last-ping (os/clock :monotonic)})

#
# Worker Spawning (All use worker/spawn)
#

(defn- spawn-pool-worker
  "Spawn a pool worker using unified worker abstraction.
   
   ALL worker types (subprocess/thread/fiber) use combo-worker-ext.
   Subprocess workers will receive suite-file + test-name in run-combo commands."
  [pool-type worker-id suite-file]

  (def handle
    (try
      (worker/spawn pool-type
                    :id (string "pool-" worker-id)
                    :extensions ["assay/combo-worker-ext"])
      ([err]
        (eprintf "Failed to spawn %s worker %d: %s" pool-type worker-id err)
        nil)))

  (unless handle
    (break nil))

  (make-pool-worker handle pool-type worker-id))

#
# Worker Communication
#

(defn- worker-send
  "Send message to pool worker."
  [pw msg]
  (:send (pw :worker) msg))

(defn- worker-recv
  "Receive message from pool worker."
  [pw &opt timeout]
  (try
    (if timeout
      (ev/with-deadline timeout
        (:recv (pw :worker)))
      (:recv (pw :worker)))
    ([err]
      (put pw :status :dead)
      nil)))

(defn- worker-ping
  "Check if worker is alive."
  [pw]
  (try
    (:ping (pw :worker) liveliness-timeout)
    ([_]
      (put pw :status :dead)
      false)))

(defn- worker-shutdown
  "Shutdown worker."
  [pw]
  (try
    (:shutdown (pw :worker))
    ([_] nil))
  (put pw :status :dead))

#
# Batch Execution
#

(defn- build-combo-cmd
  "Build a :run-combo command from spec. Unified for all worker types.
   
   The spec contains all necessary info:
   - For subprocess: :suite-file and :test-name (combo-worker-ext loads the test)
   - For fiber/thread: :run-fn, :harness, :test-body (passed directly)"
  [spec config global-timeout track-memory worker-id spawn-type suite-file]
  # Use per-test timeout if present, otherwise fall back to global
  (def effective-timeout (or (spec :timeout) global-timeout))
  (def cmd @{:cmd :run-combo
             :test-name (spec :test-name)
             :combo (or (spec :combo) @{})
             :config config
             :timeout effective-timeout
             :graceful-timeout (spec :graceful-timeout)
             :track-memory track-memory
             :expected-fail (spec :expected-fail)
             :fail-cases (or (spec :fail-cases) @[])
             :worker-id worker-id})

  # Add type-specific fields
  (case spawn-type
    :subprocess
    (put cmd :suite-file suite-file)

    # Fiber/thread get direct function refs
    (do
      (when (spec :run-fn) (put cmd :run-fn (spec :run-fn)))
      (when (spec :harness) (put cmd :harness (spec :harness)))
      (when (spec :test-body) (put cmd :test-body (spec :test-body)))))

  cmd)

(defn- make-error-result
  "Create error result for failed communication."
  [spec worker-id spawn-type error-msg]
  @{:status :fail
    :name (spec :test-name)
    :combo (or (spec :combo) @{})
    :error error-msg
    :worker-id worker-id
    :spawn-type spawn-type})

(defn- run-batch
  "Run batch on pool worker. Unified for all worker types.
   
   The only difference between spawn types is which fields are in the command,
   which is handled by build-combo-cmd."
  [pw batch config timeout track-memory suite-file]
  (put pw :status :working)
  (def results @[])
  (def spawn-type (pw :type))
  (def worker-id (pw :id))
  (def effective-timeout (when timeout (* timeout 1.5))) # Buffer for comm overhead

  (each spec batch
    (def cmd (build-combo-cmd spec config timeout track-memory worker-id spawn-type suite-file))
    (worker-send pw cmd)

    (def result
      (try
        (if effective-timeout
          (ev/with-deadline effective-timeout (worker-recv pw))
          (worker-recv pw))
        ([err]
          (make-error-result spec worker-id spawn-type
                             (string "Worker communication error: " err)))))

    (array/push results (or result
                            (make-error-result spec worker-id spawn-type
                                               "No response from worker"))))

  (put pw :status :idle)
  results)

#
# Pool Management
#

(defn create-pool
  "Create a worker pool of the specified type and size.
   
   Parameters:
   - pool-type: :subprocess, :thread, or :fiber
   - size: number of workers
   - suite-file: path to suite file (required for subprocess)"
  [pool-type size &opt suite-file]
  (def pool @{:type pool-type
              :size size
              :workers @[]
              :available @[]
              :suite-file suite-file})

  # Spawn workers
  (for i 0 size
    (def pw (spawn-pool-worker pool-type (+ i 1) suite-file))
    (when pw
      (array/push (pool :workers) pw)
      (array/push (pool :available) pw)))

  pool)

(defn destroy-pool
  "Destroy all workers in pool."
  [pool]
  (each pw (pool :workers)
    (worker-shutdown pw))

  (array/clear (pool :workers))
  (array/clear (pool :available)))

(defn- get-available-worker
  "Get an available worker from pool."
  [pool]
  (when (> (length (pool :available)) 0)
    (array/pop (pool :available))))

(defn- return-worker
  "Return worker to available pool."
  [pool pw]
  (when (= (pw :status) :idle)
    (array/push (pool :available) pw)))

(defn- replace-dead-worker
  "Replace a dead worker."
  [pool pw]
  (def idx (find-index |(= $ pw) (pool :workers)))
  (when idx
    (array/remove (pool :workers) idx))

  (def new-pw (spawn-pool-worker (pool :type) (pw :id) (pool :suite-file)))

  (when new-pw
    (array/push (pool :workers) new-pw)
    (array/push (pool :available) new-pw))
  new-pw)

(defn- check-liveliness
  "Check liveliness of workers."
  [pool]
  (each pw (pool :workers)
    (when (= (pw :status) :idle)
      (unless (worker-ping pw)
        (replace-dead-worker pool pw)))))

#
# Batch Processing
#

(defn run-specs
  "Run test specs on pool.
   
   specs: Array of spec tables, each containing:
   - :test-name - test name
   - :combo - combo values
   - :run-fn - test function (for fiber/thread)
   - :harness - optional harness
   - :expected-fail - optional
   - :fail-cases - optional
   
   Returns array of results."
  [pool specs config &opt timeout track-memory batch-size]
  (default batch-size default-batch-size)

  (when (empty? specs)
    (break @[]))

  (def all-results @[])
  (def pending-specs (array/slice specs)) # Copy for mutation
  (def results-chan (ev/chan (length specs)))
  (def suite-file (pool :suite-file)) # Get suite-file from pool for subprocess
  (var active-workers 0)

  # Dispatch function
  (defn dispatch-batch [pw]
    (when (and (> (length pending-specs) 0) (= (pw :status) :idle))
      (def batch @[])
      (for _ 0 batch-size
        (when (> (length pending-specs) 0)
          (array/push batch (array/pop pending-specs))))

      (when (> (length batch) 0)
        (++ active-workers)
        (ev/spawn
          (def results (run-batch pw batch config timeout track-memory suite-file))
          (ev/give results-chan @{:worker pw :results results})))))

  # Initial dispatch
  (each pw (pool :available)
    (dispatch-batch pw))
  (array/clear (pool :available))

  # Process results
  (while (> active-workers 0)
    (def msg (ev/take results-chan))
    (-- active-workers)

    (def pw (msg :worker))
    (def results (msg :results))

    (array/concat all-results results)

    (if (= (pw :status) :dead)
      (replace-dead-worker pool pw)
      (do
        (return-worker pool pw)
        (when (> (length pending-specs) 0)
          (dispatch-batch pw)))))

  (ev/chan-close results-chan)
  all-results)

#
# Liveliness Monitor
#

(defn start-liveliness-monitor
  "Start liveliness monitoring fiber."
  [pool]
  (ev/spawn
    (while (> (length (pool :workers)) 0)
      (ev/sleep 2)
      (check-liveliness pool))))

#
# Compatibility wrapper
#

(defn run-parallel
  "Run test specs in parallel using worker pool.
   Compatibility wrapper for run-specs.
   
   Parameters:
   - pool: worker pool
   - specs: array of test specs (must include :run-fn for fiber/thread)
   - config: test config
   - timeout: timeout in seconds
   - track-memory: whether to track memory
   - run-fn: (ignored, specs must include :run-fn)"
  [pool specs config timeout track-memory &opt run-fn]
  (run-specs pool specs config timeout track-memory))

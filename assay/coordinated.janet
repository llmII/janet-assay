# Coordinated module - Coordinated test execution
#
# Coordinated tests allow multiple def-test bodies to run simultaneously
# and coordinate via emit/await signaling.
#
# DESIGN: NO GLOBAL VARS
# The coordinator and participant-name are passed explicitly to run-fns.
# The macro (core.janet) generates local `emit`, `await`, and `report-data`
# functions that close over these values. This ensures:
# 1. Subprocess safety - each process has its own locals
# 2. Thread safety - no shared mutable globals
# 3. Clean code - explicit data flow, no magic state
#
# SPAWN TYPES:
# - :fiber - All participants run as fibers in same process (default)
# - :thread - Participants run in separate threads via unified worker
# - :subprocess - Participants run in separate processes via unified worker
#
# All worker types use the unified worker abstraction from worker.janet.
# Coordination (emit/await) is handled by extensions.

(import ./worker)
(import ./worker-ipc :as ipc)
(import ./test-exec)

#
# Coordinator - manages emit/await between coordinated participants
#
# The coordinator runs in the parent and routes events between workers.
# For fiber mode: direct table access (same process)
# For thread/subprocess: receives events via worker IPC, routes to waiters
#

(defn make-coordinator
  "Create a coordinator for coordinated test participants.
   Returns a coordinator table with methods for emit/await.
   
   All modes use the same interface - the difference is how workers are spawned."
  [&opt mode]
  (default mode :fiber)

  # Events keyed by participant-name/event-name
  (def events @{})
  # Pending await requests: event-key -> [{:worker-id id :timestamp t} ...]
  (def pending-awaits @{})
  # Worker handles for sending responses
  (def workers @{})
  # Data reported by participants
  (def reported-data @[])
  # Log messages from participants
  (def log-messages @[])

  @{:events events
    :pending-awaits pending-awaits
    :workers workers
    :reported-data reported-data
    :log-messages log-messages
    :mode mode

    :register-worker (fn [self worker-id worker-handle]
                       "Register a worker for message routing."
                       (put (self :workers) worker-id worker-handle))

    :unregister-worker (fn [self worker-id]
                         "Unregister a worker."
                         (put (self :workers) worker-id nil))

    :emit (fn [self from-name event-name &opt value]
            "Emit an event from a participant."
            # Normalize names - strip leading colon from keywords
            (def from-str (let [s (string from-name)]
                            (if (string/has-prefix? ":" s) (string/slice s 1) s)))
            (def event-str (let [s (string event-name)]
                             (if (string/has-prefix? ":" s) (string/slice s 1) s)))
            (def key (string from-str "/" event-str))
            (def event-data @{:value value :time (os/clock :monotonic) :from from-str})
            (put (self :events) key event-data)

            # Check for pending awaits
            (def pending (get (self :pending-awaits) key))
            (when pending
              (each p pending
                (def worker-id (p :worker-id))
                (when-let [w (get (self :workers) worker-id)]
                  (:send w (ipc/make-await-response value true))))
              (put (self :pending-awaits) key nil)))

    :await (fn [self for-name event-name &opt timeout]
             "Wait for an event from another participant.
              For fiber mode: returns value directly.
              For worker modes: caller must handle async."
             # Normalize names - strip leading colon from keywords
             (def for-str (let [s (string for-name)]
                            (if (string/has-prefix? ":" s) (string/slice s 1) s)))
             (def event-str (let [s (string event-name)]
                              (if (string/has-prefix? ":" s) (string/slice s 1) s)))
             (def key (string for-str "/" event-str))

             # Check if event already exists
             (def event (get (self :events) key))
             (if event
               (event :value)
               (do
                 # For fiber mode, poll with ev/sleep
                 (when (= (self :mode) :fiber)
                   (def deadline (when timeout (+ (os/clock :monotonic) timeout)))
                   (while true
                     (def e (get (self :events) key))
                     (when e (break (e :value)))
                     (when (and deadline (> (os/clock :monotonic) deadline))
                       (break nil))
                     (ev/sleep 0.001)))
                 # For other modes, return nil - worker handles async
                 nil)))

    :await-async (fn [self for-name event-name worker-id &opt timeout]
                   "Register an async await request from a worker."
                   # Normalize names - strip leading colon from keywords
                   (def for-str (let [s (string for-name)]
                                  (if (string/has-prefix? ":" s) (string/slice s 1) s)))
                   (def event-str (let [s (string event-name)]
                                    (if (string/has-prefix? ":" s) (string/slice s 1) s)))
                   (def key (string for-str "/" event-str))

                   # Check if event already exists
                   (def event (get (self :events) key))
                   (if event
                     (do
                       # Event exists - send response immediately
                       (when-let [w (get (self :workers) worker-id)]
                         (:send w (ipc/make-await-response (event :value) true)))
                       (event :value))
                     (do
                       # Queue the await
                       (def pending (or (get (self :pending-awaits) key) @[]))
                       (array/push pending @{:worker-id worker-id
                                             :timestamp (os/clock :monotonic)
                                             :timeout timeout})
                       (put (self :pending-awaits) key pending)
                       nil)))

    :report (fn [self from-name data]
              "Store reported data from a participant."
              (array/push (self :reported-data)
                          @{:from from-name :data data :time (os/clock :monotonic)}))

    :log (fn [self from-name level message]
           "Store log message from a participant."
           (array/push
             (self :log-messages)
             @{:from from-name :level level :message message
               :time (os/clock :monotonic)}))

    :get-reported-data (fn [self] (self :reported-data))
    :get-log-messages (fn [self] (self :log-messages))})

#
# Emit/Await function factories for fiber mode
#

(defn make-emit-fn
  "Create an emit function bound to a coordinator and participant."
  [coordinator p-name]
  (fn [event-name &opt value]
    (:emit coordinator p-name event-name value)))

(defn make-await-fn
  "Create an await function bound to a coordinator."
  [coordinator]
  (fn [for-participant event-name &opt timeout]
    (:await coordinator for-participant event-name timeout)))

(defn make-report-fn
  "Create a report-data function bound to a coordinator and participant."
  [coordinator p-name]
  (fn [data]
    (:report coordinator p-name data)))

(defn make-log-fn
  "Create a log-message function bound to a coordinator and participant."
  [coordinator p-name]
  (fn [level message]
    (:log coordinator p-name level message)))

#
# Message routing for coordinated participants
#
# All spawn types use the same message routing logic - extracted to avoid duplication.
#

(defn- start-message-router
  "Start a fiber to route messages between a worker and the coordinator.
   
   This is used by all spawn types (fiber/thread/subprocess).
   The router handles:
   - :emit - Forward to coordinator
   - :await - Handle await request (sync or async based on mode)
   - :report - Forward to coordinator
   - :log - Forward to coordinator
   - :result - Send to results channel and mark done
   - :error - Convert to fail result and mark done
   
   Parameters:
   - w: worker handle
   - p-name: participant name
   - coordinator: coordinator table
   - results-ch: channel to send final results
   - spawn-type: :fiber, :thread, or :subprocess (affects await handling)"
  [w p-name coordinator results-ch spawn-type]
  (ev/spawn
    (var done false)
    (while (not done)
      (def msg (try (:recv w) ([_] nil)))
      (unless msg
        (set done true)
        (break))

      (case (msg :type)
        :emit
        # Use base-name for emit event routing (strip instance suffix)
        # This allows multi-instance participants to emit to the same event key
        (let [from-name (msg :from)
              base-from (if-let [idx (string/find "#" from-name)]
                          (string/slice from-name 0 idx)
                          from-name)]
          (:emit coordinator base-from (msg :event) (msg :value)))

        :await
        (if (= spawn-type :subprocess)
          # Subprocess: use async await (coordinator will send response later)
          (:await-async coordinator (msg :for) (msg :event) p-name (msg :timeout))
          # Fiber/thread: sync await and send response immediately
          (do
            (def result (:await coordinator (msg :for) (msg :event) (msg :timeout)))
            (:send w @{:cmd :await-response :value result})))

        :report
        (:report coordinator (or (msg :source) (msg :from)) (msg :data))

        :log
        (:log coordinator (or (msg :source) (msg :from)) (msg :level) (msg :message))

        :result
        (do
          (ev/give results-ch msg)
          (set done true))

        :error
        (do
          (ev/give results-ch
                   @{:name p-name :status :fail :error (msg :error)
                     :spawn-type spawn-type})
          (set done true))))

    # Cleanup
    (try (:shutdown w) ([_] nil))
    (:unregister-worker coordinator p-name)))

#
# Participant spawning - unified using worker abstraction
#

(defn- spawn-participant
  "Spawn a participant using the unified worker abstraction.
   
   All spawn types (fiber/thread/subprocess) use this single function.
   
   Parameters:
   - spawn-type: :fiber, :thread, or :subprocess
   - participant: participant spec table with :run-fn, :suite-file, :test-name
   - p-name: participant name (may include instance suffix like 'client#2')
   - config: test configuration
   - coordinator: coordinator table
   - results-ch: channel for results"
  [spawn-type participant p-name config coordinator results-ch]
  (def p-run (participant :run-fn))
  (def suite-file (participant :suite-file))
  (def test-name (participant :test-name))

  # For subprocess, extract instance info from p-name
  (def instance
    (if-let [idx (string/find "#" p-name)]
      (scan-number (string/slice p-name (+ idx 1)))
      0))
  (def base-name
    (if-let [idx (string/find "#" p-name)]
      (string/slice p-name 0 idx)
      p-name))

  # Spawn worker based on type
  (def w
    (case spawn-type
      :subprocess
      (do
        (unless suite-file
          (error "Subprocess spawn requires :suite-file in participant spec"))
        # Spawn generic worker with suite and participant extensions
        # Then load the suite module
        (def worker (worker/spawn :subprocess
                                  :id p-name
                                  :extensions ["assay/suite-worker-ext"
                                               "assay/participant-ext"]))
        # Load the suite first
        (def load-result (:call worker :load-suite 30 :file suite-file))
        (unless (and load-result (= (load-result :status) :ok))
          (:shutdown worker)
          (error (string "Failed to load suite for participant: "
                         (or (and load-result (load-result :error)) "unknown error"))))
        worker)

      # Fiber and thread use participant-ext
      (worker/spawn spawn-type
                    :id p-name
                    :extensions ["assay/participant-ext"])))

  (:register-worker coordinator p-name w)

  # Start message router (same for all types)
  (start-message-router w p-name coordinator results-ch spawn-type)

  # Send run command (different format for subprocess vs fiber/thread)
  (if (= spawn-type :subprocess)
    (:send w (ipc/make-cmd :run-participant
                           :participant base-name
                           :test-name test-name
                           :instance instance
                           :config config))
    (:send w @{:cmd :run-participant
               :run-fn p-run
               :participant p-name
               :config config}))

  w)

(defn run-coordinated-test
  "Run a coordinated test with coordinated participants.
   
   participants: array of participant specs with keys:
     :name - string identifier
     :run-fn - function to execute
     :count - int (optional) number of instances
     :suite-file - string path (for subprocess)
   config: test configuration
   spawn-type: :fiber (default), :thread, or :subprocess
   parallel-limits: optional table {:fiber N :thread M :subprocess K}
   
   The run-fn signature for fiber/thread:
     (fn [config coordinator participant-name emit await report-data] ...)
   For subprocess mode, the subprocess loads the suite and calls run-participant.
   
   If participant has :count, spawns that many instances of the participant.
   If participant has :suite-file, it's used for subprocess mode to load the suite.
   
   Returns results table."
  [participants config &opt spawn-type parallel-limits]
  (default spawn-type :fiber)
  (def coordinator (make-coordinator spawn-type))
  (def results @{:status :pass
                 :participants @[]
                 :reported-data @[]
                 :duration 0
                 :spawn-type spawn-type})
  (def start-time (os/clock :monotonic))

  # Expand participants with :count
  (def expanded-participants @[])
  (each p participants
    (def p-count (or (p :count) 1))
    (for i 0 p-count
      (def instance-name (if (= p-count 1)
                           (p :name)
                           (string (p :name) "#" i)))
      (array/push expanded-participants
                  @{:name instance-name
                    :base-name (p :name)
                    :run-fn (p :run-fn)
                    :suite-file (p :suite-file)
                    :test-name (p :test-name)
                    :index i})))

  # Get parallel limit for this spawn type (default: unlimited)
  (def limit (when parallel-limits
               (or (parallel-limits spawn-type) math/inf)))

  # Create results channel
  (def results-ch (ev/chan (length expanded-participants)))

  # Spawn participants in batches if limit is set
  (if (and limit (< limit (length expanded-participants)))
    (do
      # Batched spawning - spawn up to limit, wait for completions, spawn more
      (var pending 0)
      (var spawned 0)
      (var collected 0)
      (def total (length expanded-participants))

      (while (< collected total)
        # Spawn more if under limit and more to spawn
        (while (and (< pending limit) (< spawned total))
          (def p (expanded-participants spawned))
          (spawn-participant spawn-type p (p :name) config coordinator results-ch)
          (++ spawned)
          (++ pending))

        # Wait for at least one result
        (def r (ev/take results-ch))
        (when r
          (array/push (results :participants) r))
        (++ collected)
        (-- pending)))
    (do
      # No limit - spawn all at once
      (each p expanded-participants
        (def p-name (p :name))
        (spawn-participant spawn-type p p-name config coordinator results-ch))

      # Collect all results
      (for _ 0 (length expanded-participants)
        (def r (ev/take results-ch))
        (when r
          (array/push (results :participants) r)))))

  (ev/chan-close results-ch)

  # Calculate total duration and status
  (put results :duration (- (os/clock :monotonic) start-time))
  (each p (results :participants)
    (when (= (p :status) :fail)
      (put results :status :fail)))

  # Collect reported data and log messages
  (put results :reported-data (:get-reported-data coordinator))
  (put results :log-messages (:get-log-messages coordinator))

  results)

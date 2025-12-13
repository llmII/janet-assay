# Participant Extension
#
# Extension for workers running as coordinated test participants.
# Provides emit/await functionality that communicates with parent coordinator.
#
# Commands added:
# - :run-participant - Run a participant's test function
#
# The emit/await functions are injected into the test context and
# communicate with the coordinator via standard worker IPC.

(import ./worker)
(import ./worker-ipc :as ipc)
(import ./test-exec)

#
# Emit/Await functions for participant use
#

(defn- make-emit-fn
  "Create an emit function bound to this participant."
  [state participant-name]
  (fn [event-name &opt value]
    (worker/send-to-parent state
                           (ipc/make-emit participant-name event-name value))))

(defn- make-await-fn
  "Create an await function that requests from coordinator."
  [state spawn-type]
  (fn [for-participant event-name &opt timeout]
    # Send await request to parent
    (worker/send-to-parent state
                           (ipc/make-await for-participant event-name timeout))

    # Wait for response via channel
    # All spawn types use channel now - worker loop fills it when it gets
    # the :await-response message
    (def resp-chan (get state :await-response-chan))
    (if resp-chan
      (ev/take resp-chan)
      nil)))

(defn- make-report-fn
  "Create a report-data function bound to this participant."
  [state participant-name]
  (fn [data]
    (worker/send-to-parent state
                           (ipc/make-report data participant-name))))

(defn- make-log-fn
  "Create a log function bound to this participant."
  [state participant-name]
  (fn [level message]
    (worker/send-to-parent state
                           (ipc/make-log level message participant-name))))

#
# Result helpers
#

(defn- make-error
  [error-msg & kvs]
  (merge @{:type :error :error error-msg} (table ;kvs)))

#
# Command handlers
#

(defn- handle-await-response
  "Handle :await-response from coordinator - unblock waiting await call."
  [state _ cmd]
  (when-let [ch (state :await-response-chan)]
    (ev/give ch (cmd :value))))

(defn- handle-run-participant
  "Handle :run-participant - execute a participant's test function.
   
   For subprocess workers: uses already-loaded suite-state from suite-worker-ext
   For fiber/thread workers: receives p-run function directly in command
   
   For subprocess mode, we run synchronously because file I/O is blocking
   and doesn't yield to ev fibers. For fiber/thread mode, we use ev/spawn
   so the worker loop can process await-response messages."
  [state ipc cmd]
  (def p-run (cmd :run-fn)) # Direct function for fiber/thread
  (def participant-name (cmd :participant))
  (def test-name (cmd :test-name))
  (def instance (or (cmd :instance) 0))
  (def config (or (cmd :config) @{}))
  (def spawn-type (or (state :type) :fiber))

  # Build instance-qualified name
  (def instance-name (if (> instance 0)
                       (string participant-name "#" instance)
                       participant-name))

  # Build full participant key
  (def participant-key (if test-name
                         (string test-name "/" participant-name)
                         participant-name))

  # Create channel for await responses (needed for all spawn types)
  (put state :await-response-chan (ev/chan 1))

  # Create participant functions
  (def emit (make-emit-fn state instance-name))
  (def await (make-await-fn state spawn-type))
  (def report-data (make-report-fn state instance-name))
  (def log-message (make-log-fn state instance-name))

  # Helper to run the participant body
  (defn run-body []
    (def start-time (os/clock :monotonic))

    (def result
      (try
        (do
          # Get the run function
          # Priority: direct p-run > suite-state participants
          (var run-fn nil)

          (cond
            # Fiber/thread: function passed directly
            p-run
            (set run-fn p-run)

            # Subprocess: use already-loaded suite-state (from suite-worker-ext)
            (state :suite-state)
            (let [ss (state :suite-state)]
              # Try to find participant in suite's participants table
              # Exact match first (full key or participant name)
              (var found nil)
              (set found (get (or (ss :participants) @{}) participant-key))
              (unless found
                (set found (get (or (ss :participants) @{}) participant-name)))

              # Fall back to suffix match
              (unless found
                (each [key fn] (pairs (or (ss :participants) @{}))
                  (when (string/has-suffix? (string "/" participant-name) key)
                    (set found fn)
                    (break))))

              (unless found
                (def avail-keys
                  (string/join (keys (or (ss :participants) @{})) ", "))
                (error (string "Participant not found in suite: "
                               participant-key ". Available: " avail-keys)))

              (set run-fn found))

            # Fallback error
            (error "No run function provided and no suite loaded"))

          # Create coordinator proxy
          (def coordinator
            @{:emit (fn [_ from ev &opt val] (emit ev val))
              :await (fn [_ for-name ev &opt timeout] (await for-name ev timeout))
              :report (fn [_ from data] (report-data data))
              :log (fn [_ from level msg] (log-message level msg))})

          # Run the participant with IO blocked
          (with-dyns [:out test-exec/blocked-io :err test-exec/blocked-io :in test-exec/blocked-io]
            (run-fn config coordinator instance-name emit await report-data log-message))

          (def duration (- (os/clock :monotonic) start-time))
          @{:name instance-name
            :status :pass
            :duration duration
            :pid (os/getpid)
            :spawn-type spawn-type})
        ([err]
          (def duration (- (os/clock :monotonic) start-time))
          @{:name instance-name
            :status :fail
            :error (string err)
            :duration duration
            :pid (os/getpid)
            :spawn-type spawn-type})))

    # Clean up await channel
    (when-let [ch (state :await-response-chan)]
      (ev/chan-close ch))
    (put state :await-response-chan nil)

    # Send result back
    (worker/send-to-parent state (merge @{:type :result} result)))

  # All spawn types use ev/spawn so worker loop can handle await-response
  (ev/spawn (run-body)))

#
# Registration
#

(defn register
  "Register participant commands with worker."
  [state]
  (worker/register-handler state :run-participant handle-run-participant)
  (worker/register-handler state :await-response handle-await-response))

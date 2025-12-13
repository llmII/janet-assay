# Worker IPC Module
#
# Provides standardized message types and helpers for worker communication.
# Built on top of wire.janet - does NOT reimplement IPC.
#
# Message Types:
# - :cmd - Command from controller to worker
# - :result - Result from worker to controller
# - :log - Log message (relayed to runner immediately)
# - :report - Data/metrics (collected, sent after completion)
# - :emit - Coordinated event emission
# - :await - Coordinated event wait request
# - :await-response - Response to await
# - :graceful-stop - Signal to start winding down
#
# Standard Commands (base worker):
# - :ping - Liveliness check
# - :shutdown - Graceful shutdown
# - :load - Load a Janet file
# - :exec - Execute function from loaded file
# - :extend - Load worker extension

(import ./wire)

#
# Message Type Constants
#

(def msg-types
  "Valid message types for worker IPC."
  {:cmd "Command from controller to worker"
   :result "Result from worker to controller"
   :log "Log message (relay immediately to runner)"
   :report "Data/metrics (collect, send after completion)"
   :emit "Coordinated event emission"
   :await "Coordinated event wait request"
   :await-response "Response to await request"
   :graceful-stop "Signal graceful timeout period started"
   :error "Error response"
   :ack "Acknowledgment"})

(def cmd-types
  "Standard commands understood by base worker."
  {:ping "Liveliness check - expects :pong response"
   :shutdown "Graceful shutdown - worker should exit cleanly"
   :load "Load a Janet file into worker"
   :exec "Execute a function with arguments"
   :extend "Load a worker extension module"})

#
# Message Construction Helpers
#

(defn make-cmd
  "Create a command message.
   cmd-type: keyword from cmd-types or extension command
   Additional key-value pairs are merged into message."
  [cmd-type & kvs]
  (merge @{:type :cmd :cmd cmd-type} (table ;kvs)))

(defn make-result
  "Create a result message.
   status: :ok, :error, :pass, :fail, etc.
   Additional key-value pairs merged into message."
  [status & kvs]
  (merge @{:type :result :status status} (table ;kvs)))

(defn make-log
  "Create a log message.
   level: verbosity level (higher = more verbose)
   message: log text"
  [level message &opt source]
  @{:type :log
    :level level
    :message message
    :source source
    :timestamp (os/clock :monotonic)})

(defn make-report
  "Create a data report message.
   data: table of reported data/metrics"
  [data &opt source]
  @{:type :report
    :data data
    :source source
    :timestamp (os/clock :monotonic)})

(defn make-emit
  "Create a coordinated emit message.
   from: participant name emitting the event
   event: event name
   value: optional value to send with event"
  [from event &opt value]
  @{:type :emit
    :from from
    :event event
    :value value
    :timestamp (os/clock :monotonic)})

(defn make-await
  "Create a coordinated await message.
   for: participant name to wait for
   event: event name to wait for
   timeout: optional timeout in seconds"
  [for-name event &opt timeout]
  @{:type :await
    :for for-name
    :event event
    :timeout timeout
    :timestamp (os/clock :monotonic)})

(defn make-await-response
  "Create response to an await request.
   value: the event value (or nil if not found/timeout)"
  [value &opt found]
  @{:type :await-response
    :value value
    :found (if (nil? found) (not (nil? value)) found)
    :timestamp (os/clock :monotonic)})

(defn make-graceful-stop
  "Create graceful stop signal.
   time-remaining: seconds until hard kill"
  [time-remaining]
  @{:type :graceful-stop
    :time-remaining time-remaining
    :timestamp (os/clock :monotonic)})

(defn make-error
  "Create an error message."
  [error-msg &opt details]
  @{:type :error
    :error error-msg
    :details details
    :timestamp (os/clock :monotonic)})

(defn make-ack
  "Create an acknowledgment message."
  [&opt data]
  @{:type :ack
    :data data
    :timestamp (os/clock :monotonic)})

#
# Standard Command Constructors
#

(defn cmd-ping
  "Create ping command."
  []
  (make-cmd :ping))

(defn cmd-shutdown
  "Create shutdown command."
  []
  (make-cmd :shutdown))

(defn cmd-load
  "Create load file command.
   file: path to Janet file to load"
  [file]
  (make-cmd :load :file file))

(defn cmd-exec
  "Create execute function command.
   fn-name: symbol or string name of function
   args: array of arguments"
  [fn-name &opt args]
  (make-cmd :exec :fn fn-name :args (or args @[])))

(defn cmd-extend
  "Create extension load command.
   file: path to extension module"
  [file]
  (make-cmd :extend :file file))

#
# Worker IPC Handle
#
# Wraps a wire connection with typed message helpers.
#

(defn make-ipc
  "Create a worker IPC handle over a wire connection.
   
   The IPC handle provides:
   - :wire - The underlying wire connection
   - :send - Send any message
   - :recv - Receive any message
   - :send-cmd - Send a command
   - :send-result - Send a result
   - :send-log - Send a log message
   - :send-report - Send a data report
   - :send-emit - Send coordinated emit
   - :send-await - Send coordinated await
   - :close - Close the connection"
  [w]
  @{:wire w

    :send (fn [self msg]
            (:send (self :wire) msg))

    :recv (fn [self &opt timeout]
            (if timeout
              (ev/with-deadline timeout
                (:recv (self :wire)))
              (:recv (self :wire))))

    :send-cmd (fn [self cmd-type & kvs]
                (:send self (make-cmd cmd-type ;kvs)))

    :send-result (fn [self status & kvs]
                   (:send self (make-result status ;kvs)))

    :send-log (fn [self level message &opt source]
                (:send self (make-log level message source)))

    :send-report (fn [self data &opt source]
                   (:send self (make-report data source)))

    :send-emit (fn [self from event &opt value]
                 (:send self (make-emit from event value)))

    :send-await (fn [self for-name event &opt timeout]
                  (:send self (make-await for-name event timeout)))

    :send-error (fn [self error-msg &opt details]
                  (:send self (make-error error-msg details)))

    :send-ack (fn [self &opt data]
                (:send self (make-ack data)))

    :call (fn [self cmd-type timeout & kvs]
            "Send command and wait for response (RPC style)."
            (:send self (make-cmd cmd-type ;kvs))
            (:recv self timeout))

    :close (fn [self]
             (:close (self :wire)))})

(defn connect
  "Create worker IPC over a new wire connection.
   Passes all arguments to wire/connect."
  [wire-type & args]
  (make-ipc (wire/connect wire-type ;args)))

(defn wrap
  "Create worker IPC over an existing wire connection."
  [w]
  (make-ipc w))

#
# Message Type Predicates
#

(defn cmd? [msg] (= (msg :type) :cmd))
(defn result? [msg] (= (msg :type) :result))
(defn log? [msg] (= (msg :type) :log))
(defn report? [msg] (= (msg :type) :report))
(defn emit? [msg] (= (msg :type) :emit))
(defn await? [msg] (= (msg :type) :await))
(defn await-response? [msg] (= (msg :type) :await-response))
(defn graceful-stop? [msg] (= (msg :type) :graceful-stop))
(defn error? [msg] (= (msg :type) :error))
(defn ack? [msg] (= (msg :type) :ack))

#
# Command Type Predicates
#

(defn ping-cmd? [msg] (and (cmd? msg) (= (msg :cmd) :ping)))
(defn shutdown-cmd? [msg] (and (cmd? msg) (= (msg :cmd) :shutdown)))
(defn load-cmd? [msg] (and (cmd? msg) (= (msg :cmd) :load)))
(defn exec-cmd? [msg] (and (cmd? msg) (= (msg :cmd) :exec)))
(defn extend-cmd? [msg] (and (cmd? msg) (= (msg :cmd) :extend)))

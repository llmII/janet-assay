# Log Forward Extension
#
# Registers a :log handler that forwards log messages to the parent worker.
# Log messages are sent immediately (not batched) for real-time visibility.
#
# Usage: Load this extension in any worker that needs to relay logs to parent.

(import ./worker)
(import ./worker-ipc :as ipc)

(defn- handle-log [state _ cmd]
  "Forward log message to parent."
  (worker/send-to-parent state cmd))

(defn register
  "Register log forwarding with worker state."
  [state]
  (worker/register-handler state :log handle-log))

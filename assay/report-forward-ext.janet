# Report Forward Extension
#
# Registers a :report handler that forwards report-data messages to the parent.
# Unlike logs, reports may be batched or sent at completion depending on use case.
#
# Usage: Load this extension in any worker that needs to relay reports to parent.

(import ./worker)
(import ./worker-ipc :as ipc)

(defn- handle-report [state _ cmd]
  "Forward report message to parent."
  (worker/send-to-parent state cmd))

(defn register
  "Register report forwarding with worker state."
  [state]
  (worker/register-handler state :report handle-report))

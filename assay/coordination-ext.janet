# Coordination Extension
#
# Extension for workers that coordinate multiple participant workers.
# Handles emit/await routing between child workers.
#
# This extension:
# - Tracks child workers (participants)
# - Routes :emit messages between children
# - Handles :await requests by matching with stored events
# - Manages graceful timeout propagation
#
# The coordinator spawns participant workers using worker.janet and
# registers them with this extension.

(import ./worker)
(import ./worker-ipc :as ipc)

#
# Event storage
#
# Events are stored by "{from}/{event}" key for lookup.
#

(defn- event-key [from event]
  (string from "/" event))

(defn- init-coordination-state
  "Initialize coordination state in worker state."
  [state]
  (put state :coord @{:children @{} # child-id -> worker-handle
                      :events @{} # event-key -> {:value v :timestamp t}
                      :pending-awaits @{} # event-key -> [{:child-id id :timestamp t} ...]
}))

(defn- get-coord [state]
  (state :coord))

#
# Child management
#

(defn register-child
  "Register a child worker with the coordinator.
   Called by code that spawns participant workers."
  [state child-id worker-handle]
  (def coord (get-coord state))
  (put (coord :children) child-id worker-handle))

(defn unregister-child
  "Remove a child worker from the coordinator."
  [state child-id]
  (def coord (get-coord state))
  (put (coord :children) child-id nil))

(defn get-child
  "Get a child worker handle by ID."
  [state child-id]
  (def coord (get-coord state))
  (get (coord :children) child-id))

#
# Event handling
#

(defn- store-event
  "Store an emitted event."
  [state from event value]
  (def coord (get-coord state))
  (def key (event-key from event))
  (put (coord :events) key
       @{:value value
         :timestamp (os/clock :monotonic)
         :from from
         :event event}))

(defn- get-event
  "Get a stored event, or nil if not found."
  [state from event]
  (def coord (get-coord state))
  (def key (event-key from event))
  (get (coord :events) key))

(defn- add-pending-await
  "Add a pending await request."
  [state for-name event child-id]
  (def coord (get-coord state))
  (def key (event-key for-name event))
  (def pending (or (get (coord :pending-awaits) key) @[]))
  (array/push pending @{:child-id child-id :timestamp (os/clock :monotonic)})
  (put (coord :pending-awaits) key pending))

(defn- get-and-clear-pending
  "Get pending awaits for an event and clear them."
  [state from event]
  (def coord (get-coord state))
  (def key (event-key from event))
  (def pending (get (coord :pending-awaits) key))
  (put (coord :pending-awaits) key nil)
  pending)

#
# Message handlers
#

(defn- handle-emit
  "Handle :emit from a child - store event and notify waiters."
  [state _ msg]
  (def from (msg :from))
  (def event (msg :event))
  (def value (msg :value))

  # Store the event
  (store-event state from event value)

  # Check for pending awaits that can now be resolved
  (def pending (get-and-clear-pending state from event))
  (when pending
    (each p pending
      (def child-id (p :child-id))
      (when-let [child (get-child state child-id)]
        # Send await response to the waiting child
        (:send child (ipc/make-await-response value true))))))

(defn- handle-await
  "Handle :await from a child - check event or queue for later."
  [state _ msg]
  (def for-name (msg :for))
  (def event (msg :event))
  (def child-id (msg :source)) # Need to track which child sent this

  # Check if event already exists
  (def stored (get-event state for-name event))

  (if stored
    (do
      # Event exists, send response immediately
      (when-let [child (get-child state child-id)]
        (:send child (ipc/make-await-response (stored :value) true))))
    (do
      # Event not yet emitted, queue the await
      (add-pending-await state for-name event child-id))))

(defn- handle-graceful-stop
  "Handle :graceful-stop - propagate to all children."
  [state _ msg]
  (def coord (get-coord state))
  (def time-remaining (msg :time-remaining))

  # Forward to all children
  (eachp [child-id child] (coord :children)
    (when child
      (:send child (ipc/make-graceful-stop time-remaining)))))

#
# Child message routing
#
# When receiving messages from children, we need to know which child sent them.
# This is handled by wrapping child communication.
#

(defn wrap-child-recv
  "Create a fiber that reads from a child and routes messages to coordinator.
   This should be spawned for each child worker."
  [state child-id child-handle]
  (ev/spawn
    (while true
      (def msg (try (:recv child-handle) ([_] nil)))
      (unless msg (break))

      # Add source identification
      (put msg :source child-id)

      # Route based on message type
      (case (msg :type)
        :emit (handle-emit state nil msg)
        :await (handle-await state nil msg)
        :log (worker/send-to-parent state msg) # Forward logs up
        :report (worker/send-to-parent state msg) # Forward reports up
        :result (do
                  # Child completed - forward result and clean up
                  (worker/send-to-parent state msg)
                  (unregister-child state child-id))))))

#
# Registration
#

(defn register
  "Register coordination handlers with worker."
  [state]
  (init-coordination-state state)
  (worker/register-handler state :emit handle-emit)
  (worker/register-handler state :await handle-await)
  (worker/register-handler state :graceful-stop handle-graceful-stop)

  # Export helper functions via state for use by test code
  (put state :register-child
       (fn [child-id handle] (register-child state child-id handle)))
  (put state :wrap-child-recv
       (fn [child-id handle] (wrap-child-recv state child-id handle))))

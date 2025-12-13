# Test Extension for Worker
#
# Simple extension that adds a :hello command to test the extension mechanism.
# 
# The register function receives the worker state which has a :handlers table.
# We can add handlers directly to it.

(import ./worker-ipc :as ipc)

(defn- handle-hello
  "Handle the :hello command - reply with 'hello back'"
  [state ipc-handle cmd]
  (def message (or (cmd :message) "hello"))
  (:send ipc-handle (ipc/make-result :ok
                                     :reply (string message " back")
                                     :from-worker (state :id))))

(defn register
  "Register extension commands with the worker.
   Called automatically when extension is loaded via :extend command.
   
   state: worker state table with :handlers for command registration"
  [state]
  # Register handler directly in state's handlers table
  (put (state :handlers) :hello handle-hello))

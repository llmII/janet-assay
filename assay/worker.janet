# Worker Module
#
# Unified worker abstraction for fiber, thread, and subprocess execution.
# All workers use the same interface regardless of underlying implementation.
#
# Workers are:
# - Locked to their type (fiber/thread/subprocess) - no changing mid-operation
# - Controlled via standard commands (ping, shutdown, load, exec, extend, extend-batch)
# - Extensible via extensions for specialized behavior
#
# Architecture:
# - Controller side: spawn returns a handle for sending commands
# - Worker side: worker-loop handles incoming commands
# - Extensions register handlers and use send-to-parent to communicate
#
# Communication:
# - Worker only talks to its parent
# - Parent routes messages between children as needed
# - Extensions use send-to-parent to forward/relay messages

(import ./wire)
(import ./worker-ipc :as ipc)
(import spork/path)

# Capture module path at load time (when *current-file* is set)
(def- this-module-path (dyn *current-file*))
(def- this-module-dir
  (when this-module-path
    (path/dirname this-module-path)))

#
# Worker State
#

(defn make-worker-state
  "Create worker state table.
   
   Extensions can use (send-to-parent state msg) to send messages to parent."
  [id worker-type]
  @{:id id
    :type worker-type
    :status :idle # :idle, :working, :dead
    :pid (os/getpid) # Will be updated for subprocess
    :handlers @{} # Extension command handlers
    :loaded @{} # Loaded files/modules
    :running true # Control flag for worker loop
    :ipc nil # IPC handle (set after connection)
    :children @{}}) # Child workers (for coordination)

(defn send-to-parent
  "Send a message to this worker's parent.
   Used by extensions to forward/relay messages up the hierarchy."
  [state msg]
  (when-let [ipc (state :ipc)]
    (:send ipc msg)))

#
# Worker Handle (Controller Side)
#
# This is what spawn returns to the controller.
#

(defn- make-worker-handle
  "Create a worker handle for the controller to use."
  [state ipc-handle &opt process]
  @{:_state state
    :_ipc ipc-handle
    :_process process # For subprocess: the os/proc

    # Getters
    :id (fn [self] ((self :_state) :id))
    :type (fn [self] ((self :_state) :type))
    :status (fn [self] ((self :_state) :status))
    :pid (fn [self] ((self :_state) :pid))

    # Communication
    :send (fn [self msg]
            (:send (self :_ipc) msg))

    :recv (fn [self &opt timeout]
            (:recv (self :_ipc) timeout))

    :call (fn [self cmd-type timeout & kvs]
            "Send command and wait for response."
            (:call (self :_ipc) cmd-type timeout ;kvs))

    # Standard commands
    :ping (fn [self &opt timeout]
            (default timeout 5)
            (try
              (do
                (:send (self :_ipc) (ipc/cmd-ping))
                (def resp (:recv (self :_ipc) timeout))
                (and resp (= (resp :status) :pong)))
              ([_]
                (put (self :_state) :status :dead)
                false)))

    :shutdown (fn [self &opt timeout]
                (default timeout 5)
                (try
                  (do
                    (:send (self :_ipc) (ipc/cmd-shutdown))
                    (def resp (:recv (self :_ipc) timeout))
                    (put (self :_state) :status :dead)
                    (and resp (= (resp :status) :shutdown)))
                  ([_]
                    (put (self :_state) :status :dead)
                    false)))

    :kill (fn [self]
            (put (self :_state) :status :dead)
            (when-let [proc (self :_process)]
              (try (os/proc-kill proc) ([_] nil))
              (try (os/proc-wait proc) ([_] nil))))

    :load (fn [self file &opt timeout]
            (default timeout 30)
            (:call self :load timeout :file file))

    :exec (fn [self fn-name args &opt timeout]
            (default timeout 60)
            (:call self :exec timeout :fn fn-name :args args))

    :extend (fn [self file &opt timeout]
              (default timeout 10)
              (:call self :extend timeout :file file))

    :close (fn [self]
             (:close (self :_ipc)))})

#
# Worker Loop (Worker Side)
#
# This runs inside the worker (fiber/thread/subprocess).
#

(defn- handle-ping [state ipc]
  (:send ipc (ipc/make-result :pong :pid (state :pid))))

(defn- handle-shutdown [state ipc]
  (put state :running false)
  (:send ipc (ipc/make-result :shutdown)))

(defn- handle-load [state ipc cmd]
  (def file (cmd :file))
  (try
    (do
      (def loaded (require file))
      (put (state :loaded) file loaded)
      (:send ipc (ipc/make-result :ok :file file)))
    ([err]
      (:send ipc (ipc/make-error (string "Failed to load: " err))))))

(defn- handle-exec [state ipc cmd]
  (def fn-name (cmd :fn))
  (def args (or (cmd :args) @[]))
  (try
    (do
      # Look up function - try as symbol in root-env first
      (def fn-sym (if (string? fn-name) (symbol fn-name) fn-name))
      (var the-fn nil)

      # Check dyn first (returns binding table)
      (when-let [d (dyn fn-sym)]
        (set the-fn (if (table? d) (d :value) d)))

      # Check root-env (returns binding table with :value)
      (unless the-fn
        (when-let [b (get root-env fn-sym)]
          (set the-fn (if (table? b) (b :value) b))))

      # Check loaded modules
      (unless the-fn
        (eachp [_ mod] (state :loaded)
          (when-let [b (get mod fn-sym)]
            (set the-fn (if (table? b) (b :value) b))
            (break))))

      (if the-fn
        (do
          (def result (the-fn ;args))
          (:send ipc (ipc/make-result :ok :result result)))
        (:send ipc (ipc/make-error (string "Function not found: " fn-name)))))
    ([err]
      (:send ipc (ipc/make-error (string "Exec failed: " err))))))

(defn- handle-extend [state ipc cmd]
  (def file (cmd :file))
  (try
    (do
      (def ext (require file))
      (put (state :loaded) file ext)
      # Look for register function in extension
      (when-let [register-fn (get ext 'register)]
        ((register-fn :value) state))
      (:send ipc (ipc/make-result :ok :extension file)))
    ([err]
      (:send ipc (ipc/make-error (string "Failed to load extension: " err))))))

(defn- resolve-module-path
  "Resolve module name to file path for loading."
  [modname]
  # Try various standard paths
  (def janet-path (os/getenv "JANET_PATH" (string (os/getenv "HOME") "/.local/lib/janet")))
  (def candidates
    [(string janet-path "/" modname ".janet")
     (string janet-path "/" modname "/init.janet")
     (string "./" modname ".janet")
     (string "./" modname "/init.janet")
     (string modname ".janet")
     (string modname "/init.janet")])
  (var found nil)
  (each path candidates
    (when (os/stat path)
      (set found path)
      (break)))
  found)

(defn- handle-extend-batch [state ipc cmd]
  "Load multiple extensions in one command."
  (def files (cmd :files))
  (def results @[])
  (var all-ok true)
  (each file files
    (try
      (do
        # Try require first (works for main thread and fibers)
        (var ext nil)
        (try
          (set ext (require file))
          ([_]
            # require failed - try dofile with resolved path (for threads)
            (def resolved (resolve-module-path file))
            (if resolved
              (set ext (dofile resolved))
              (error (string "Could not find module: " file)))))

        (put (state :loaded) file ext)
        (when-let [register-fn (get ext 'register)]
          ((register-fn :value) state))
        (array/push results @{:file file :status :ok}))
      ([err]
        (set all-ok false)
        (array/push results @{:file file :status :error :error (string err)}))))
  (if all-ok
    (:send ipc (ipc/make-result :ok :extensions results))
    (:send ipc (ipc/make-result :partial :extensions results))))

(defn- handle-unknown [state ipc cmd]
  # Check if there's a registered handler for this command
  # Support both :cmd (standard commands) and :type (IPC messages like await-response)
  (def cmd-type (or (cmd :cmd) (cmd :type)))
  (if-let [handler (get (state :handlers) cmd-type)]
    (handler state ipc cmd)
    (:send ipc (ipc/make-error (string "Unknown command: " cmd-type)))))

(defn worker-loop
  "Main command loop for a worker.
   state: worker state table
   ipc: worker-ipc handle for communication
   send-ready: if true, send ready signal (default true for fiber/thread, false for subprocess)"
  [state ipc &opt send-ready]
  (default send-ready true) # Default to sending ready (for fiber/thread workers)
  (put state :ipc ipc)

  # Send ready signal if requested
  # For subprocess workers, run-worker sends it before calling this.
  # For fiber/thread workers, this function sends it.
  (when send-ready
    (:send ipc (ipc/make-result :ready :pid (state :pid) :id (state :id))))

  (while (state :running)
    (def cmd (try
               (:recv ipc)
               ([err]
                 (put state :running false)
                 nil)))

    (when cmd
      (put state :status :working)
      (case (cmd :cmd)
        :ping (handle-ping state ipc)
        :shutdown (handle-shutdown state ipc)
        :load (handle-load state ipc cmd)
        :exec (handle-exec state ipc cmd)
        :extend (handle-extend state ipc cmd)
        :extend-batch (handle-extend-batch state ipc cmd)
        (handle-unknown state ipc cmd))
      (put state :status :idle))))

(defn register-handler
  "Register a command handler with a worker.
   Called by extensions to add custom commands."
  [state cmd-type handler-fn]
  (put (state :handlers) cmd-type handler-fn))

#
# Fiber Worker
#

(defn- spawn-fiber-worker
  "Spawn a fiber worker.
   Returns worker handle."
  [id]
  (def state (make-worker-state id :fiber))

  # Create channels for communication
  (def to-worker (ev/chan 10))
  (def from-worker (ev/chan 10))

  # Create IPC handles
  (def controller-ipc (ipc/wrap (wire/connect :channel from-worker to-worker)))
  (def worker-ipc (ipc/wrap (wire/connect :channel to-worker from-worker)))

  # Spawn worker fiber
  (ev/spawn
    (worker-loop state worker-ipc))

  # Wait for ready signal
  (def ready (:recv controller-ipc 5))
  (unless (and ready (= (ready :status) :ready))
    (error "Fiber worker failed to start"))

  (make-worker-handle state controller-ipc))

#
# Thread Worker
#

(defn- spawn-thread-worker
  "Spawn a thread worker.
   Returns worker handle."
  [id]
  (def state (make-worker-state id :thread))

  # Create thread channels for communication
  (def to-worker (ev/thread-chan 10))
  (def from-worker (ev/thread-chan 100))

  # Create controller-side IPC
  (def controller-ipc (ipc/wrap (wire/connect :thread-channel from-worker to-worker)))

  # Spawn worker thread
  (ev/thread
    (fn []
      (def worker-ipc (ipc/wrap (wire/connect :thread-channel to-worker from-worker)))
      (worker-loop state worker-ipc))
    nil :n)

  # Wait for ready signal
  (def ready (:recv controller-ipc 5))
  (unless (and ready (= (ready :status) :ready))
    (error "Thread worker failed to start"))

  (make-worker-handle state controller-ipc))

#
# Subprocess Worker
#

(defn- spawn-subprocess-worker
  "Spawn a subprocess worker.
   Requires a Janet file that will run the worker loop.
   Returns worker handle."
  [id worker-script &opt env]
  (def state (make-worker-state id :subprocess))

  # Inherit environment with pipe setup
  (def env-table (merge (os/environ) (or env @{}) {:in :pipe :out :pipe :err :pipe}))

  # Spawn subprocess
  (def proc (os/spawn ["janet" worker-script] :p env-table))

  # Create IPC over pipes
  # On Windows, use :pipe wire (file-based I/O) to match subprocess stdin/stdout
  # On Unix, use :stream wire (ev-compatible streams)
  (def is-windows (= (os/which) :windows))
  (def controller-ipc
    (if is-windows
      (ipc/wrap (wire/connect :pipe (proc :out) (proc :in)))
      (ipc/wrap (wire/connect :stream (proc :out) (proc :in)))))

  # Wait for ready signal
  (def ready
    (try
      (:recv controller-ipc 10)
      ([err]
        (try (os/proc-kill proc) ([_] nil))
        (try (os/proc-wait proc) ([_] nil))
        (error (string "Subprocess worker failed to start: " err)))))

  (unless (and ready (= (ready :status) :ready))
    (try (os/proc-kill proc) ([_] nil))
    (try (os/proc-wait proc) ([_] nil))
    (error "Subprocess worker failed to send ready signal"))

  # Update state with subprocess pid
  (put state :pid (or (ready :pid) (os/getpid)))

  (make-worker-handle state controller-ipc proc))

#
# Public API
#

(defn spawn
  "Spawn a worker of the specified type.
   
   worker-type: :fiber, :thread, or :subprocess
   
   Named parameters:
   - id: Worker identifier (default: auto-generated)
   - script: For subprocess - path to worker script (default: worker-main.janet)
   - env: For subprocess - additional environment variables
   - extensions: Array of extension file paths to load at startup
   
   Returns worker handle with methods:
   - :id, :type, :status, :pid - Getters
   - :send, :recv, :call - Communication
   - :ping, :shutdown, :kill - Lifecycle
   - :load, :exec, :extend - Commands"
  [worker-type &named id script env extensions]
  (default id (string (gensym)))

  (def handle
    (case worker-type
      :fiber (spawn-fiber-worker id)
      :thread (spawn-thread-worker id)
      :subprocess (do
                    # Default to worker-main.janet in same directory as this module
                    # Use captured this-module-dir from module load time
                    (default script
                      (if this-module-dir
                        (string this-module-dir "/worker-main.janet")
                        # Fallback: try to find via module system
                        (let [resolved (resolve-module-path "assay/worker-main")]
                          (or resolved
                              (error (string "Cannot find worker-main.janet "
                                             "- assay not installed"))))))
                    (spawn-subprocess-worker id script env))
      (errorf "Unknown worker type: %v" worker-type)))

  # Load extensions if specified
  (when (and extensions (not (empty? extensions)))
    (def resp (:call handle :extend-batch 30 :files extensions))
    (when (nil? resp)
      (error "Failed to load extensions: no response from worker (timeout?)"))
    (unless (or (= (resp :status) :ok) (= (resp :status) :partial))
      (error (string "Failed to load extensions: " (or (resp :error) (string/format "%j" resp))))))

  handle)

#
# Worker Script Entry Point
#
# A subprocess worker script should call this to start the worker loop.
#

(defn run-worker
  "Entry point for subprocess worker scripts.
   Call this from your worker script's main."
  [&named id extensions]
  (default id (string (os/getpid)))
  (def state (make-worker-state id :subprocess))

  # Platform-specific stdio access for IPC
  # On Unix: use /dev/stdin and /dev/stdout as streams for ev-compatible I/O
  # On Windows: use stdin/stdout core files with pipe wire (file-based I/O)
  (def is-windows (= (os/which) :windows))
  
  (def ipc
    (if is-windows
      # Windows: use stdin/stdout directly with pipe wire (file-based)
      (ipc/wrap (wire/connect :pipe stdin stdout))
      # Unix: open /dev/stdin and /dev/stdout as streams for ev-compatible I/O
      (let [in-stream (os/open "/dev/stdin" :r)
            out-stream (os/open "/dev/stdout" :w)]
        (ipc/wrap (wire/connect :stream in-stream out-stream)))))

  # Pre-load extensions if provided (before entering loop)
  (when extensions
    (each file extensions
      (try
        (do
          (def ext (require file))
          (put (state :loaded) file ext)
          (when-let [register-fn (get ext 'register)]
            ((register-fn :value) state)))
        ([err]
          (eprintf "Warning: Failed to load extension %s: %s" file err)))))

  # Send ready signal to spawner
  (:send ipc @{:status :ready :pid (os/getpid) :id id})

  # Enter worker loop (don't send ready again - we just sent it)
  (worker-loop state ipc false))


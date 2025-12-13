# Scratch Path Module
#
# Provides scratch directories for tests to create temporary files.
# Each test/combo gets its own isolated directory.
#
# Design:
# - Runner creates .scratch under test directory at startup (runner-side)
# - Each test gets deterministic subdirectory name (base64 of name+config)
# - Cleaned up at end of testing (runner-side)
# - Workers receive scratch-root via config/context (no module state)
# - Tests access via (scratch-dir) which uses test context
#
# Architecture:
# - Runner-side functions use module state (only runner process calls these)
# - Worker-side functions are pure (receive scratch-root as parameter)

(import ./config)
(import spork/path)

#
# Pure helper functions (no module state - safe for workers)
#

(defn- url-safe-b64
  "Convert standard base64 to URL-safe variant for directory names.
   Replaces + with - and / with _"
  [s]
  (def s1 (string/replace-all "+" "-" s))
  (def s2 (string/replace-all "/" "_" s1))
  (string/replace-all "=" "" s2))

(defn generate-dir-name
  "Generate a deterministic directory name for a test.
   Name is base64 of test-name + sorted config key=value pairs.
   Pure function - safe for workers."
  [test-name &opt combo]
  (def parts @[test-name])
  (when combo
    (def sorted-keys (sort (keys combo)))
    (each k sorted-keys
      (array/push parts (string k "=" (combo k)))))
  (def combined (string/join parts "|"))
  (url-safe-b64 (config/b64-encode combined)))

(defn- ensure-dir
  "Create directory if it doesn't exist, creating parents as needed. Returns true if created."
  [dir-path]
  (when (not (os/stat dir-path))
    # Create parent directories first if needed
    (def parts (path/parts dir-path))
    (def is-absolute (path/abspath? dir-path))
    (var current (if is-absolute "/" nil))
    (each part parts
      (when (> (length part) 0)
        (if (nil? current)
          (set current part)
          (set current (path/join current part)))
        (when (not (os/stat current))
          (os/mkdir current))))
    true))

(defn- rmdir-recursive
  "Remove directory and all contents recursively."
  [dir-path]
  (when-let [stat (os/stat dir-path)]
    (when (= (stat :mode) :directory)
      (each entry (os/dir dir-path)
        (rmdir-recursive (path/join dir-path entry)))
      (os/rmdir dir-path))
    (when (= (stat :mode) :file)
      (os/rm dir-path))))

#
# Worker-side API (pure functions - receive scratch-root as parameter)
#

(defn compute-path
  "Compute scratch directory path for a test.
   Pure function - does not create directory or use module state.
   
   scratch-root: Base scratch directory path
   test-name: Name of the test
   combo: Optional table of combo params"
  [scratch-root test-name &opt combo]
  (def dir-name (generate-dir-name test-name combo))
  (path/join scratch-root dir-name))

(defn ensure-test-dir
  "Ensure scratch directory exists for a test. Creates if needed.
   Pure function - safe for workers.
   
   scratch-root: Base scratch directory path
   test-name: Name of the test
   combo: Optional table of combo params
   
   Returns: absolute path to the scratch directory"
  [scratch-root test-name &opt combo]
  (def dir-path (compute-path scratch-root test-name combo))
  (ensure-dir dir-path)
  dir-path)

#
# Runner-side API (explicit state - no module vars)
#
# Returns state table that caller must track and pass to cleanup.
#

(defn init
  "Initialize scratch directory system.
   Called by runner at startup.
   base-path is typically PROJECT_ROOT/test
   
   Returns: state table with :root and :enabled
   Caller must track this and pass to cleanup."
  [base-path]
  (def scratch-path (path/join base-path ".scratch"))
  (ensure-dir scratch-path)
  @{:root scratch-path :enabled true})

(defn cleanup
  "Clean up scratch directory.
   Called by runner at shutdown.
   
   scratch-state: state table returned by init"
  [scratch-state]
  (when (and scratch-state (scratch-state :enabled))
    # Remove the .scratch root recursively
    (when-let [scratch-root (scratch-state :root)]
      (when (os/stat scratch-root)
        (rmdir-recursive scratch-root)))
    (put scratch-state :enabled false)
    (put scratch-state :root nil)))

(defn enabled?
  "Check if scratch directory system is enabled.
   
   scratch-state: state table returned by init"
  [scratch-state]
  (and scratch-state (scratch-state :enabled)))

(defn root
  "Get the scratch root directory path.
   
   scratch-state: state table returned by init"
  [scratch-state]
  (when scratch-state
    (scratch-state :root)))

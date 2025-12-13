# Generic worker subprocess script
#
# This is the entry point for subprocess workers.
# It runs the standard worker loop and can be extended via :extend command
# or via command-line extensions.
#
# Usage:
#   janet worker-main.janet [--ext path/to/ext.janet ...]
#
# Extensions are loaded before the worker loop starts.

(import spork/path)

# Determine script directory (where worker-main.janet is located)
(def script-dir (path/dirname (dyn *current-file*)))

# Add current working directory to module path for loading suites
(def cwd (os/cwd))
(array/insert module/paths 0 [(string cwd "/?.janet") :source])
(array/insert module/paths 0 [(string cwd "/?/init.janet") :source])

# Add script directory's parent to module path for loading assay modules
# This allows `require "assay/suite-worker-ext"` to work
(def assay-parent-dir (path/parent script-dir))
(when (and assay-parent-dir (not= assay-parent-dir ""))
  (array/insert module/paths 0 [(string assay-parent-dir "/?.janet") :source])
  (array/insert module/paths 0 [(string assay-parent-dir "/?/init.janet") :source]))

# Also add script directory itself for relative imports
(array/insert module/paths 0 [(string script-dir "/?.janet") :source])
(array/insert module/paths 0 [(string script-dir "/?/init.janet") :source])

(import ./worker)

(defn- parse-args [args]
  "Parse command line arguments, extracting extensions."
  (def extensions @[])
  (var i 0)
  (while (< i (length args))
    (def arg (get args i))
    (cond
      (= arg "--ext")
      (do
        (++ i)
        (when (< i (length args))
          (array/push extensions (get args i))))

      (string/has-prefix? "--ext=" arg)
      (array/push extensions (string/slice arg 6)))
    (++ i))
  extensions)

(defn main [& args]
  # Parse extensions from command line
  (def extensions (parse-args args))

  # Run worker with pre-loaded extensions
  (worker/run-worker :extensions (if (empty? extensions) nil extensions)))

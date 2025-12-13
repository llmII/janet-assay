# Config module - Configuration resolution and BEJ symlink support
#
# Config resolution priority: CLI > symlink > env > defaults
#
# BEJ (Base64 Encoded JDN) allows passing config through symlink names:
#   test-runner.BEJ.eyJ2ZXJib3NpdHkiOjJ9  -> {:verbosity 2}

(import ./jdn)
(import ./filter)
(import spork/path)

#
# Base64 encoding/decoding
#

(def- b64-chars "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

(defn b64-encode
  "Encode bytes/string to base64 string."
  [data]
  (def buf @"")
  (def len (length data))
  (var i 0)
  (while (< i len)
    (def b0 (data i))
    (def b1 (if (< (+ i 1) len) (data (+ i 1)) 0))
    (def b2 (if (< (+ i 2) len) (data (+ i 2)) 0))

    (def n (bor (blshift b0 16) (blshift b1 8) b2))

    (buffer/push-byte buf (b64-chars (band (brshift n 18) 0x3f)))
    (buffer/push-byte buf (b64-chars (band (brshift n 12) 0x3f)))

    (if (< (+ i 1) len)
      (buffer/push-byte buf (b64-chars (band (brshift n 6) 0x3f)))
      (buffer/push-byte buf (chr "=")))

    (if (< (+ i 2) len)
      (buffer/push-byte buf (b64-chars (band n 0x3f)))
      (buffer/push-byte buf (chr "=")))

    (+= i 3))
  (string buf))

(defn- b64-decode
  "Decode base64 string to bytes."
  [s]
  (def buf @"")
  (def len (length s))
  (var i 0)
  (while (< i len)
    (def c0 (string/find (string/from-bytes (s i)) b64-chars))
    (def c1 (string/find (string/from-bytes (s (+ i 1))) b64-chars))
    (def c2 (if (and (< (+ i 2) len) (not= (s (+ i 2)) (chr "=")))
              (string/find (string/from-bytes (s (+ i 2))) b64-chars)
              nil))
    (def c3 (if (and (< (+ i 3) len) (not= (s (+ i 3)) (chr "=")))
              (string/find (string/from-bytes (s (+ i 3))) b64-chars)
              nil))

    (when (and c0 c1)
      (def n (bor (blshift c0 18)
                  (blshift c1 12)
                  (if c2 (blshift c2 6) 0)
                  (or c3 0)))
      (buffer/push-byte buf (band (brshift n 16) 0xff))
      (when c2
        (buffer/push-byte buf (band (brshift n 8) 0xff)))
      (when c3
        (buffer/push-byte buf (band n 0xff))))

    (+= i 4))
  (string buf))

#
# BEJ encoding/decoding
#

(defn encode-bej
  "Encode a Janet value as BEJ (Base64 Encoded JDN)."
  [value]
  (b64-encode (jdn/encode value)))

(defn decode-bej
  "Decode a BEJ string to a Janet value."
  [bej-str]
  (jdn/decode (b64-decode bej-str)))

#
# Symlink config resolution
#

(defn extract-bej-from-path
  "Extract BEJ config from a path like 'runner.BEJ.eyJ2ZXJib3NpdHkiOjJ9'.
   Returns nil if no BEJ found."
  [path-str]
  (def filename (path/basename path-str))
  (def parts (string/split ".BEJ." filename))
  (when (= (length parts) 2)
    (def bej-part (first (string/split "." (parts 1))))
    (try
      (decode-bej bej-part)
      ([_] nil))))

(defn resolve-symlink-config
  "Resolve config from symlink chain.
   Follows symlinks and extracts BEJ config from any link in the chain."
  [path-str]
  (var current-path path-str)
  (var config nil)
  (var depth 0)
  (def max-depth 10)

  (while (and (< depth max-depth) (nil? config))
    # Check for BEJ in current path
    (set config (extract-bej-from-path current-path))

    # If no config and path is symlink, follow it
    (when (nil? config)
      (def stat (os/lstat current-path))
      (if (and stat (= (stat :mode) :link))
        (set current-path (os/readlink current-path))
        (break)))

    (++ depth))

  config)

#
# Environment variable config
#

(defn resolve-env-config
  "Resolve config from environment variables with given prefix.
   Example: prefix 'ASSAY' looks for ASSAY_VERBOSITY, ASSAY_SUITE, etc."
  [prefix]
  (def config @{})

  (when-let [v (os/getenv (string prefix "_VERBOSITY"))]
    (put config :verbosity (scan-number v)))

  (when-let [v (os/getenv (string prefix "_SUITE"))]
    (put config :suite-filter v))

  (when-let [v (os/getenv (string prefix "_CATEGORY"))]
    (put config :category-filter v))

  (when-let [v (os/getenv (string prefix "_JSON"))]
    (put config :json-output v))

  (when-let [v (os/getenv (string prefix "_SHOW"))]
    (put config :show (string/split "," v)))

  (when-let [v (os/getenv (string prefix "_SCRATCH_DIR"))]
    (put config :scratch-dir v))

  (when-let [v (os/getenv (string prefix "_FILTER"))]
    (put config :filter v))

  config)

#
# Unified filter syntax parsing
#
# Uses the new URI-style filter syntax: category/suite/test[matrix]<coordinated>
# Examples:
#   unit                           - All tests in 'unit' category
#   unit/tls                       - TLS suite in unit category
#   unit/tls/handshake             - 'handshake' test in TLS suite
#   unit/{tls,dtls}                - Both tls and dtls suites in unit
#   */tls                          - TLS suite in any category
#   unit/tls/buffer-test[size=1024] - Specific matrix combo
#   unit/tls/buffer-test[size=1..10] - Range of matrix values
#   !unit/tls                      - Negate: skip tls suite
#

(defn parse-unified-filter
  "Parse unified filter syntax using URI-style filter.
   Returns parsed filters array from filter.janet module.
   
   Accepts both old and new syntax:
   - New: 'category/suite/test[matrix]<coord>'
   - Old: 'suites:x,y::categories:a::test:pat::matrix:key=val' (for backward compat)"
  [filter-str]
  (when (or (nil? filter-str) (= (length filter-str) 0))
    (break @[]))

  # Detect old syntax (contains '::' separator or 'suites:' etc)
  (if (or (string/find "::" filter-str)
          (string/has-prefix? "suites:" filter-str)
          (string/has-prefix? "suite:" filter-str)
          (string/has-prefix? "categories:" filter-str)
          (string/has-prefix? "category:" filter-str)
          (string/has-prefix? "test:" filter-str)
          (string/has-prefix? "tests:" filter-str)
          (string/has-prefix? "matrix:" filter-str))
    # Convert old syntax to new filter array
    (do
      (def result @[])
      (def sections (string/split "::" filter-str))
      (var category-pat nil)
      (var suite-pat nil)
      (var test-pat nil)
      (var matrix-params @{})

      (each section sections
        (def parts (string/split ":" section 2))
        (when (= (length parts) 2)
          (def [key values] parts)
          (case key
            "suites" (set suite-pat values)
            "suite" (set suite-pat values)
            "categories" (set category-pat values)
            "category" (set category-pat values)
            "test" (set test-pat values)
            "tests" (set test-pat values)
            "matrix"
            (each val (string/split "," values)
              (def eq-pos (string/find "=" val))
              (when eq-pos
                (def k (keyword (string/slice val 0 eq-pos)))
                (def v (string/slice val (+ eq-pos 1)))
                # Check if value is numeric using explicit range pattern (thread-safe)
                (put matrix-params k @[(if (peg/match ~(* (some (range "09")) -1) v)
                                         (scan-number v)
                                         v)]))))))

      # Build a filter struct from the old syntax parts
      (def filt @{:negate false})
      (when category-pat (put filt :category category-pat))
      (when suite-pat (put filt :suite suite-pat))
      (when test-pat (put filt :test test-pat))
      (when (> (length matrix-params) 0) (put filt :matrix matrix-params))

      # Only add if at least one filter criterion
      (when (or category-pat suite-pat test-pat (> (length matrix-params) 0))
        (array/push result filt))
      result)

    # New URI-style syntax - use filter module
    (filter/parse-filter filter-str)))

#
# Config merging
#

(defn merge-configs
  "Merge configs with priority: later args override earlier.
   Nil values don't override."
  [& configs]
  (def result @{})
  (each cfg configs
    (when cfg
      (each [k v] (pairs cfg)
        (when (not (nil? v))
          (put result k v)))))
  result)

(defn resolve-full-config
  "Resolve full config from all sources.
   Priority: cli > symlink > env > defaults"
  [cli-config script-path env-prefix defaults]
  (def env-config (resolve-env-config env-prefix))
  (def symlink-config (resolve-symlink-config script-path))
  (merge-configs defaults env-config symlink-config cli-config))

#
# BEJ Symlink Tools
#
# BEJ (Base64 Encoded JDN) symlinks provide a way to configure test runners
# without modifying code or environment variables.
#
# Architecture:
# 1. A hidden .BEJ. file contains the actual configuration
# 2. A human-readable symlink points to the .BEJ. file
# 3. The runner follows the symlink chain and extracts config
#
# Example:
#   .my-runner.BEJ.eyJ2ZXJib3NpdHkiOjN9  # Hidden file with config
#   fast-tests -> .my-runner.BEJ.eyJ2ZXJib3NpdHkiOjN9  # Human-readable link
#
# When user runs ./fast-tests, the runner:
# 1. Sees it's executed via symlink
# 2. Follows the chain to find .BEJ. file
# 3. Decodes config: {:verbosity 3}
#
# This allows arbitrary human-readable names while the actual config
# is encoded in the (hidden) BEJ-named file.
#

(defn create-bej-symlink
  ``Create a BEJ symlink configuration.
   
   Creates two items:
   1. A hidden BEJ file: .{base-name}.BEJ.{encoded-config}
   2. A human-readable symlink pointing to the BEJ file
   
   Parameters:
   - config: Janet table of configuration values
   - base-name: Base name for the BEJ file (e.g., "runner")
   - link-name: Human-readable name for the symlink (e.g., "fast-tests")
   - target-dir: Directory to create files in (default: current directory)
   
   Returns: Path to created symlink, or nil on error.``
  [config base-name link-name &opt target-dir]
  (default target-dir ".")

  # Encode config as BEJ
  (def bej-encoded (encode-bej config))

  # Create hidden BEJ filename
  (def bej-filename (string "." base-name ".BEJ." bej-encoded))
  (def bej-path (string target-dir "/" bej-filename))

  # Create symlink path
  (def link-path (string target-dir "/" link-name))

  # Check if link already exists
  (when (os/stat link-path)
    (error (string "File already exists: " link-path)))

  # Create the BEJ file (empty, just the name matters) if it doesn't exist
  (unless (os/stat bej-path)
    (spit bej-path ""))

  # Create symlink pointing to BEJ file
  (os/symlink bej-filename link-path)

  link-path)

(defn read-symlink-config
  ``Read and decode configuration from a symlink.
   
   Follows the symlink chain and extracts BEJ configuration.
   Returns a table with:
   - :config - The decoded configuration table
   - :bej-path - Path to the BEJ file
   - :encoded - The raw BEJ-encoded string
   
   Returns nil if no BEJ config found in chain.``
  [symlink-path]
  (var current-path symlink-path)
  (var depth 0)
  (def max-depth 10)
  (var result nil)

  (while (and (< depth max-depth) (nil? result))
    # Check for BEJ in current path name
    (def filename (path/basename current-path))
    (def parts (string/split ".BEJ." filename))

    (when (= (length parts) 2)
      # Found BEJ - extract and decode
      (def bej-part (first (string/split "." (parts 1))))
      (try
        (do
          (def config (decode-bej bej-part))
          (set result @{:config config
                        :bej-path current-path
                        :encoded bej-part}))
        ([_] nil)))

    # Follow symlink if possible (only if we haven't found result yet)
    (when (nil? result)
      (def stat (os/lstat current-path))
      (if (and stat (= (stat :mode) :link))
        (do
          (def link-target (os/readlink current-path))
          # Handle relative vs absolute symlink target
          (if (path/abspath? link-target)
            (set current-path link-target)
            (do
              (def dir (path/dirname current-path))
              (set current-path (if (or (nil? dir) (= dir ""))
                                  link-target
                                  (path/join dir link-target))))))
        (break)))

    (++ depth))

  result)

(defn format-config-for-display
  ``Format a configuration table for human-readable display.
   Returns a multi-line string.``
  [config]
  (def lines @[])
  (each [k v] (sort (pairs config))
    (array/push lines (string/format "  %s: %j" k v)))
  (string/join lines "\n"))

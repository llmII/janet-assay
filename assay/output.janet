# Output module - Display system with logical groupings
#
# Display is organized into logical groups, each with its own verbosity threshold.
# This allows fine-grained control via --show flags.
#
# Groups and default levels:
#   summary        (0) - Final totals
#   suites         (1) - Suite pass/fail lines  
#   categories     (2) - Category headers
#   timing         (2) - Duration stats
#   memory         (2) - Memory usage
#   matrix-summary (2) - Matrix combo counts
#   skip-reasons   (4) - Why skipped
#   fail-reasons   (4) - Why expected to fail
#   combos         (5) - Individual combo results
#   stacktraces    (6) - Full stack traces
#   failing-forms  (6) - Failing assertion forms

# Default verbosity thresholds for each display group
(def- default-group-levels
  @{:summary 0
    :suites 1
    :categories 2
    :timing 2
    :memory 2
    :matrix-summary 2
    :skip-reasons 4
    :fail-reasons 4
    :combos 5
    :stacktraces 6
    :failing-forms 6})

# Runtime group levels (can be overridden)
(var- group-levels (table/clone default-group-levels))

# Current verbosity level
(var- current-verbosity 0)

# Display mode: :pretty (default) or :plain
(var- display-mode :pretty)

# Memory tracking enabled flag
(var- memory-tracking-enabled false)

#
# Configuration
#

(defn set-verbosity
  "Set the current verbosity level (0-6)."
  [level]
  (set current-verbosity level))

(defn get-verbosity
  "Get the current verbosity level."
  []
  current-verbosity)

(defn set-display-mode
  "Set display mode: :pretty (Unicode symbols) or :plain (ASCII only)."
  [mode]
  (set display-mode mode))

(defn get-display-mode
  "Get current display mode."
  []
  display-mode)

(defn get-display-groups
  "Get the current display group levels as a table."
  []
  (table/clone group-levels))

(defn set-group-level
  "Set the verbosity threshold for a display group."
  [group level]
  (put group-levels group level))

(defn get-group-level
  "Get the verbosity threshold for a display group."
  [group]
  (or (group-levels group)
      (default-group-levels group)
      6))

(defn should-display
  "Check if content at given level should display for a group."
  [group level]
  (def group-threshold (get-group-level group))
  (and (>= current-verbosity group-threshold)
       (<= level current-verbosity)))

#
# Symbols for output (must be before status-symbol)
#

(def- pretty-symbols
  {:pass "✓"
   :fail "✗"
   :skip "○"
   :timeout "⏱"
   :partial "◐"
   :suite-border "═"
   :expected-fail "✓"
   :unexpected-pass "✗"})

(def- plain-symbols
  {:pass "PASS"
   :fail "FAIL"
   :skip "SKIP"
   :timeout "TIMEOUT"
   :partial "PARTIAL"
   :suite-border "="
   :expected-fail "XFAIL"
   :unexpected-pass "XPASS"})

(defn sym
  "Get symbol for status, respecting display mode."
  [k]
  (if (= display-mode :plain)
    (or (plain-symbols k) "?")
    (or (pretty-symbols k) "?")))

(defn status-symbol
  "Get the display symbol for a status."
  [status]
  (sym status))

(defn reset-group-levels
  "Reset all group levels to defaults."
  []
  (set group-levels (table/clone default-group-levels)))

(defn parse-show-flag
  "Parse a --show flag value like 'timing:1' or 'stacktraces:3'.
   Returns [group level] or nil if invalid."
  [flag-value]
  (def parts (string/split ":" flag-value))
  (when (= (length parts) 2)
    (def group (keyword (parts 0)))
    (def level (scan-number (parts 1)))
    (when (and group level (>= level 0) (<= level 6))
      [group level])))

(defn apply-show-flags
  "Apply an array of --show flag values."
  [flags]
  (each flag flags
    (when-let [[group level] (parse-show-flag flag)]
      (set-group-level group level))))

#
# Display predicates
#

(defn show?
  "Check if a display group should be shown at current verbosity."
  [group]
  (>= current-verbosity (get-group-level group)))

(defn show-summary? [] (show? :summary))
(defn show-suites? [] (show? :suites))
(defn show-categories? [] (show? :categories))
(defn show-timing? [] (show? :timing))
(defn show-memory? [] (show? :memory))
(defn show-matrix-summary? [] (show? :matrix-summary))
(defn show-skip-reasons? [] (show? :skip-reasons))
(defn show-fail-reasons? [] (show? :fail-reasons))
(defn show-combos? [] (show? :combos))
(defn show-stacktraces? [] (show? :stacktraces))
(defn show-failing-forms? [] (show? :failing-forms))

(defn enable-failing-forms
  "Enable failing forms display regardless of verbosity level."
  []
  (set-group-level :failing-forms 0))

(defn enable-memory-tracking
  "Enable memory tracking display (sets memory group to level 0 so it always shows)."
  []
  (set memory-tracking-enabled true)
  (set-group-level :memory 0))

(defn memory-tracking-enabled?
  "Check if memory tracking is enabled."
  []
  memory-tracking-enabled)

#
# Formatting helpers
#

(defn format-duration
  "Format a duration in seconds in human-friendly format."
  [secs]
  (cond
    (< secs 0.001) (string/format "%.0fµs" (* secs 1000000))
    (< secs 1) (string/format "%.0fms" (* secs 1000))
    (< secs 60) (string/format "%.2fs" secs)
    (< secs 3600)
    (let [mins (math/floor (/ secs 60))
          remaining-secs (- secs (* mins 60))]
      (if (< remaining-secs 1)
        (string/format "%dm" mins)
        (string/format "%dm%.0fs" mins remaining-secs)))
    (let [hours (math/floor (/ secs 3600))
          remaining (- secs (* hours 3600))
          mins (math/floor (/ remaining 60))
          remaining-secs (- remaining (* mins 60))]
      (cond
        (and (< mins 1) (< remaining-secs 1)) (string/format "%dh" hours)
        (< remaining-secs 1) (string/format "%dh%dm" hours mins)
        (string/format "%dh%dm%.0fs" hours mins remaining-secs)))))

(defn format-memory
  "Format memory in bytes."
  [bytes]
  (def b (if (number? bytes) bytes 0))
  (cond
    (< b 1024) (string/format "%dB" (math/floor b))
    (< b (* 1024 1024)) (string/format "%.1fKB" (/ b 1024))
    (string/format "%.1fMB" (/ b (* 1024 1024)))))

#
# Output functions for each display group
#

(defn print-category-header
  "Print category header like [unit]."
  [category-name]
  (when (show-categories?)
    (printf "\n[%s]" category-name)))

(defn print-suite-result
  "Print suite result line (indented under category)."
  [suite-name passed failed skipped &opt expected-failed filtered timing]
  (when (show-suites?)
    (def status-sym (if (= failed 0) (sym :pass) (sym :fail)))
    (def timing-str
      (if (and timing (show-timing?))
        (string " " (format-duration timing))
        ""))
    (def expected-str
      (if (and expected-failed (> expected-failed 0))
        (string ", " expected-failed " expected-fail")
        ""))
    (def filtered-str
      (if (and filtered (> filtered 0))
        (string ", " filtered " filtered")
        ""))
    (printf "  %s %s: %d passed, %d failed, %d skipped%s%s%s"
            status-sym suite-name passed failed skipped expected-str filtered-str timing-str)))

(defn print-suite-header
  "Print suite header for detailed output (indented under category)."
  [suite-name]
  (when (show-combos?)
    (printf "\n  %s:" suite-name)))

(defn print-test-pass
  "Print passing test (indented under suite)."
  [test-name &opt timing expected-fail]
  (when (show-combos?)
    (def timing-str
      (if (and timing (show-timing?))
        (string " " (format-duration timing))
        ""))
    (def expected-str
      (if expected-fail " (expected-fail)" ""))
    (printf "    %s %s%s%s" (sym :pass) test-name expected-str timing-str)))

(defn print-test-fail
  "Print failing test with optional test body and bound vars (indented under suite)."
  [test-name &opt error-msg stack-trace timing timed-out test-body bound-vars]
  (when (show-combos?)
    (def timing-str
      (if (and timing (show-timing?))
        (string " " (format-duration timing))
        ""))
    (def status-sym (if timed-out (sym :timeout) (sym :fail)))
    (def timeout-str (if timed-out " (timeout)" ""))
    (printf "    %s %s%s%s" status-sym test-name timeout-str timing-str)

    (when (and error-msg (show-stacktraces?))
      (printf "      Error: %s" error-msg))

    (when (and stack-trace (show-stacktraces?) (> (length stack-trace) 0))
      (print "      Stack trace:")
      (each line (string/split "\n" stack-trace)
        (when (> (length line) 0)
          (printf "        %s" line))))

    # Show failing test body and bound vars when enabled
    (when (show-failing-forms?)
      (when (and bound-vars (not (empty? bound-vars)))
        (print "      Bound variables:")
        (each [k v] (pairs bound-vars)
          (printf "        %s = %j" k v)))
      (when test-body
        (print "      Test body:")
        (printf "        %s" test-body)))))

(defn print-test-skip
  "Print skipped test (indented under suite)."
  [test-name &opt reason]
  (when (show-combos?)
    (def reason-str
      (if (and reason (show-skip-reasons?))
        (string " (" reason ")")
        ""))
    (printf "    %s %s (skipped)%s" (sym :skip) test-name reason-str)))

(defn print-test-expected-fail
  "Print expected failure with optional test body and bound vars (indented under suite)."
  [test-name &opt reason timing error-msg test-body bound-vars]
  (when (show-combos?)
    (def timing-str
      (if (and timing (show-timing?))
        (string " " (format-duration timing))
        ""))
    (def reason-str
      (if (and reason (show-fail-reasons?))
        (string " (" reason ")")
        ""))
    (printf "    %s %s (expected-fail)%s%s"
            (sym :expected-fail) test-name reason-str timing-str)

    # Show error message for expected failures at high verbosity
    (when (and error-msg (show-stacktraces?))
      (printf "      Error: %s" error-msg))

    # Show failing test body and bound vars when enabled
    (when (show-failing-forms?)
      (when (and bound-vars (not (empty? bound-vars)))
        (print "      Bound variables:")
        (each [k v] (pairs bound-vars)
          (printf "        %s = %j" k v)))
      (when test-body
        (print "      Test body:")
        (printf "        %s" test-body)))))

(defn print-test-unexpected-pass
  "Print unexpected pass (expected to fail but passed) (indented under suite)."
  [test-name &opt timing]
  (when (show-combos?)
    (def timing-str
      (if (and timing (show-timing?))
        (string " " (format-duration timing))
        ""))
    (printf "    %s %s (unexpected-pass)%s"
            (sym :unexpected-pass) test-name timing-str)))

(defn print-matrix-summary
  "Print matrix combination summary (indented under suite).
   Format: ✓ [test-name]: PASS 45/48 (3 expected-fail, 0 skipped)"
  [summary]
  (when (show-matrix-summary?)
    (def name (summary :name))
    (def total (summary :total))
    (def passed (summary :passed))
    (def failed (summary :failed))
    (def expected-failed (or (summary :expected-failed) 0))
    (def skipped (or (summary :skipped) 0))
    (def status (or (summary :status) :pass))
    (def run-count (+ passed failed expected-failed))

    (def status-sym (case status
                      :pass (sym :pass)
                      :fail (sym :fail)
                      :partial "◐"
                      "?"))

    (def status-str (case status
                      :pass "PASS"
                      :fail "FAIL"
                      :partial "PARTIAL"
                      "?"))

    # Build optional details
    (def details @[])
    (when (> expected-failed 0)
      (array/push details (string expected-failed " expected-fail")))
    (when (> skipped 0)
      (array/push details (string skipped " skipped")))

    (def details-str
      (if (empty? details)
        ""
        (string " (" (string/join details ", ") ")")))

    (printf "      %s [%s]: %s %d/%d%s"
            status-sym name status-str run-count total details-str)))

(defn print-final-summary
  "Print final summary. Always shown at verbosity >= 0.
   wall-clock-duration is the actual elapsed time from runner start to end."
  [total-passed total-failed total-skipped
   &opt total-expected-failed total-timed-out total-filtered
   total-timing wall-clock-duration]
  (when (show-summary?)
    (print "")
    (print (string/repeat "=" 50))
    (printf "TOTAL: %d passed, %d failed, %d skipped"
            total-passed total-failed total-skipped)
    (when (and total-expected-failed (> total-expected-failed 0))
      (printf "       %d expected-fail" total-expected-failed))
    (when (and total-timed-out (> total-timed-out 0))
      (printf "       %d timed-out" total-timed-out))
    (when (and total-filtered (> total-filtered 0))
      (printf "       %d filtered" total-filtered))
    (when (and total-timing (show-timing?))
      (printf "       %s total test time" (format-duration total-timing)))
    (when (and wall-clock-duration (show-timing?))
      (printf "       %s wall clock" (format-duration wall-clock-duration)))
    (print (string/repeat "=" 50))

    (if (= total-failed 0)
      (printf "\n%s ALL TESTS PASSED" (sym :pass))
      (printf "\n%s TESTS FAILED" (sym :fail)))))

(defn print-memory-stats
  "Print memory statistics."
  [before-mem after-mem]
  (when (show-memory?)
    (def delta (- after-mem before-mem))
    (printf "    Memory: %s -> %s (Δ%s%s)"
            (format-memory before-mem)
            (format-memory after-mem)
            (if (>= delta 0) "+" "")
            (format-memory (math/abs delta)))))

#
# Result printing dispatcher
#

(defn print-test-result
  "Print a test result based on its status."
  [result]
  (def status (result :status))
  (def name (result :name))
  (def duration (result :duration))
  (def error (result :error))
  (def stack-trace (result :stack-trace))
  (def skip-reason (result :skip-reason))
  (def expected-fail (result :expected-fail))
  (def timed-out (result :timed-out))
  (def test-body (result :test-body))
  (def bound-vars (result :bound-vars))
  (def memory (result :memory))

  (case status
    :pass (print-test-pass name duration)
    :fail (print-test-fail name error stack-trace duration timed-out test-body bound-vars)
    :skip (print-test-skip name skip-reason)
    :expected-fail (print-test-expected-fail name nil duration error test-body bound-vars)
    :unexpected-pass (print-test-unexpected-pass name duration))

  # Print memory if tracking enabled and data available
  (when (and (show-memory?) memory)
    (def before-mem (memory :before))
    (def after-mem (memory :after))
    (when (and before-mem after-mem)
      (print-memory-stats before-mem after-mem))))

#
# Memory summary functions
#

(defn print-suite-memory-summary
  "Print memory summary for a suite (indented under category)."
  [suite-name total-before total-after test-count]
  (when (show-memory?)
    (def delta (- total-after total-before))
    (def avg-delta (if (> test-count 0) (/ delta test-count) 0))
    (printf "    Memory [%s]: %s -> %s (Δ%s%s, avg Δ%s%s per test)"
            suite-name
            (format-memory total-before)
            (format-memory total-after)
            (if (>= delta 0) "+" "")
            (format-memory (math/abs delta))
            (if (>= avg-delta 0) "+" "")
            (format-memory (math/abs avg-delta)))))

(defn print-category-summary
  "Print category summary with stats."
  [category-name passed failed skipped expected-failed filtered suite-count timing]
  (when (show-categories?)
    (def status-sym (if (= failed 0) (sym :pass) (sym :fail)))
    (def timing-str
      (if (and timing (show-timing?))
        (string " " (format-duration timing))
        ""))
    (def expected-str
      (if (and expected-failed (> expected-failed 0))
        (string ", " expected-failed " expected-fail")
        ""))
    (def filtered-str
      (if (and filtered (> filtered 0))
        (string ", " filtered " filtered")
        ""))
    (printf "  %s [%s]: %d suites, %d passed, %d failed, %d skipped%s%s%s"
            status-sym category-name suite-count passed failed skipped
            expected-str filtered-str timing-str)))

(defn print-category-memory-summary
  "Print memory summary for a category."
  [category-name total-before total-after suite-count test-count]
  (when (show-memory?)
    (def delta (- total-after total-before))
    (def avg-delta (if (> test-count 0) (/ delta test-count) 0))
    (printf "  Memory [%s]: Δ%s%s across %d suites, %d tests"
            category-name
            (if (>= delta 0) "+" "")
            (format-memory (math/abs delta))
            suite-count
            test-count)))

(defn print-total-memory-summary
  "Print total memory summary for entire test run.
   Shows delta (sum of all test memory deltas) and average per test."
  [total-before total-after category-count suite-count test-count]
  (when (show-memory?)
    (def delta (- total-after total-before))
    (def avg-delta (if (> test-count 0) (/ delta test-count) 0))
    (print "")
    (print "Memory Summary:")
    (printf "  Total Δ:  %s%s" (if (>= delta 0) "+" "") (format-memory (math/abs delta)))
    (printf "  Avg/test: %s%s" (if (>= avg-delta 0) "+" "") (format-memory (math/abs avg-delta)))
    (printf "  Scope:    %d categories, %d suites, %d tests"
            category-count suite-count test-count)))

#
# Configuration display
#

(defn print-config
  ``Print the runner configuration at startup.
   Shows all config values with their sources.
   
   config - The resolved config table
   defaults - Table of default values (to show what was defaulted vs set)``
  [config defaults]
  (print "")
  (print "Configuration:")
  (print (string/repeat "-" 40))

  # Define all known config keys in a logical order with display names
  (def config-keys
    [[:verbosity "Verbosity" 0]
     [:display "Display mode" :pretty]
     [:parallel "Parallel" nil]
     [:timeout "Timeout" nil]
     [:memory "Memory tracking" false]
     [:filter "Filter" nil]
     [:filters "Parsed filters" nil]
     [:scratch-dir "Scratch dir" nil]
     [:category-filter "Category filter" nil]
     [:suite-filter "Suite filter" nil]
     [:test-filter "Test filter" nil]
     [:matrix-filter "Matrix filter" nil]
     [:matrix-sample "Matrix sample" nil]
     [:ensured-only "Ensured only" false]
     [:dry-run "Dry run" false]
     [:json-output "JSON output" nil]
     [:output-dir "Output dir" nil]
     [:wrapper "Wrapper" nil]
     [:show-forms "Show forms" false]])

  (each [key display-name default] config-keys
    (def val (config key))
    (def show-val (if (nil? val) default val))
    (def is-default (or (nil? val) (= val default)))

    # Format value for display
    (def val-str
      (cond
        (nil? show-val) "(not set)"
        (= show-val true) "enabled"
        (= show-val false) "disabled"
        (table? show-val) (string/format "%j" show-val)
        (struct? show-val) (string/format "%j" show-val)
        (indexed? show-val) (string/join (map |(string/format "%j" $) show-val) ", ")
        (keyword? show-val) (string show-val)
        (string/format "%j" show-val)))

    (def default-marker (if is-default " (default)" ""))
    (printf "  %-16s: %s%s" display-name val-str default-marker))

  (print (string/repeat "-" 40))
  (print ""))

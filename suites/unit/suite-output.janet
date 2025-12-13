# Self-test: Output module
# Tests display groups and verbosity configuration

(import ../../assay :prefix "")
(import ../../assay/output :prefix "output/")

(def-suite :name "Output Tests"

  # Test verbosity setting
  (def-test "set-verbosity updates level"
    (output/set-verbosity 3)
    (def level (output/get-verbosity))
    (assert (= level 3) "verbosity should be 3")
    # Reset to default
    (output/set-verbosity 0))

  # Test display group configuration
  (def-test "display groups have defaults"
    (def groups (output/get-display-groups))
    (assert (table? groups) "should return table of groups")
    (assert (groups :suites) "should have suites group")
    (assert (groups :summary) "should have summary group"))

  # Test show flag parsing
  (def-test "apply-show-flags sets group levels"
    (output/apply-show-flags ["suites:3" "combos:5"])
    (def groups (output/get-display-groups))
    (assert (= (groups :suites) 3) "suites should be 3")
    (assert (= (groups :combos) 5) "combos should be 5")
    # Reset
    (output/reset-group-levels)
    (output/set-verbosity 0))

  # Test should-display logic
  (def-test "should-display respects verbosity"
    :type :matrix
    :matrix {:verbosity [0 1 2 3]}
    (output/set-verbosity verbosity)
    (def show-summary (output/should-display :summary 0))
    (assert show-summary "summary at level 0 always shows")
    # Reset
    (output/set-verbosity 0))

  # Test duration formatting
  (def-test "format-duration handles ranges"
    :type :matrix
    :matrix {:duration [0.000001 0.001 1.5]}
    (def formatted (output/format-duration duration))
    (assert (string? formatted) "should return string")
    (assert (> (length formatted) 0) "should not be empty"))

  # Test status symbols
  (def-test "status-symbol returns correct symbols"
    (assert (= (output/status-symbol :pass) "✓") "pass should be checkmark")
    (assert (= (output/status-symbol :fail) "✗") "fail should be x")
    (assert (= (output/status-symbol :skip) "○") "skip should be circle"))

  # Test memory formatting
  (def-test "format-memory handles ranges"
    :type :matrix
    :matrix {:bytes [100 2048 1048576]}
    (def formatted (output/format-memory bytes))
    (assert (string? formatted) "should return string")
    (assert (> (length formatted) 0) "should not be empty"))

  # Test matrix summary display respects verbosity
  (def-test "matrix-summary display group"
    :type :matrix
    :matrix {:verbosity [0 1 2 3 4 5]}
    (output/set-verbosity verbosity)
    (def groups (output/get-display-groups))
    (def matrix-level (or (groups :matrix-summary) 2))
    (def should-show (output/should-display :matrix-summary matrix-level))
    # At verbosity >= 2, matrix-summary should show (default level is 2)
    (assert (= should-show (>= verbosity 2))
            (string "at verbosity " verbosity " matrix-summary should "
                    (if (>= verbosity 2) "show" "not show")))
    (output/set-verbosity 0))

  # Test combos display group at high verbosity
  (def-test "combos display at verbosity 5"
    (output/set-verbosity 5)
    (def groups (output/get-display-groups))
    (def combos-level (or (groups :combos) 5))
    (def should-show (output/should-display :combos combos-level))
    (assert should-show "combos should display at verbosity 5")
    (output/set-verbosity 0))

  # Test display mode switching
  (def-test "display-mode affects output"
    (output/set-display-mode :plain)
    (assert (= (output/status-symbol :pass) "PASS") "plain mode pass symbol")
    (output/set-display-mode :pretty)
    (assert (= (output/status-symbol :pass) "✓") "pretty mode pass symbol")))

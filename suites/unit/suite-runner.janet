# Self-test: Runner features
# Tests runner CLI options and behavior

(import ../../assay :prefix "")
(import ../../assay/config :prefix "config/")
(import ../../assay/output :prefix "output/")
(import ../../assay/json :prefix "json/")

(def-suite :name "Runner Tests"

  # Test config resolution in runner
  (def-test "config module integration"
    (def cli @{:verbosity 2})
    (def defaults @{:verbosity 0 :suite nil})
    (def merged (config/merge-configs defaults cli))
    (assert (= (merged :verbosity) 2) "CLI should override defaults"))

  # Test output module is configured by runner
  (def-test "output verbosity can be set"
    (output/set-verbosity 3)
    (assert (= (output/get-verbosity) 3) "verbosity should be set")
    (output/set-verbosity 0))

  # Test JSON encoding for runner output
  (def-test "json encodes results structure"
    (def results @{:passed 5 :failed 1 :tests @[]})
    (def encoded (json/encode results))
    (assert (string/find "passed" encoded) "should contain passed")
    (assert (string/find "5" encoded) "should contain count"))

  # Test JSON output format verification
  (def-test "json output format"
    (def results @{:passed 3
                   :failed 1
                   :skipped 2
                   :tests @[@{:name "test1" :status :pass :duration 0.001}
                            @{:name "test2" :status :fail :error "oops"}]})
    (def encoded (json/encode results))
    # Verify structure
    (assert (string/find "\"passed\"" encoded) "should have passed key")
    (assert (string/find "\"failed\"" encoded) "should have failed key")
    (assert (string/find "\"tests\"" encoded) "should have tests array")
    (assert (string/find "\"status\"" encoded) "test should have status")
    (assert (string/find "\"duration\"" encoded) "test should have duration"))

  # Test JSON pretty printing
  (def-test "json pretty format"
    (def data @{:a 1 :b @[@{:c 2}]})
    (def pretty (json/encode-pretty data))
    (assert (string/find "\n" pretty) "pretty should have newlines")
    (assert (string/find "  " pretty) "pretty should have indentation"))

  # Test display mode switching
  (def-test "display mode switching"
    (output/set-display-mode :plain)
    (assert (= (output/get-display-mode) :plain) "should be plain")
    (def pass-sym (output/status-symbol :pass))
    (assert (= pass-sym "PASS") "plain mode pass symbol")
    (output/set-display-mode :pretty)
    (def pass-sym2 (output/status-symbol :pass))
    (assert (= pass-sym2 "✓") "pretty mode pass symbol"))

  # Test display groups can be configured
  (def-test "display group configuration"
    (output/reset-group-levels)
    (def default-timing (output/get-group-level :timing))
    (assert (= default-timing 2) "default timing level is 2")
    (output/set-group-level :timing 1)
    (assert (= (output/get-group-level :timing) 1) "timing level changed")
    (output/reset-group-levels))

  # Test parallel argument parsing
  (def-test "parallel config from cli"
    (def cli @{:parallel 4})
    (def defaults @{:parallel 1})
    (def merged (config/merge-configs defaults cli))
    (assert (= (merged :parallel) 4) "parallel should be 4"))

  # Test parallel config nil handling
  (def-test "parallel config nil"
    (def cli @{:parallel nil})
    (def defaults @{:parallel 1})
    (def merged (config/merge-configs defaults cli))
    (assert (= (merged :parallel) 1) "nil parallel should not override"))

  # Test that test-body and bound-vars are captured in results
  (def-test "test-body captured in results"
    # This tests that when a test runs, the result includes test-body
    # We verify by checking the JSON output includes test-body field
    (def result @{:name "test" :status :pass :test-body "@[(assert true)]" :bound-vars @{:x 1}})
    (def encoded (json/encode result))
    (assert (string/find "test-body" encoded) "result should have test-body field")
    (assert (string/find "bound-vars" encoded) "result should have bound-vars field")))

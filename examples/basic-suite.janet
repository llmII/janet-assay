# Example: Basic test suite
# Demonstrates simple def-suite and def-test usage

(import ../assay :prefix "")

(def-suite :name "Basic Example"

  # Simple test - just assertions
  (def-test "addition"
    (assert (= 4 (+ 2 2)) "basic math"))

  # Another simple test
  (def-test "string operations"
    (assert (= "hello world" (string "hello" " " "world"))))

  # Test with multiple assertions
  (def-test "array operations"
    (def arr @[1 2 3])
    (assert (= 3 (length arr)))
    (array/push arr 4)
    (assert (= 4 (length arr)))
    (assert (= 4 (last arr))))

  # Expected failure - test is EXPECTED to error/fail
  # Useful for negative testing (ensuring invalid input is rejected)
  (def-test "expected to fail"
    :expected-fail "this test intentionally errors"
    (error "this error is expected"))

  # Skip a test entirely with a reason
  (def-test "skipped test"
    :skip-reason "feature not implemented yet"
    (assert false "this won't run"))

  # Test with timeout
  (def-test "quick test with timeout"
    :timeout 5 # 5 second timeout
    (ev/sleep 0.01)
    (assert true))

  # Test using scratch directory
  # scratch-dir is a LOCAL function bound by the macro
  (def-test "uses scratch directory"
    (def dir (scratch-dir))
    (assert (string? dir) "scratch-dir returns a path")))

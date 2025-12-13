# Self-test: Core functionality
# Tests the def-suite and def-test macros

(import ../../assay :prefix "")

(def-suite :name "Core Tests"

  # Simple test that passes
  (def-test "simple pass"
    (assert (= (+ 2 2) 4)))

  # Simple test with multiple assertions
  (def-test "multiple assertions"
    (assert (= 1 1))
    (assert (not= 1 2))
    (assert (< 1 2)))

  # Test that fails (to verify failure handling)
  # Uncomment to test failure reporting:
  # (def-test "intentional failure"
  #   (assert false "this should fail"))

  # Test with matrix - generates combinations
  (def-test "matrix test"
    :type :matrix
    :matrix {:a [1 2] :b [3 4]}
    (assert (number? a) "a should be number")
    (assert (number? b) "b should be number")
    (assert (< a b) "a should be less than b"))

  # Test with skip case
  (def-test "matrix with skip"
    :type :matrix
    :matrix {:x [1 2 3]}
    :skip-cases [{:x 2} "testing skip functionality"]
    (assert (not= x 2) "x should not be 2"))

  # Test with expected failure
  (def-test "expected failure"
    :type :matrix
    :matrix {:n [1 2]}
    :fail-cases [{:n 2} "n=2 should fail"]
    (assert (= n 1) "n should be 1"))

  # Test with harness
  (def-test "harness test"
    :harness [:val {:setup (fn [cfg ctx] 42)
                    :close (fn [v] nil)}]
    (assert (= val 42) "harness value should be 42"))

  # Test harness with multiple values
  (def-test "harness chain"
    :harness [:first {:setup (fn [cfg ctx] 10)
                      :close nil}
              :second {:setup (fn [cfg ctx] (+ (ctx 0) 5))
                       :close nil}]
    (assert (= first 10) "first should be 10")
    (assert (= second 15) "second should be 15"))

  # Nested def-test - inner inherits outer's matrix vars
  (def-test "nested matrix"
    :type :matrix
    :matrix {:outer [10 20]}

    (def-test "inner"
      :type :matrix
      :matrix {:inner [1 2]}
      # Body sees both outer and inner
      (assert (> outer inner) "outer should be greater than inner")))

  # Deeply nested (3 levels)
  (def-test "level1"
    :type :matrix
    :matrix {:a [1]}

    (def-test "level2"
      :type :matrix
      :matrix {:b [2]}

      (def-test "level3"
        :type :matrix
        :matrix {:c [3]}
        # All three vars visible
        (assert (= (+ a b c) 6) "a + b + c should equal 6"))))

  # Matrix mutation detection test (expected to fail due to mutation)
  # Note: This intentionally mutates a combo value which should be detected
  # Uncomment to test mutation detection:
  # (def-test "mutation test"
  #   :type :matrix
  #   :matrix {:arr [@[1 2 3]]}
  #   (array/push arr 4))  # This mutates the combo value!

  # Skipped test
  (def-test "skipped test"
    :skip-reason "demonstrating skip functionality"
    (assert false "should not run"))

  # Test with ensured-cases
  (def-test "ensured cases test"
    :type :matrix
    :matrix {:val [1 2 3 4 5]}
    :ensured-cases [{:val 1} {:val 5}]
    (assert (>= val 1))
    (assert (<= val 5)))

  # Test with timeout (short - should pass)
  (def-test "timeout passes"
    :timeout 5
    (ev/sleep 0.01)
    (assert true))

  # Test with timeout that times out (expected failure)
  (def-test "timeout expires"
    :timeout 0.1
    :expected-fail "test should time out"
    # This will time out because we sleep longer than the timeout
    (ev/sleep 1)
    (assert true))

  # Test with dedup-groups
  # {:a 1 :b 2} and {:a 2 :b 1} are considered duplicates when dedup-groups is [[:a :b]]
  (def-test "dedup groups test"
    :type :matrix
    :matrix {:a [1 2] :b [1 2]}
    :dedup-groups [[:a :b]]
    # Without dedup: {a:1,b:1}, {a:1,b:2}, {a:2,b:1}, {a:2,b:2} = 4 combos
    # With dedup: {a:1,b:1}, {a:1,b:2}, {a:2,b:2} = 3 combos ({a:2,b:1} removed as dup of {a:1,b:2})
    (assert (<= a 2))
    (assert (<= b 2)))

  # Test :parallel option is parsed (verification only - not enforced yet)
  (def-test "parallel option parsed"
    :type :matrix
    :matrix {:x [1]}
    :parallel {:fiber 10 :thread 2 :subprocess 1}
    # :parallel is parsed and stored but not enforced during execution yet
    (assert (= x 1)))

  # Test IO blocking in simple tests - print should fail
  (def-test "io-blocking-simple"
    (var print-failed false)
    (try
      (print "this should fail")
      ([err]
        (set print-failed true)
        # Error message varies - just confirm print doesn't work
        (assert (string/find "cannot print" (string err))
                "error should mention print failure")))
    (assert print-failed "print should be blocked in tests"))

  # Test IO blocking in matrix tests - print should fail
  (def-test "io-blocking-matrix"
    :type :matrix
    :matrix {:n [1]}
    (var print-failed false)
    (try
      (print "matrix test trying to print")
      ([err]
        (set print-failed true)))
    (assert print-failed "print should be blocked in matrix tests"))

  # Test log-message in simple test
  (def-test "log-message simple test"
    (log-message 3 "test log from simple test")
    (log-message 5 "verbose log message")
    (assert true "log-message should work in simple tests"))

  # Test report-data in simple test
  (def-test "report-data simple test"
    (report-data :custom-metric 42)
    (report-data :another-value "hello")
    (assert true "report-data should work in simple tests"))

  # Test log-message in matrix test
  (def-test "log-message matrix test"
    :type :matrix
    :matrix {:val [1 2]}
    (log-message 4 (string "processing val=" val))
    (assert (number? val)))

  # Test report-data in matrix test
  (def-test "report-data matrix test"
    :type :matrix
    :matrix {:x [10 20]}
    (report-data :computed (* x 2))
    (assert (number? x))))

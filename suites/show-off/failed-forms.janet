# Show-off tests for failed-form display
#
# These tests intentionally fail using (error ...) to demonstrate
# that the entire test body is captured and displayed with --show-forms.
# These tests do NOT use assert - they use (error ...) directly.
#
# Run with: janet test/runner.janet -c show-off --show-forms

(import ../../assay :prefix "")

(def-suite :name "Failed Form Display Tests"

  # Simple single-line test body that errors
  (def-test "single-line error"
    :fail-cases [{}]
    (error "intentional failure for show-forms demo"))

  # Multi-line test body that errors
  (def-test "multi-line error"
    :fail-cases [{}]
    (def x 10)
    (def y 20)
    (def sum (+ x y))
    (when (= sum 30)
      (error "sum was 30 as expected, but we error anyway for demo")))

  # Test body with local bindings that errors
  (def-test "error with local bindings"
    :fail-cases [{}]
    (let [a 1
          b 2
          c (+ a b)]
      (def result (* c c))
      (error (string "computed result: " result))))

  # Matrix test with error - shows bound variables
  (def-test "matrix error shows bound vars"
    :type :matrix
    :matrix {:val [1 2 3]}
    :fail-cases [{:val 1} {:val 2} {:val 3}]
    (def doubled (* val 2))
    (def tripled (* val 3))
    (error (string "val=" val " doubled=" doubled " tripled=" tripled)))

  # Longer test body with multiple statements
  (def-test "complex test body error"
    :fail-cases [{}]
    (def items @[1 2 3 4 5])
    (def doubled (map |(* $ 2) items))
    (def sum (reduce + 0 doubled))
    (def avg (/ sum (length doubled)))
    (def result @{:items items
                  :doubled doubled
                  :sum sum
                  :avg avg})
    (error (string/format "computed result: %j" result))))

# Example: Matrix test suite
# Demonstrates matrix testing features

(import ../assay :prefix "")

(def-suite :name "Matrix Example"

  # Basic matrix test - iterates over all combinations
  (def-test "number pairs"
    :type :matrix
    :matrix {:a [1 2 3]
             :b [10 20]}
    # a and b are bound directly - no need to extract from combo
    (assert (> (+ a b) 10) "sum should be > 10"))

  # Matrix with skip-cases
  (def-test "division"
    :type :matrix
    :matrix {:numerator [10 20 30]
             :divisor [1 2 5 0]}
    :skip-cases [{:divisor 0} "cannot divide by zero"]
    (assert (= 0 (% numerator divisor)) "evenly divisible"))

  # Matrix with expected failures (fail-cases)
  # Any combo where y > x will fail
  (def-test "subtraction edge cases"
    :type :matrix
    :matrix {:x [5 10]
             :y [3 7 15]}
    :fail-cases [{:x 5 :y 7}
                 {:x 5 :y 15}
                 {:x 10 :y 15}]
    (assert (>= (- x y) 0) "result should be non-negative"))

  # Matrix with harness (setup/teardown)
  (def-test "with temporary resource"
    :type :matrix
    :matrix {:size [10 100]}
    :harness [:buffer {:setup (fn [cfg ctx] (buffer/new (cfg :size)))
                       :close (fn [buf] (buffer/clear buf))}]
    # buffer is bound from harness
    (assert (= 0 (length buffer)) "buffer starts empty")
    (buffer/push buffer "test")
    (assert (> (length buffer) 0) "buffer has content"))

  # Matrix with ensured cases (always run, even when sampling)
  (def-test "sampling with ensured"
    :type :matrix
    :matrix {:value [1 2 3 4 5 6 7 8 9 10]}
    :ensured-cases [{:value 1} {:value 10}]
    (assert (and (>= value 1) (<= value 10))))

  # Matrix with dedup-groups (eliminate symmetric duplicates)
  (def-test "symmetric operation"
    :type :matrix
    :matrix {:x [1 2 3]
             :y [1 2 3]}
    :dedup-groups [[:x :y]] # x=1,y=2 is same as x=2,y=1
    (assert (= (+ x y) (+ y x)) "addition is commutative"))

  # Matrix with timeout
  (def-test "matrix with timeout"
    :type :matrix
    :matrix {:delay [0.001 0.002]}
    :timeout 5
    (ev/sleep delay)
    (assert true))

  # Nested test - outer matrix with inner test
  # Inner test inherits outer's matrix bindings
  (def-test "outer matrix"
    :type :matrix
    :matrix {:level [:high :low]}

    (def-test "inner test"
      :type :matrix
      :matrix {:mode [:fast :slow]}
      # Both 'level' and 'mode' are available here
      (assert (keyword? level))
      (assert (keyword? mode))))

  # Skip-cases can use a function for dynamic skip decisions
  (def-test "dynamic skip"
    :type :matrix
    :matrix {:os [:linux :macos :windows]
             :arch [:x64 :arm64]}
    :skip-cases [(fn [combo]
                   (and (= (combo :os) :windows)
                        (= (combo :arch) :arm64)))
                 "Windows ARM64 not supported"]
    (assert true)))

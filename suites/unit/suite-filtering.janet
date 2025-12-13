# Self-test: Filtering features
# Tests test filtering, matrix filtering, sampling

(import ../../assay :prefix "")
(import ../../assay/core :as core)

(def-suite :name "Filtering Tests"

  # Test that sample-combinations works
  (def-test "sample-combinations basic"
    (def combos (core/generate-combinations {:a [1 2 3 4 5] :b [:x :y]}))
    (assert (= 10 (length combos)) "should have 10 combos")
    (def sampled (core/sample-combinations combos 3))
    (assert (= 3 (length sampled)) "should sample 3 combos"))

  # Test sample with ensured cases
  (def-test "sample-combinations with ensured"
    (def combos (core/generate-combinations {:a [1 2 3 4 5] :b [:x :y]}))
    (def ensured @[{:a 1 :b :x} {:a 5 :b :y}])
    (def sampled (core/sample-combinations combos 3 ensured))
    (assert (>= (length sampled) 2) "should include at least ensured combos")
    # Check ensured combos are present
    (def has-ensured-1 (some |(and (= ($ :a) 1) (= ($ :b) :x)) sampled))
    (def has-ensured-2 (some |(and (= ($ :a) 5) (= ($ :b) :y)) sampled))
    (assert has-ensured-1 "should include first ensured combo")
    (assert has-ensured-2 "should include second ensured combo"))

  # Test combo-matches-case?
  (def-test "combo-matches-case"
    (def combo {:a 1 :b :x :c "test"})
    (assert (core/combo-matches-case? combo {:a 1}) "single key match")
    (assert (core/combo-matches-case? combo {:a 1 :b :x}) "multi key match")
    (assert (not (core/combo-matches-case? combo {:a 2})) "single key no match")
    (assert (not (core/combo-matches-case? combo {:a 1 :b :y})) "partial no match"))

  # Test generate-combinations
  (def-test "generate-combinations"
    (def combos (core/generate-combinations {:a [1 2] :b [:x :y]}))
    (assert (= 4 (length combos)) "2x2 = 4 combos")
    (def combo-set (map |(string/format "%j" $) combos))
    (assert (some |(string/find "1" $) combo-set) "has a=1")
    (assert (some |(string/find "2" $) combo-set) "has a=2")
    (assert (some |(string/find ":x" $) combo-set) "has b=:x")
    (assert (some |(string/find ":y" $) combo-set) "has b=:y"))

  # Test empty matrix
  (def-test "generate-combinations empty"
    (def combos (core/generate-combinations {}))
    (assert (= 1 (length combos)) "empty matrix gives 1 combo")
    (assert (empty? (first combos)) "combo is empty table"))

  # Test dedup-combinations
  (def-test "dedup-combinations"
    (def combos (core/generate-combinations {:a [1 2] :b [1 2]}))
    (assert (= 4 (length combos)) "4 combos before dedup")
    (def deduped (core/dedup-combinations combos [[:a :b]]))
    # a=1,b=2 and a=2,b=1 are dups when [:a :b] is a dedup group
    (assert (= 3 (length deduped)) "3 combos after dedup"))

  # Test should-skip-combo?
  (def-test "should-skip-combo"
    (def combo {:x 1 :y 2})
    (def skip-cases @[{:x 1} {:y 3}])
    (assert (core/should-skip-combo? combo skip-cases) "should skip")
    (def combo2 {:x 2 :y 2})
    (assert (not (core/should-skip-combo? combo2 skip-cases)) "should not skip"))

  # Test is-expected-fail?
  (def-test "is-expected-fail"
    (def combo {:n 2})
    (def fail-cases @[{:n 2}])
    (assert (core/is-expected-fail? combo fail-cases) "should be expected fail")
    (def combo2 {:n 1})
    (assert (not (core/is-expected-fail? combo2 fail-cases)) "should not be expected fail"))

  # Test harness setup/teardown
  (def-test "harness setup"
    (def harness [:val {:setup (fn [cfg ctx] 42) :close nil}])
    (def result (core/run-harness-setup harness {}))
    (assert (= ((result :values) 0) 42) "harness value should be bound"))

  # Test harness chain
  (def-test "harness chain setup"
    (def harness [:first {:setup (fn [cfg ctx] 10) :close nil}
                  :second {:setup (fn [cfg ctx] (+ (ctx 0) 5)) :close nil}])
    (def result (core/run-harness-setup harness {}))
    (assert (= ((result :values) 0) 10) "first value")
    (assert (= ((result :values) 1) 15) "second value uses first"))

  # Test per-matrix sample parsing
  (def-test "parse-matrix-sample global"
    (def parsed (core/parse-matrix-sample "5"))
    (assert (= (parsed :global) 5) "global sample size"))

  (def-test "parse-matrix-sample per-matrix"
    (def parsed (core/parse-matrix-sample "TestA:10,TestB:20"))
    (assert (nil? (parsed :global)) "no global")
    (assert (= ((parsed :per-matrix) "TestA") 10) "TestA = 10")
    (assert (= ((parsed :per-matrix) "TestB") 20) "TestB = 20"))

  (def-test "parse-matrix-sample nil"
    (def parsed (core/parse-matrix-sample nil))
    (assert (nil? parsed) "nil input returns nil"))

  # Test harness setup error tracking
  (def-test "harness setup error"
    (def harness [:val {:setup (fn [cfg ctx] (error "setup failed")) :close nil}])
    (def result (core/run-harness-setup harness {}))
    (assert (result :error) "should have error")
    (assert (= (result :error-source) :setup-error) "error source should be setup"))

  # Test harness teardown error tracking
  (def-test "harness teardown error"
    (def harness [:val {:setup (fn [cfg ctx] 42)
                        :close (fn [v] (error "teardown failed"))}])
    (def setup-result (core/run-harness-setup harness {}))
    (def teardown-result (core/run-harness-teardown harness (setup-result :values)))
    (assert (teardown-result :error) "should have teardown error")
    (assert (= (teardown-result :error-source) :teardown-error) "error source should be teardown")))

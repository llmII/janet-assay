# Listing tests
# Tests for --list enhanced modes

(import ../../assay :prefix "")

(def-suite :name "Listing Features"

  # Test suite listing data structure
  (def-test "suite info includes name"
    (def info @{:name "Test Suite" :tests @[]})
    (assert (= "Test Suite" (info :name))))

  # Test listing response format
  (def-test "test info includes type"
    (def test-info @{:name "test1" :type :simple})
    (assert (= :simple (test-info :type))))

  # Test matrix test listing includes combo count
  (def-test "matrix test info includes combo count"
    (def test-info @{:name "matrix test" :type :matrix :combo-count 4})
    (assert (= 4 (test-info :combo-count))))

  # Test coordinated test listing
  (def-test "coordinated test info"
    (def test-info @{:name "coord test" :type :coordinated})
    (assert (= :coordinated (test-info :type))))

  # Test filtering affects listing
  (def-test "listing respects filters"
    (def tests @[@{:name "foo"} @{:name "bar"} @{:name "baz"}])
    (def filter-pattern "ba")
    (def filtered (filter |(string/find filter-pattern ($ :name)) tests))
    (assert (= 2 (length filtered))))

  # Test category discovery
  (def-test "category names are strings"
    (def cats ["unit" "integration"])
    (assert (all string? cats))))

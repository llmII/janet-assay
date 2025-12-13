# Self-test: Config module
# Tests BEJ encoding/decoding and config resolution

(import ../../assay :prefix "")
(import ../../assay/config :prefix "config/")

(def-suite :name "Config Tests"

  # BEJ encoding/decoding
  (def-test "bej encode/decode"
    (def original {:verbosity 2 :suite "test"})
    (def encoded (config/encode-bej original))
    (def decoded (config/decode-bej encoded))
    (assert (= (decoded :verbosity) 2) "verbosity should be 2")
    (assert (= (decoded :suite) "test") "suite should be test"))

  # BEJ with special characters
  (def-test "bej with special chars"
    (def original {:msg "hello\nworld" :path "/test/path"})
    (def encoded (config/encode-bej original))
    (def decoded (config/decode-bej encoded))
    (assert (= (decoded :msg) "hello\nworld") "newline should survive")
    (assert (= (decoded :path) "/test/path") "path should survive"))

  # Config merging
  (def-test "config merge priority"
    (def defaults {:verbosity 0 :suite nil})
    (def env {:verbosity 1})
    (def cli {:verbosity 2})
    (def merged (config/merge-configs defaults env cli))
    (assert (= (merged :verbosity) 2) "CLI should override env"))

  # Config merge nil handling
  (def-test "config merge nil"
    (def base {:verbosity 1 :suite "test"})
    (def override {:verbosity nil :suite "other"})
    (def merged (config/merge-configs base override))
    (assert (= (merged :verbosity) 1) "nil should not override")
    (assert (= (merged :suite) "other") "non-nil should override"))

  # Extract BEJ from path
  (def-test "extract bej from path"
    (def bej (config/encode-bej {:verbosity 3}))
    (def path (string "runner.BEJ." bej))
    (def extracted (config/extract-bej-from-path path))
    (assert (= (extracted :verbosity) 3) "should extract verbosity"))

  # Extract BEJ from path with suffix
  (def-test "extract bej with suffix"
    (def bej (config/encode-bej {:suite "test"}))
    (def path (string "runner.BEJ." bej ".janet"))
    (def extracted (config/extract-bej-from-path path))
    (assert (= (extracted :suite) "test") "should extract suite"))

  # Unified filter parsing tests - uses new filter array API
  # parse-unified-filter returns array of filter objects with :suite, :category, :test, :matrix, :negate
  (def-test "unified filter - single suite"
    (def result (config/parse-unified-filter "suite:TestSuite"))
    (assert (= (length result) 1) "should return one filter")
    (assert (= ((result 0) :suite) "TestSuite") "should parse single suite"))

  (def-test "unified filter - multiple suites"
    (def result (config/parse-unified-filter "suites:Suite1,Suite2,Suite3"))
    (assert (= (length result) 1) "should return one filter")
    # Old syntax stores comma-separated list as-is
    (assert (string/find "Suite1,Suite2,Suite3" ((result 0) :suite)) "should store suites as comma-separated"))

  (def-test "unified filter - category"
    (def result (config/parse-unified-filter "category:unit"))
    (assert (= (length result) 1) "should return one filter")
    (assert (= ((result 0) :category) "unit") "should parse category"))

  (def-test "unified filter - test"
    (def result (config/parse-unified-filter "test:echo"))
    (assert (= (length result) 1) "should return one filter")
    (assert (= ((result 0) :test) "echo") "should parse test"))

  (def-test "unified filter - matrix"
    # Note: standalone "matrix:key=val" uses old syntax parser which stores as matrix param
    (def result (config/parse-unified-filter "matrix:key=val"))
    (assert (= (length result) 1) "should return one filter")
    (when (> (length result) 0)
      (def filter (result 0))
      (assert (filter :matrix) "should have matrix filter")
      (assert (= (get ((filter :matrix) :key) 0) "val") "should have key in matrix")))

  (def-test "unified filter - combined"
    (def result (config/parse-unified-filter "suite:MySuite::category:unit::test:echo::matrix:type=tcp"))
    (assert (= (length result) 1) "should return one filter")
    (def filter (result 0))
    (assert (= (filter :suite) "MySuite") "should parse suite")
    (assert (= (filter :category) "unit") "should parse category")
    (assert (= (filter :test) "echo") "should parse test")
    (assert (get (filter :matrix) :type) "should have type in matrix"))

  (def-test "unified filter - empty"
    (def result (config/parse-unified-filter ""))
    (assert (empty? result) "empty string should return empty array"))

  (def-test "unified filter - nil"
    (def result (config/parse-unified-filter nil))
    (assert (empty? result) "nil should return empty array")))

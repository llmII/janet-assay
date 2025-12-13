# Self-test: JDN module
# Tests JDN encoding/decoding (Janet Data Notation)

(import ../../assay :prefix "")
(import ../../assay/jdn :prefix "jdn/")

(def-suite :name "JDN Tests"

  # Basic types
  (def-test "encode/decode numbers"
    (def vals [0 1 -1 3.14 -2.5])
    (each v vals
      (assert (= v (jdn/decode (jdn/encode v)))
              (string "number " v " should round-trip"))))

  (def-test "encode/decode strings"
    (def vals ["" "hello" "with spaces" "with\nnewline" "with\ttab"])
    (each v vals
      (assert (= v (jdn/decode (jdn/encode v)))
              (string "string should round-trip"))))

  (def-test "encode/decode booleans"
    (assert (= true (jdn/decode (jdn/encode true))))
    (assert (= false (jdn/decode (jdn/encode false)))))

  (def-test "encode/decode nil"
    (assert (nil? (jdn/decode (jdn/encode nil)))))

  (def-test "encode/decode keywords"
    (def vals [:foo :bar :with-dash :123])
    (each v vals
      (assert (= v (jdn/decode (jdn/encode v)))
              (string "keyword " v " should round-trip"))))

  (def-test "encode/decode symbols"
    (def vals ['foo 'bar 'with-dash])
    (each v vals
      (assert (= v (jdn/decode (jdn/encode v)))
              (string "symbol " v " should round-trip"))))

  # Collections
  (def-test "encode/decode arrays"
    (def vals [[] [1] [1 2 3] ["a" "b"] [1 "two" :three]])
    (each v vals
      (def result (jdn/decode (jdn/encode v)))
      (assert (= (length v) (length result)) "array length should match")
      (for i 0 (length v)
        (assert (= (v i) (result i)) "array elements should match"))))

  (def-test "encode/decode tables"
    (def t @{:a 1 :b 2 :c "three"})
    (def result (jdn/decode (jdn/encode t)))
    (assert (= (t :a) (result :a)) "table :a should match")
    (assert (= (t :b) (result :b)) "table :b should match")
    (assert (= (t :c) (result :c)) "table :c should match"))

  (def-test "encode/decode nested structures"
    (def nested @{:arr [1 2 3]
                  :obj @{:inner "value"}
                  :mixed [1 @{:x 2} "three"]})
    (def result (jdn/decode (jdn/encode nested)))
    (assert (= ((nested :arr) 1) ((result :arr) 1)) "nested array should match")
    (assert (= ((nested :obj) :inner) ((result :obj) :inner)) "nested obj should match"))

  # Special characters
  (def-test "encode strings with escapes"
    (def s "line1\nline2\ttab\"quote\\backslash")
    (def encoded (jdn/encode s))
    (def decoded (jdn/decode encoded))
    (assert (= s decoded) "string with escapes should round-trip")))

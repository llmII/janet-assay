# Self-test: JSON module
# Tests JSON encoding for external tool compatibility

(import ../../assay :prefix "")
(import ../../assay/json :prefix "json/")

(def-suite :name "JSON Tests"

  # Basic types
  (def-test "encode null"
    (assert (= "null" (json/encode nil))))

  (def-test "encode booleans"
    (assert (= "true" (json/encode true)))
    (assert (= "false" (json/encode false))))

  (def-test "encode numbers"
    (assert (= "42" (json/encode 42)))
    (def encoded-float (json/encode 3.14))
    (assert (string/has-prefix? "3.14" encoded-float) "float should start with 3.14")
    (assert (= "-1" (json/encode -1))))

  (def-test "encode strings"
    (assert (= "\"hello\"" (json/encode "hello")))
    (assert (= "\"\"" (json/encode ""))))

  (def-test "encode strings with escapes"
    # spork/json uses \uXXXX for control chars, both forms are valid JSON
    (def encoded (json/encode "line1\nline2"))
    (assert (or (string/find "\\n" encoded)
                (string/find "\\u000A" encoded))
            "should contain escaped newline")
    (def encoded2 (json/encode "tab\there"))
    (assert (or (string/find "\\t" encoded2)
                (string/find "\\u0009" encoded2))
            "should contain escaped tab")
    (def encoded3 (json/encode "quote\"here"))
    (assert (string/find "\\\"" encoded3) "should contain escaped quote"))

  (def-test "encode keywords"
    (def encoded (json/encode :foo))
    (assert (= "\"foo\"" encoded) "keywords should encode as strings"))

  # Arrays
  (def-test "encode empty array"
    (assert (= "[]" (json/encode []))))

  (def-test "encode array"
    (def encoded (json/encode [1 2 3]))
    (assert (= "[1,2,3]" encoded)))

  (def-test "encode mixed array"
    (def encoded (json/encode [1 "two" true nil]))
    (assert (string/find "1" encoded))
    (assert (string/find "\"two\"" encoded))
    (assert (string/find "true" encoded))
    (assert (string/find "null" encoded)))

  # Objects
  (def-test "encode empty object"
    (assert (= "{}" (json/encode @{}))))

  (def-test "encode object"
    (def encoded (json/encode @{:a 1}))
    (assert (string/find "\"a\"" encoded) "key should be quoted")
    (assert (string/find ":1" encoded) "should have colon separator"))

  # Nested
  (def-test "encode nested structure"
    (def data @{:items [1 2 3] :nested @{:inner true}})
    (def encoded (json/encode data))
    (assert (string/find "items" encoded))
    (assert (string/find "[1,2,3]" encoded))
    (assert (string/find "nested" encoded))
    (assert (string/find "inner" encoded)))

  # Pretty printing
  (def-test "encode-pretty adds newlines"
    (def data @{:a 1})
    (def pretty (json/encode-pretty data))
    (assert (string/find "\n" pretty) "pretty output should have newlines"))

  (def-test "encode-pretty indents"
    (def data @{:outer @{:inner 1}})
    (def pretty (json/encode-pretty data))
    (assert (string/find "  " pretty) "pretty output should have indentation")))

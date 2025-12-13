# JSON module - JSON encoding for output files
#
# Thin wrapper around spork/json for external tool compatibility.

(import spork/json :as spork-json)

(defn encode
  "Encode a Janet value as JSON string."
  [value]
  (string (spork-json/encode value)))

(defn encode-pretty
  "Encode a Janet value as formatted JSON string."
  [value]
  (string (spork-json/encode value "  " "\n")))

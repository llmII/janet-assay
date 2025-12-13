# Self-test: Wire module
# Tests IPC wire protocol for subprocess communication

(import ../../assay :prefix "")
(import ../../assay/wire :prefix "wire/")

(def-suite :name "Wire Tests"

  # Test connect function exists
  (def-test "connect is a function"
    (assert (function? wire/connect) "wire/connect should be a function"))

  # Test channel wire
  (def-test "channel wire send/recv"
    (def ch (ev/chan 1))
    (def w (wire/connect :channel ch))
    (:send w {:test "data"})
    (def received (:recv w))
    (assert (= (received :test) "data") "should receive sent data")
    (:close w))

  # Test channel wire with separate in/out
  (def-test "channel wire separate channels"
    (def ch-in (ev/chan 1))
    (def ch-out (ev/chan 1))
    (def w (wire/connect :channel ch-in ch-out))
    # Put data on ch-in to be read
    (ev/give ch-in {:from "input"})
    (def received (:recv w))
    (assert (= (received :from) "input") "should recv from in channel")
    (:close w))

  # Test wire mode switching
  (def-test "wire mode switching"
    (def ch (ev/chan 1))
    (def w (wire/connect :channel ch))
    (:raw-mode w)
    (assert (= (w :_mode) :raw) "should be in raw mode")
    (:msg-mode w)
    (assert (= (w :_mode) :msg) "should be in msg mode")
    (:close w))

  # Test complex data round-trip via channel
  (def-test "complex data round-trip"
    (def ch (ev/chan 1))
    (def w (wire/connect :channel ch))
    (def complex-data {:nested @{:array [1 2 3]}
                       :keyword :test
                       :string "hello"})
    (:send w complex-data)
    (def received (:recv w))
    (assert (= ((received :nested) :array) [1 2 3]) "nested array should match")
    (assert (= (received :keyword) :test) "keyword should match")
    (:close w)))

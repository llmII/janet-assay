# Self-test: Coordinated tests
# Tests coordinated test execution with emit/await
#
# NOTE: Inside coordinated participant bodies, `emit`, `await`, and `report-data`
# are LOCAL functions bound by the macro. They close over the coordinator and
# participant name - NO global state is used.

(import ../../assay :prefix "")
(import ../../assay/coordinated :as subprocess-coord)

(def-suite :name "Coordinated Tests"

  # Simple coordinated test - two participants that coordinate
  (def-test "producer-consumer"
    :type :coordinated

    (def-test "producer"
      # Produce some value and signal ready
      (def value 42)
      (emit :ready value)
      (assert true "producer ran"))

    (def-test "consumer"
      # Wait for producer to be ready
      (def value (await :producer :ready 1))
      (assert (= value 42) "consumer received value")))

  # Coordinated test with multiple signals
  (def-test "multi-signal"
    :type :coordinated

    (def-test "sender"
      (emit :step1 "first")
      (emit :step2 "second")
      (emit :done true))

    (def-test "receiver"
      (def s1 (await :sender :step1 1))
      (def s2 (await :sender :step2 1))
      (def done (await :sender :done 1))
      (assert (= s1 "first") "step1 received")
      (assert (= s2 "second") "step2 received")
      (assert done "done received")))

  # Coordinated test with :count (multiple participants)
  (def-test "server-multi-client"
    :type :coordinated

    (def-test "server"
      # Server signals ready and waits
      (emit :ready "server-is-ready")
      (assert true "server ran"))

    (def-test "client"
      :count 3
      # Each client waits for server to be ready
      (def ready (await :server :ready 1))
      (assert (= ready "server-is-ready") "client received ready signal")))

  # Test data reporting from coordinated participants
  (def-test "data-reporting"
    :type :coordinated

    (def-test "worker"
      :count 2
      # Report some metrics
      (report-data {:metric "processed" :count 100})
      (assert true "worker reported data")))

  # Test :spawn-type with fiber mode (currently the only fully supported mode)
  # Note: :thread and :subprocess modes are future enhancements that require
  # significant IPC infrastructure similar to perf9's spawner patterns.
  (def-test "spawn-type-fiber-explicit"
    :type :coordinated
    :spawn-type [:fiber]

    (def-test "server"
      (emit :ready "fiber-mode")
      (assert true "server in fiber mode"))

    (def-test "client"
      (def ready (await :server :ready 1))
      (assert (= ready "fiber-mode") "client received ready")))

  # Test :spawn-type with thread mode
  (def-test "spawn-type-thread"
    :type :coordinated
    :spawn-type [:thread]

    (def-test "producer"
      (emit :value 123)
      (assert true "producer in thread mode"))

    (def-test "consumer"
      (def val (await :producer :value 2))
      (assert (= val 123) "consumer received value in thread mode")))

  # Test spawn-type matrix (fiber and thread)
  (def-test "spawn-type-matrix"
    :type :coordinated
    :spawn-type [:fiber :thread]

    (def-test "sender"
      (emit :msg "test-data")
      (assert true "sender ran"))

    (def-test "receiver"
      (def msg (await :sender :msg 2))
      (assert (= msg "test-data") "receiver got msg")))

  # Test subprocess mode via def-test macro (source auto-captured)
  (def-test "spawn-type-subprocess-via-macro"
    :type :coordinated
    :spawn-type [:subprocess]

    (def-test "producer"
      (emit :ready 42)
      (assert true "producer ran in subprocess"))

    (def-test "consumer"
      (def value (await :producer :ready 2))
      (assert (= value 42) "consumer received value in subprocess mode")))

  # Test spawn-type matrix including all three modes
  # Test spawn-type matrix including all three modes
  (def-test "spawn-type-full-matrix"
    :type :coordinated
    :spawn-type [:fiber :thread :subprocess]

    (def-test "sender"
      (emit :ping "pong")
      (assert true "sender completed"))

    (def-test "receiver"
      (def reply (await :sender :ping 2))
      (assert (= reply "pong") "receiver got ping")))

  # NOTE: Direct subprocess mode via coordinated/run-coordinated-test requires
  # the participant to have a :suite-file field, because subprocess mode works
  # by loading the suite in a subprocess and calling run-participant.
  # This test is no longer valid with the new architecture - subprocess mode
  # is designed to work through the def-test macro which properly sets up
  # participant registration and suite-file paths.
  # 
  # For testing subprocess mode, use the def-test macro tests above like
  # spawn-type-subprocess-via-macro and spawn-type-full-matrix.
  (def-test "subprocess-requires-suite-file"
    # Verify that subprocess mode properly errors without suite-file
    (def participants
      @[@{:name "producer"
          :run-fn (fn [c coord n e a r l] nil)}
        @{:name "consumer"
          :run-fn (fn [c coord n e a r l] nil)}])
    (var got-error false)
    (try
      (subprocess-coord/run-coordinated-test participants @{} :subprocess)
      ([err]
        (set got-error true)
        (assert (string/find "suite-file" (string err))
                "error mentions suite-file requirement")))
    (assert got-error "subprocess mode should error without suite-file"))

  # Test parallel limits with high count
  # This test verifies that parallel limits batch participant spawning
  (def-test "parallel-limits"
    :type :coordinated
    :parallel {:fiber 2} # Only 2 fibers at a time

    (def-test "worker"
      :count 5
      # Each worker just signals completion
      (emit :done true)
      (assert true "worker completed")))

  # Test parallel limits with subprocess mode
  (def-test "parallel-limits-subprocess"
    :type :coordinated
    :spawn-type [:subprocess]
    :parallel {:subprocess 2} # Only 2 subprocesses at a time

    (def-test "worker"
      :count 3
      (emit :done true)
      (assert true "subprocess worker completed")))

  # Test log-message function is available in coordinated participants
  (def-test "log-message-available"
    :type :coordinated

    (def-test "logger"
      # log-message should be available as a local function
      (log-message 3 "test log from logger participant")
      (emit :logged true)
      (assert true "logger ran"))

    (def-test "checker"
      (await :logger :logged 1)
      # log-message should also be available here
      (log-message 4 "checker confirmed logger")
      (assert true "checker ran")))

  # Test that IO blocking works - print should error
  (def-test "io-blocking-fiber"
    :type :coordinated

    (def-test "printer"
      # Trying to print should fail due to IO blocking
      (var print-failed false)
      (try
        (print "this should fail")
        ([err]
          (set print-failed true)
          # Error message varies by mode - just confirm it mentions print failure
          (assert (string/find "cannot print" (string err))
                  "error message mentions print")))
      (emit :done print-failed)
      (assert print-failed "print should be blocked in coordinated tests"))

    (def-test "verifier"
      (def result (await :printer :done 1))
      (assert result "printer confirmed IO was blocked")))

  # Test report-data and log-message both work together
  (def-test "data-and-logs"
    :type :coordinated

    (def-test "reporter"
      (log-message 3 "starting reporter")
      (report-data {:metric "test" :value 100})
      (log-message 3 "finished reporter")
      (emit :done true)
      (assert true "reporter completed"))

    (def-test "receiver"
      (await :reporter :done 1)
      (assert true "receiver got reporter done signal"))))

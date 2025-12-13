# Example: Coordinated test suite  
# Demonstrates coordinated test patterns (server/client, producer/consumer)

(import ../assay :prefix "")

(def-suite :name "Coordinated Example"

  # Basic coordination - server signals ready, client waits
  (def-test "server-client coordination"
    :type :coordinated

    (def-test "server"
      # emit is a LOCAL function bound by the macro
      (emit :ready "server is ready")
      (ev/sleep 0.01) # Simulate work
      (emit :done))

    (def-test "client"
      # await is a LOCAL function bound by the macro
      (await :server :ready)
      # Client knows server is ready, can proceed
      (ev/sleep 0.005)))

  # Multiple clients - :count spawns multiple instances
  (def-test "one server many clients"
    :type :coordinated

    (def-test "producer"
      (emit :data-ready 42)
      (ev/sleep 0.01))

    (def-test "consumer"
      :count 3 # Spawn 3 consumer instances
      (def value (await :producer :data-ready))
      (assert (= value 42) "got correct data")))

  # Data reporting - tests can report metrics back
  (def-test "with metrics reporting"
    :type :coordinated

    (def-test "worker"
      (def start (os/clock :monotonic))
      (ev/sleep 0.005)
      (def duration (- (os/clock :monotonic) start))
      # report-data sends structured data back to runner
      (report-data {:duration duration :items-processed 100})
      (emit :done)))

  # Spawn type controls how participants run
  # :fiber - in same process (fastest, shared memory)
  # :thread - separate OS threads (parallel)
  # :subprocess - separate processes (isolated)
  (def-test "with spawn type"
    :type :coordinated

    (def-test "sender"
      :spawn-type :fiber # Run as fiber
      (emit :message "hello")
      (ev/sleep 0.01))

    (def-test "receiver"
      :spawn-type :fiber
      (def msg (await :sender :message))
      (assert (= msg "hello"))))

  # Spawn type as array creates a matrix - runs test in each mode
  (def-test "spawn type matrix"
    :type :coordinated

    (def-test "ping"
      :spawn-type [:fiber :thread] # Test both modes
      (emit :pong 123))

    (def-test "wait"
      :spawn-type [:fiber :thread]
      (def val (await :ping :pong))
      (assert (= val 123))))

  # Graceful timeout for long-running tests
  # should-stop? returns true when graceful period starts
  # time-remaining returns seconds until hard kill
  (def-test "graceful shutdown"
    :type :coordinated
    :timeout 10
    :graceful-timeout 2 # Start signaling 2s before timeout

    (def-test "long-running-worker"
      (var iterations 0)
      # should-stop? is a LOCAL function bound by the macro
      (while (not (should-stop?))
        (ev/sleep 0.1)
        (++ iterations)
        # time-remaining is also available
        (when (< (time-remaining) 1)
          (break)))
      (report-data {:iterations iterations})
      (emit :done)))

  # Log messages to runner
  (def-test "with logging"
    :type :coordinated

    (def-test "verbose-worker"
      # log-message sends output to runner for display
      (log-message :info "starting work")
      (ev/sleep 0.01)
      (log-message :debug "midway through")
      (ev/sleep 0.01)
      (log-message :info "work complete")
      (emit :done)))

  # Coordinated test with matrix - runs coordination for each combo
  (def-test "coordinated with matrix"
    :type :coordinated
    :matrix {:protocol [:tcp :udp]}

    (def-test "server"
      # 'protocol' matrix var is available
      (emit :listening protocol))

    (def-test "client"
      (def proto (await :server :listening))
      (assert (keyword? proto)))))

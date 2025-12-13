###
### debug-coordinated.janet - Minimal test to debug coordinated tests
###

(import assay :prefix "")

(def-suite :name "debug-coord"
  :category "debug"

  # Fiber mode
  (def-test "fiber-coord"
    :type :coordinated
    :spawn-type [:fiber]
    :timeout 10

    (def-test "server"
      (emit :server-ready @{:port 8080})
      (await :client :client-done 5)
      (report-data @{:server "done"}))

    (def-test "client"
      (def info (await :server :server-ready 5))
      (emit :client-done true)
      (report-data @{:client "done" :port (info :port)})))

  # Thread mode  
  (def-test "thread-coord"
    :type :coordinated
    :spawn-type [:thread]
    :timeout 10

    (def-test "server"
      (emit :server-ready @{:port 8081})
      (await :client :client-done 5)
      (report-data @{:server "done"}))

    (def-test "client"
      (def info (await :server :server-ready 5))
      (emit :client-done true)
      (report-data @{:client "done" :port (info :port)})))

  # Subprocess mode
  (def-test "subprocess-coord"
    :type :coordinated
    :spawn-type [:subprocess]
    :timeout 10

    (def-test "server"
      (emit :server-ready @{:port 8082})
      (await :client :client-done 5)
      (report-data @{:server "done"}))

    (def-test "client"
      (def info (await :server :server-ready 5))
      (emit :client-done true)
      (report-data @{:client "done" :port (info :port)}))))

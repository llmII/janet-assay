# Harness execution - setup and teardown
#
# Functions for running test harness setup and teardown phases.

#
# Helper functions
#

(defn get-stacktrace-string
  "Get stacktrace from fiber as a string."
  [fib err]
  (def buf @"")
  (with-dyns [:err buf]
    (debug/stacktrace fib err ""))
  (string buf))

#
# Harness execution
#

(defn run-harness-setup
  "Run harness setup, returns {:values array :error string|nil :error-source :setup-error|nil}.
   If setup fails, returns partial values (for teardown) and error info."
  [harness config]
  (def bound-values @[])
  (var setup-error nil)
  (var setup-stack nil)
  (when harness
    (var i 0)
    (while (and (< i (length harness)) (nil? setup-error))
      (def var-name (harness i))
      (def spec (harness (+ i 1)))
      (def setup-fn (spec :setup))
      (try
        (do
          (def value (if setup-fn
                       (setup-fn config bound-values)
                       nil))
          (array/push bound-values value))
        ([err fib]
          (set setup-error (string err))
          (set setup-stack (get-stacktrace-string fib err))))
      (+= i 2)))
  (if setup-error
    @{:values bound-values
      :error setup-error
      :stack-trace setup-stack
      :error-source :setup-error}
    @{:values bound-values :error nil :error-source nil}))

(defn run-harness-teardown
  "Run harness teardown in reverse order.
   Returns {:error string|nil :error-source :teardown-error|nil}."
  [harness bound-values]
  (var teardown-error nil)
  (var teardown-stack nil)
  (when harness
    (def pairs-list @[])
    (var i 0)
    (while (< i (length harness))
      (array/push pairs-list [(harness i) (harness (+ i 1))])
      (+= i 2))

    (var idx (- (length pairs-list) 1))
    (while (>= idx 0)
      (def [var-name spec] (pairs-list idx))
      (def close-fn (spec :close))
      (when (and close-fn (< idx (length bound-values)))
        (def value (bound-values idx))
        (try
          (close-fn value)
          ([err fib]
            # Only record first teardown error
            (when (nil? teardown-error)
              (set teardown-error (string err))
              (set teardown-stack (get-stacktrace-string fib err))))))
      (-- idx)))
  (if teardown-error
    @{:error teardown-error :stack-trace teardown-stack :error-source :teardown-error}
    @{:error nil :error-source nil}))

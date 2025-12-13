# Timing module - single realtime capture, monotonic everywhere else
#
# Design principle: Capture realtime ONCE at runner startup.
# All timestamps throughout the system use monotonic time.
# When displaying actual wall-clock times, convert:
#   wall-clock = epoch-realtime + (monotonic-timestamp - epoch-monotonic)
#
# This approach:
# - Avoids expensive realtime calls in hot paths (test execution)
# - Provides consistent monotonic timing for duration calculations
# - Allows accurate wall-clock reconstruction when needed
#
# NO MODULE-LEVEL STATE
# Epoch must be created explicitly by runner and passed to workers.

(defn now
  "Get current monotonic time. Use this for all timing measurements."
  []
  (os/clock :monotonic))

(defn make-epoch
  "Create an epoch table. Call ONCE at runner startup.
   Returns {:monotonic X :realtime Y} captured at this instant."
  []
  {:monotonic (os/clock :monotonic)
   :realtime (os/clock :realtime)})

(defn to-realtime
  "Convert a monotonic timestamp to wall-clock (realtime).
   Requires the epoch table from runner.
   Use when you need to display actual clock times."
  [epoch monotonic-time]
  (+ (epoch :realtime) (- monotonic-time (epoch :monotonic))))

(defn duration
  "Calculate duration between two monotonic timestamps."
  [start-monotonic end-monotonic]
  (- end-monotonic start-monotonic))

(defn elapsed
  "Get elapsed time since a monotonic start time."
  [start-monotonic]
  (- (os/clock :monotonic) start-monotonic))

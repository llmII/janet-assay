# janet-assay self-test runner
#
# This runner uses def-runner to test janet-assay itself.
#
# Test categories:
# - unit: Core functionality tests (must all pass)
# - show-off: Feature demonstrations (may have expected failures)

(import ../assay :prefix "")

(def-runner
  :name "janet-assay Self-Tests"
  :suites-dir "../suites"
  :categories ["unit" "show-off" "debug"]
  :env-prefix "ASSAY")

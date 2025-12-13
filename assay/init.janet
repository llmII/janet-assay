# janet-assay - A comprehensive testing framework for Janet
#
# Public API (what users see when they `(import assay)`):
#
# Macros for defining tests:
#   def-suite  - Define a test suite
#   def-test   - Define a test within a suite  
#   def-runner - Define a test runner
#   assert     - Enhanced assert that captures failing form
#
# Functions available INSIDE test bodies (as local bindings, no prefix):
#   scratch-dir    - Get scratch directory for current test
#   should-stop?   - Check if test should start graceful shutdown
#   time-remaining - Get seconds until hard kill
#   log-message    - Log a message with level
#   report-data    - Report key/value data
#
# The modules below are for internal/advanced use and are NOT exported
# to the top-level namespace. Users who need them can import directly:
#   (import assay/wire)
#   (import assay/output)
#   (import assay/config)
#   (import assay/json)
#   (import assay/coordinated)
#   (import assay/scratch)

# Import and re-export ONLY the public macros from core and runner
# Using :only to select specific symbols, :prefix "" for no prefix, :export to re-export
(import ./core :only [def-suite def-test] :prefix "" :export true)
(import ./runner :only [def-runner] :prefix "" :export true)

#
# Enhanced assert macro that captures the failing form
#

(defmacro assert
  ``Enhanced assert that captures the failing form in the error message.
    
    When an assertion fails, the error includes the exact form that failed,
    making debugging much easier. The failing form is shown when --show-forms
    is enabled or verbosity is 6.
    
    Usage:
      (assert (= 4 (+ 2 2)))              ; uses form as error message
      (assert (> x 0) "x must be positive") ; custom error message``
  [x &opt e]
  (def form-str (string/format "%j" (dyn :macro-form)))
  (def err-msg (if e
                 ~(string ,e "\n  Form: " ,form-str)
                 ~(string "Assertion failed: " ,form-str)))
  (with-syms [result]
    ~(do
       (def ,result ,x)
       (if ,result
         ,result
         (error ,err-msg)))))

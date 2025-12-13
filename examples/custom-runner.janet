# Example: Custom runner
# Shows how to create a test runner with custom configuration

(import ../assay :prefix "")
(import ../assay/runner)

# def-runner generates a main function that:
# 1. Parses CLI args
# 2. Discovers suite files  
# 3. Runs each suite in a subprocess
# 4. Aggregates and displays results

(runner/def-runner
  :name "My Project Tests"
  :suites-dir "suites" # Look for suites in ./suites/
  :categories ["unit" "integration"] # Run these categories
  :env-prefix "MYTEST") # Config from MYTEST_* env vars

# Run with: janet custom-runner.janet [options]
#
# Basic options:
#   janet custom-runner.janet                    # Run all tests
#   janet custom-runner.janet -v                 # Verbosity level 1
#   janet custom-runner.janet -vvv               # Verbosity level 3
#   janet custom-runner.janet --verbosity 4      # Explicit verbosity
#   janet custom-runner.janet --help             # Show all options
#
# Filtering (unified filter syntax):
#   janet custom-runner.janet -f "unit/*"        # All unit tests
#   janet custom-runner.janet -f "*/TLS*"        # TLS suites in any category
#   janet custom-runner.janet -f "unit/Crypto/encrypt"  # Specific test
#   janet custom-runner.janet -f "{unit,integration}/*" # Multiple categories
#   janet custom-runner.janet -f "!unit/Slow*"   # Skip slow unit tests
#
# Matrix filtering:
#   janet custom-runner.janet -f "[size=large]"  # Only large size combos
#   janet custom-runner.janet -f "[size=1,2,4]"  # Specific sizes
#   janet custom-runner.janet -f "[size=1..10]"  # Size range
#
# Coordinated test params:
#   janet custom-runner.janet -f "<server=2,client=4>"  # Participant counts
#   janet custom-runner.janet -f "<parallel=:subprocess>" # Spawn type
#
# Listing:
#   janet custom-runner.janet --list categories  # List categories
#   janet custom-runner.janet --list suites      # List suites
#   janet custom-runner.janet --list tests       # List all tests
#   janet custom-runner.janet --list all         # Full test tree
#
# Execution control:
#   janet custom-runner.janet --dry-run          # Show what would run
#   janet custom-runner.janet --parallel 4       # 4 parallel workers
#   janet custom-runner.janet --parallel subprocess:4  # 4 subprocess workers
#   janet custom-runner.janet --parallel thread:2      # 2 thread workers
#   janet custom-runner.janet --timeout 30       # 30s timeout per test
#   janet custom-runner.janet --suite-timeout 300 # 5 min suite timeout
#   janet custom-runner.janet --matrix-sample 10 # Sample 10 combos per matrix
#   janet custom-runner.janet --ensured-only     # Only run ensured combos
#
# Output:
#   janet custom-runner.janet --json results.json # JSON output
#   janet custom-runner.janet --output-dir ./out  # Output directory
#   janet custom-runner.janet --show-forms        # Show failing assertions
#   janet custom-runner.janet --memory            # Track memory usage
#   janet custom-runner.janet --show timing:1     # Show timing at verbosity 1
#
# Environment variables (with MYTEST_ prefix):
#   MYTEST_VERBOSITY=3 janet custom-runner.janet
#   MYTEST_FILTER="unit/*" janet custom-runner.janet
#   MYTEST_TIMEOUT=60 janet custom-runner.janet
#   MYTEST_SCRATCH_DIR=/tmp/tests janet custom-runner.janet


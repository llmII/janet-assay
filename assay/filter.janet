# Unified Filter Module
#
# Provides a unified filter syntax that replaces all separate filters:
# - category filter
# - suite filter  
# - test filter
# - matrix filter (combo params)
# - coordinated filter (participant settings)
#
# Syntax: category/suite/test[matrix-params]<coordinated-params>
#
# Examples:
#   unit                           - All tests in 'unit' category
#   unit/tls                       - TLS suite in unit category
#   unit/tls/handshake             - 'handshake' test in TLS suite
#   unit/{tls,dtls}                - Both tls and dtls suites in unit
#   */tls                          - TLS suite in any category
#   unit/tls/buffer-test[size=1024] - Specific matrix combo
#   unit/tls/buffer-test[size=1..10] - Range of matrix values
#   unit/tls/buffer-test[size=1,2,4,8] - List of matrix values
#   !unit/tls                      - Negate: skip tls suite
#   unit/tls/perf<parallel=:subprocess,server=1,client=3> - Coordinated params
#
# Grouping with {}:
#   unit/{tls,dtls}/handshake      - handshake in both tls and dtls suites
#   {unit,regression}/tls          - tls suite in both categories
#
# Combining with ,:
#   unit/tls,regression/dtls       - Two separate filters (OR)
#
# Wildcards:
#   * - matches any sequence of characters
#   ? - matches any single character
#
# Filter contains both selection criteria AND settings:

# Alias builtin filter function before module name shadows it
(def- builtin-filter filter)
#   - Selection: which tests match
#   - Settings: non-default config for matched tests (matrix values, coordinated params)

#
# PEG Grammar for parsing filter expressions
#

# Value types for matrix params: single value, list, or range
(def value-peg
  '{# Range like 1..10 or 1,2,3..10
    :range-end (* ".." ':d+)
    :range-item (+ (* ':d+ (? :range-end)) ':w+)
    :value-list (* :range-item (any (* "," :range-item)))
    # Single value (keyword, number, or identifier)
    :keyword (* ":" (capture (some (+ :w "-" "_"))))
    :number (capture (some :d))
    :string (capture (some (+ :w "-" "_" ".")))
    :value (+ :keyword :number :string)
    :main :value-list})

# Matrix param: key=value or key=list or key=range
(def matrix-param-peg
  ~{:key (capture (some (+ :w "-" "_")))
    :range-end (* ".." (capture (some :d)))
    :range-item (+ (* (capture (some :d)) (? :range-end))
                   (capture (some (+ :w "-" "_"))))
    :value-item :range-item
    :value-list (* :value-item (any (* "," :value-item)))
    :param (* :key "=" :value-list)
    :main :param})

# Coordinated param: parallel=:subprocess or participant=count
(def coordinated-param-peg
  ~{:key (capture (some (+ :w "-" "_")))
    :keyword (* ":" (capture (some (+ :w "-" "_"))))
    :number (capture (some :d))
    :value (+ :keyword :number)
    :param (* :key "=" :value)
    :main :param})

# Slug (path segment): can be literal, wildcard pattern, or group
(def slug-peg
  ~{:wildcard (+ "*" "?")
    :literal (some (+ :w "-" "_"))
    :pattern (some (+ :wildcard :literal))
    :group-item (capture :pattern)
    :group (* "{" :group-item (any (* "," :group-item)) "}")
    :slug (+ :group (capture :pattern))
    :main :slug})

# Full filter path with optional matrix [...] and coordinated <...> params
(def filter-peg
  ~{:wildcard (+ "*" "?")
    :literal (some (+ :w "-" "_"))
    :pattern (some (+ :wildcard :literal))
    :group-item (capture :pattern)
    :group (* "{" :group-item (any (* "," :group-item)) "}")
    :slug (+ :group (capture :pattern))

    # Matrix params in [...]
    :matrix-content (capture (to "]"))
    :matrix (* "[" :matrix-content "]")

    # Coordinated params in <...>
    :coord-content (capture (to ">"))
    :coordinated (* "<" :coord-content ">")

    # Path: slug/slug/slug[matrix]<coordinated>
    :path-sep "/"
    :path (* :slug (any (* :path-sep :slug)) (? :matrix) (? :coordinated))

    # Negation prefix
    :negate (? (capture "!"))

    :main (* :negate :path)})

#
# Helper functions
#

(defn- parse-range-value
  "Parse a value that might be a range (1..10) or single value.
   Returns {:type :value/:range/:list :values [...]}"
  [val-str]
  (cond
    # Range: 1..10
    (string/find ".." val-str)
    (let [parts (string/split ".." val-str)]
      (if (= (length parts) 2)
        {:type :range
         :start (scan-number (parts 0))
         :end (scan-number (parts 1))}
        {:type :value :values [(scan-number (parts 0))]}))

    # Boolean true
    (= val-str "true")
    {:type :value :values [true]}

    # Boolean false
    (= val-str "false")
    {:type :value :values [false]}

    # Number
    (peg/match ~(* (some :d) -1) val-str)
    {:type :value :values [(scan-number val-str)]}

    # Keyword (starts with :)
    (string/has-prefix? ":" val-str)
    {:type :value :values [(keyword (string/slice val-str 1))]}

    # String/identifier
    {:type :value :values [val-str]}))

(defn- parse-value-list
  "Parse a comma-separated list of values that may include ranges.
   Returns array of all values expanded."
  [val-str]
  (def parts (string/split "," val-str))
  (def result @[])
  (each part parts
    (def parsed (parse-range-value part))
    (case (parsed :type)
      :range
      (for i (parsed :start) (+ 1 (parsed :end))
        (array/push result i))
      :value
      (array/concat result (parsed :values))))
  result)

(defn- parse-matrix-params
  "Parse matrix params string like 'size=1024,mode=:fast' or 'size=1..10'.
   Params are separated by commas, but values within a param can also have commas.
   We identify param boundaries by looking for ',key=' patterns.
   Returns table of {param-name [allowed-values]}"
  [params-str]
  (when (and params-str (> (length params-str) 0))
    (def result @{})

    # First, find all '=' positions to identify param keys
    # A param boundary is a comma followed by a word then '='
    # Strategy: use PEG to find all 'key=' at start or after ','
    (def param-peg
      ~{:key (capture (* (some (+ :w "-" "_")) "="))
        :main (* (any (+ :key 1)))})

    (def key-matches (peg/match param-peg params-str))

    # Extract just the key names (remove the '=')
    (def keys-found
      (when key-matches
        (map |(string/slice $ 0 (- (length $) 1)) key-matches)))

    (if (or (nil? keys-found) (empty? keys-found))
      result
      (do
        # Find the position of each key= in the string
        (def key-positions @[])
        (each k keys-found
          (def pattern (string k "="))
          (var pos 0)
          (var found (string/find pattern params-str pos))
          (while found
            # Only count if at start or after comma
            (when (or (= found 0)
                      (= (get params-str (- found 1)) (chr ",")))
              (array/push key-positions {:key k :pos found :val-start (+ found (length pattern))}))
            (set pos (+ found 1))
            (set found (string/find pattern params-str pos))))

        # Sort by position
        (sort-by |($ :pos) key-positions)

        # Extract values between key positions
        (for i 0 (length key-positions)
          (def kp (key-positions i))
          (def val-start (kp :val-start))
          (def val-end
            (if (< (+ i 1) (length key-positions))
              (- ((key-positions (+ i 1)) :pos) 1) # -1 for the comma
              (length params-str)))
          (def val-str (string/slice params-str val-start val-end))
          (put result (keyword (kp :key)) (parse-value-list val-str)))

        result))))

(defn- parse-coordinated-params
  "Parse coordinated params string.
   Format: 'parallel=:fiber,:thread,:subprocess,server=1..4,client-host=1..4'.
   Supports lists and ranges just like matrix params.
   Returns table of {param-name [allowed-values]}"
  [params-str]
  (when (and params-str (> (length params-str) 0))
    (def result @{})

    # Use same approach as parse-matrix-params - find key= boundaries
    (def param-peg
      ~{:key (capture (* (some (+ :w "-" "_")) "="))
        :main (* (any (+ :key 1)))})

    (def key-matches (peg/match param-peg params-str))

    # Extract just the key names (remove the '=')
    (def keys-found
      (when key-matches
        (map |(string/slice $ 0 (- (length $) 1)) key-matches)))

    (if (or (nil? keys-found) (empty? keys-found))
      result
      (do
        # Find the position of each key= in the string
        (def key-positions @[])
        (each k keys-found
          (def pattern (string k "="))
          (var pos 0)
          (var found (string/find pattern params-str pos))
          (while found
            # Only count if at start or after comma
            (when (or (= found 0)
                      (= (get params-str (- found 1)) (chr ",")))
              (array/push key-positions {:key k :pos found :val-start (+ found (length pattern))}))
            (set pos (+ found 1))
            (set found (string/find pattern params-str pos))))

        # Sort by position
        (sort-by |($ :pos) key-positions)

        # Extract values between key positions
        (for i 0 (length key-positions)
          (def kp (key-positions i))
          (def val-start (kp :val-start))
          (def val-end
            (if (< (+ i 1) (length key-positions))
              (- ((key-positions (+ i 1)) :pos) 1) # -1 for the comma
              (length params-str)))
          (def val-str (string/slice params-str val-start val-end))
          (put result (keyword (kp :key)) (parse-value-list val-str)))

        result))))

(defn- match-part-with-wildcards?
  "Check if part with ? wildcards matches text starting at pos.
   Returns new position after match, or nil if no match."
  [text part pos must-start-at-pos]
  (def text-len (length text))
  (def part-len (length part))

  (if must-start-at-pos
    # Must match at exact position
    (if (< (- text-len pos) part-len)
      nil # Not enough chars
      (do
        (var matched true)
        (for j 0 part-len
          (def pc (get part j))
          (def tc (get text (+ pos j)))
          (when (and (not= pc (chr "?")) (not= pc tc))
            (set matched false)
            (break)))
        (if matched (+ pos part-len) nil)))
    # Search for match from pos onwards
    (do
      (var search-pos pos)
      (while (<= (+ search-pos part-len) text-len)
        (var matches true)
        (for j 0 part-len
          (def pc (get part j))
          (def tc (get text (+ search-pos j)))
          (when (and (not= pc (chr "?")) (not= pc tc))
            (set matches false)
            (break)))
        (if matches
          (break (+ search-pos part-len))
          (++ search-pos)))
      nil)))

(defn- matches-pattern?
  "Check if name matches wildcard pattern with * and ? wildcards.
   Matching is case-insensitive."
  [name pattern]
  (cond
    # Empty pattern or nil
    (or (nil? pattern) (= (length pattern) 0))
    false

    # Just * - matches anything
    (= pattern "*")
    true

    # No wildcards - case-insensitive exact match
    (not (or (string/find "*" pattern) (string/find "?" pattern)))
    (= (string/ascii-lower name) (string/ascii-lower pattern))

    # Has wildcards - process them
    (do
      (def lower-name (string/ascii-lower name))
      (def lower-pattern (string/ascii-lower pattern))
      (def parts (string/split "*" lower-pattern))
      (var pos 0)
      (var matched true)

      (for i 0 (length parts)
        (when (not matched) (break))
        (def part (parts i))
        (when (> (length part) 0)
          (def has-q (string/find "?" part))
          (def must-start (= i 0))
          (if has-q
            # Part has ? wildcards
            (if-let [new-pos (match-part-with-wildcards? lower-name part pos must-start)]
              (set pos new-pos)
              (set matched false))
            # No ? wildcards - use string functions
            (if must-start
              (if (string/has-prefix? part (string/slice lower-name pos))
                (+= pos (length part))
                (set matched false))
              (if-let [idx (string/find part lower-name pos)]
                (set pos (+ idx (length part)))
                (set matched false))))))

      # Check end condition
      (and matched
           (or (string/has-suffix? "*" lower-pattern)
               (= pos (length lower-name)))))))

#
# Filter structure
#
# A parsed filter has:
# - :negate - bool, if true this is a skip filter
# - :category - pattern or array of patterns
# - :suite - pattern or array of patterns (optional)
# - :test - pattern or array of patterns (optional)
# - :subtest - array of subtest patterns (optional, for nested tests)
# - :matrix - table of {param-name [allowed-values]} (optional)
# - :coordinated - table of {param-name value} (optional)

(defn parse-single-filter
  "Parse a single filter expression (no commas at top level).
   Returns filter struct or nil on parse error."
  [filter-str]
  (when (or (nil? filter-str) (= (length filter-str) 0))
    (break nil))

  (def result @{:negate false})

  # Check for negation prefix
  (var str filter-str)
  (when (string/has-prefix? "!" str)
    (put result :negate true)
    (set str (string/slice str 1)))

  # Split off matrix params [...] and coordinated params <...>
  (var main-path str)
  (var matrix-str nil)
  (var coord-str nil)

  # Find [...] section
  (def bracket-start (string/find "[" str))
  (when bracket-start
    (def bracket-end (string/find "]" str bracket-start))
    (when bracket-end
      (set matrix-str (string/slice str (+ bracket-start 1) bracket-end))
      (set main-path (string main-path))
      # Remove [...] from main-path
      (set main-path (string (string/slice str 0 bracket-start)
                             (string/slice str (+ bracket-end 1))))))

  # Find <...> section  
  (def angle-start (string/find "<" main-path))
  (when angle-start
    (def angle-end (string/find ">" main-path angle-start))
    (when angle-end
      (set coord-str (string/slice main-path (+ angle-start 1) angle-end))
      (set main-path (string (string/slice main-path 0 angle-start)
                             (string/slice main-path (+ angle-end 1))))))

  # Parse matrix and coordinated params
  (when matrix-str
    (put result :matrix (parse-matrix-params matrix-str)))
  (when coord-str
    (put result :coordinated (parse-coordinated-params coord-str)))

  # Parse path segments (category/suite/test/subtest...)
  # Handle leading slash by stripping it first
  (def clean-path (if (string/has-prefix? "/" main-path)
                    (string/slice main-path 1)
                    main-path))
  (def segments (string/split "/" clean-path))

  # Filter out empty segments (handles cases like "unit//test")
  # Note: use builtin-filter to avoid conflict with module name
  (def segments (builtin-filter |(> (length $) 0) segments))

  # Expand groups in each segment
  (defn expand-segment [seg]
    (if (string/has-prefix? "{" seg)
      (do
        # Extract group items
        (def inner (string/slice seg 1 (- (length seg) 1)))
        (string/split "," inner))
      [seg]))

  (when (>= (length segments) 1)
    (def cat-patterns (expand-segment (segments 0)))
    (put result :category (if (= (length cat-patterns) 1)
                            (cat-patterns 0)
                            cat-patterns)))

  (when (>= (length segments) 2)
    (def suite-patterns (expand-segment (segments 1)))
    (put result :suite (if (= (length suite-patterns) 1)
                         (suite-patterns 0)
                         suite-patterns)))

  (when (>= (length segments) 3)
    (def test-patterns (expand-segment (segments 2)))
    (put result :test (if (= (length test-patterns) 1)
                        (test-patterns 0)
                        test-patterns)))

  (when (>= (length segments) 4)
    (def subtests @[])
    (for i 3 (length segments)
      (def subtest-patterns (expand-segment (segments i)))
      (array/push subtests (if (= (length subtest-patterns) 1)
                             (subtest-patterns 0)
                             subtest-patterns)))
    (put result :subtest subtests))

  result)

(defn parse-filter
  "Parse filter string which may contain multiple filters separated by commas.
   Returns array of filter structs."
  [filter-str]
  (when (or (nil? filter-str) (= (length filter-str) 0))
    (break @[]))

  # Split by top-level commas (not within [] or <> or {})
  (def filters @[])
  (var buf @"")
  (var depth 0)
  (each c filter-str
    (case c
      (chr "[") (do (++ depth) (buffer/push buf c))
      (chr "]") (do (-- depth) (buffer/push buf c))
      (chr "<") (do (++ depth) (buffer/push buf c))
      (chr ">") (do (-- depth) (buffer/push buf c))
      (chr "{") (do (++ depth) (buffer/push buf c))
      (chr "}") (do (-- depth) (buffer/push buf c))
      (chr ",") (if (> depth 0)
                  (buffer/push buf c)
                  (do
                    (when (> (length buf) 0)
                      (when-let [f (parse-single-filter (string buf))]
                        (array/push filters f))
                      (buffer/clear buf))))
      (buffer/push buf c)))
  (when (> (length buf) 0)
    (when-let [f (parse-single-filter (string buf))]
      (array/push filters f)))

  filters)

#
# Matching functions
#

(defn matches-any-pattern?
  "Check if name matches pattern (which may be string or array of strings).
   Public function for use by runner and core."
  [name pattern]
  (if (string? pattern)
    (matches-pattern? name pattern)
    (some |(matches-pattern? name $) pattern)))

(defn- values-equal?
  "Check if two values are equal, with type coercion for common cases."
  [a b]
  (cond
    # Exact match
    (= a b) true
    # Keyword vs string: :tcp == "tcp"
    (and (keyword? a) (string? b)) (= (string a) b)
    (and (string? a) (keyword? b)) (= a (string b))
    # Number comparison (handles int vs float)
    (and (number? a) (number? b)) (= a b)
    # Otherwise no match
    false))

(defn- combo-matches-matrix-filter?
  "Check if combo table matches matrix filter constraints."
  [combo matrix-filter]
  (when (nil? matrix-filter)
    (break true))
  (all (fn [[key allowed-vals]]
         (def combo-val (get combo key))
         (if (nil? combo-val)
           true # No constraint if combo doesn't have this key
           (some |(values-equal? combo-val $) allowed-vals)))
       (pairs matrix-filter)))

(defn filter-matches?
  "Check if a test specification matches a single filter.
   
   spec is a table with:
   - :category - category name
   - :suite - suite name
   - :test - test name
   - :subtest - optional array of subtest names
   - :combo - optional combo table for matrix tests
   - :coordinated-config - optional coordinated settings
   
   Returns :match, :no-match, or :negate (for skip filters)"
  [spec filter]
  # Check category
  (when (filter :category)
    (unless (matches-any-pattern? (spec :category) (filter :category))
      (break :no-match)))

  # Check suite (if filter specifies it)
  (when (filter :suite)
    (unless (matches-any-pattern? (spec :suite) (filter :suite))
      (break :no-match)))

  # Check test (if filter specifies it)
  (when (filter :test)
    (unless (matches-any-pattern? (spec :test) (filter :test))
      (break :no-match)))

  # Check subtests (if filter specifies them)
  (when (filter :subtest)
    (def spec-subtests (or (spec :subtest) @[]))
    (for i 0 (length (filter :subtest))
      (if (< i (length spec-subtests))
        (unless (matches-any-pattern? (spec-subtests i) ((filter :subtest) i))
          (break :no-match))
        # Filter specifies more subtest levels than spec has
        (break :no-match))))

  # Check matrix params
  (when (filter :matrix)
    (unless (combo-matches-matrix-filter? (or (spec :combo) @{}) (filter :matrix))
      (break :no-match)))

  # All checks passed
  (if (filter :negate)
    :negate
    :match))

(defn- merge-matrix-settings
  "Merge matrix settings from filter into settings table."
  [settings filter-matrix]
  (eachp [k v] filter-matrix
    # Single-value sets directly, multi-value already handled by filter matching
    (when (= (length v) 1)
      (put settings k (v 0)))))

(defn- merge-coordinated-settings
  "Merge coordinated settings from filter into settings table."
  [settings filter-coordinated]
  (eachp [k v] filter-coordinated
    (cond
      (= k :parallel)
      # Parallel can be single or list
      (if (and (indexed? v) (= (length v) 1))
        (put settings :parallel (v 0))
        (do
          (unless (settings :coordinated-expansion)
            (put settings :coordinated-expansion @{}))
          (put (settings :coordinated-expansion) :parallel v)))

      # Participant counts - translate to -count suffix
      (let [count-key (keyword (string k "-count"))]
        (if (and (indexed? v) (= (length v) 1))
          (put settings count-key (v 0))
          (do
            (unless (settings :coordinated-expansion)
              (put settings :coordinated-expansion @{}))
            (put (settings :coordinated-expansion) count-key v)))))))

(defn should-run?
  "Check if a test specification should run based on filter array.
   
   Logic:
   - If no filters → run all
   - If only include filters → run if at least one matches
   - If only exclude filters → run unless any matches
   - If both → run if included AND not excluded
   
   Returns table with:
   - :run - bool, whether to run the test
   - :settings - merged settings from matching filters (matrix/coordinated overrides)"
  [spec filters]
  (when (or (nil? filters) (empty? filters))
    (break {:run true :settings @{}}))

  # Separate include and exclude filters
  (def include-filters (builtin-filter |(not ($ :negate)) filters))
  (def exclude-filters (builtin-filter |($ :negate) filters))

  (var matched-include false)
  (var matched-exclude false)
  (def settings @{})

  # Check include filters
  (each f include-filters
    (def result (filter-matches? spec f))
    (when (= result :match)
      (set matched-include true)
      (when (f :matrix) (merge-matrix-settings settings (f :matrix)))
      (when (f :coordinated) (merge-coordinated-settings settings (f :coordinated)))))

  # Check exclude filters
  (each f exclude-filters
    (when (= (filter-matches? spec f) :negate)
      (set matched-exclude true)))

  (cond
    matched-exclude {:run false :settings settings :reason :filtered}
    (empty? include-filters) {:run true :settings settings}
    matched-include {:run true :settings settings}
    {:run false :settings settings :reason :filtered}))

#
# Filter application helpers for runner/core
#

(defn make-test-spec
  "Create a test spec table for filter matching."
  [category suite test &opt combo subtest]
  @{:category category
    :suite suite
    :test test
    :combo combo
    :subtest subtest})

(defn apply-filter-to-combo
  "Apply filter settings to a combo, returning modified combo.
   Filter settings override combo values."
  [combo filter-settings]
  (def result (table/clone combo))
  (eachp [k v] filter-settings
    (put result k v))
  result)

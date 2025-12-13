# Matrix combination generation and filtering
#
# Functions for generating, filtering, sampling, and deduplicating
# matrix test combinations.

(import ../jdn)

#
# Matrix combination generation
#

(defn generate-combinations
  "Generate all combinations from a matrix spec.
   Example: {:a [1 2] :b [3 4]} -> [{:a 1 :b 3} {:a 1 :b 4} {:a 2 :b 3} {:a 2 :b 4}]"
  [matrix-spec]
  (if (or (nil? matrix-spec) (empty? matrix-spec))
    [@{}]
    (do
      (def keys-list (keys matrix-spec))
      (def first-key (first keys-list))
      (def first-values (matrix-spec first-key))
      (def rest-spec (table ;(kvs matrix-spec)))
      (put rest-spec first-key nil)
      (def rest-combinations (generate-combinations rest-spec))

      (def result @[])
      (each val first-values
        (each combo rest-combinations
          (def new-combo (table/clone combo))
          (put new-combo first-key val)
          (array/push result new-combo)))
      result)))

(defn- normalize-combo-for-dedup
  "Normalize a combo for dedup comparison based on dedup-groups.
   Dedup-groups like [:a :b] mean {a: 1, b: 2} == {a: 2, b: 1}.
   Returns a canonical representation of the combo."
  [combo dedup-groups]
  (def normalized (table/clone combo))
  (each group dedup-groups
    (when (indexed? group)
      # Sort the values in this group and assign in sorted order
      (def group-vals @[])
      (each k group
        (array/push group-vals (combo k)))
      (sort group-vals)
      (var i 0)
      (each k (sort (array ;group))
        (put normalized k (group-vals i))
        (++ i))))
  normalized)

(defn dedup-combinations
  "Remove duplicate combinations based on dedup-groups.
   dedup-groups: Array of arrays like [[:a :b]] meaning swap of a,b is duplicate."
  [combinations dedup-groups]
  (if (or (nil? dedup-groups) (empty? dedup-groups))
    combinations
    (do
      (def seen @{})
      (def result @[])
      (each combo combinations
        (def norm (normalize-combo-for-dedup combo dedup-groups))
        (def key (string/format "%j" norm))
        (unless (seen key)
          (put seen key true)
          (array/push result combo)))
      result)))

(defn combo-matches-case?
  "Check if a combo matches a case pattern.
   Pattern can be a table (key-value matching) or a function (returns truthy to match)."
  [combo case-pattern]
  (if (function? case-pattern)
    # Function pattern - call it with combo
    (case-pattern combo)
    # Table pattern - all keys must match
    (all |(let [[k v] $]
            (= (combo k) v))
         (pairs case-pattern))))

(defn sample-combinations
  "Sample N combinations from array, always including ensured-cases.
   Returns sampled array."
  [combinations sample-size &opt ensured-cases]
  (def ensured-cases (or ensured-cases @[]))
  (if (<= (length combinations) sample-size)
    combinations
    (do
      # Separate ensured and non-ensured
      (def ensured @[])
      (def non-ensured @[])
      (each combo combinations
        (if (some |(combo-matches-case? combo $) ensured-cases)
          (array/push ensured combo)
          (array/push non-ensured combo)))

      # Sample from non-ensured to fill remaining slots
      (def remaining-slots (- sample-size (length ensured)))
      (def sampled @[;ensured])

      (when (and (> remaining-slots 0) (> (length non-ensured) 0))
        # Random sampling - shuffle and take first N
        (def shuffled (array/slice non-ensured))
        (for i 0 (min remaining-slots (length shuffled))
          (def j (+ i (math/floor (* (math/random) (- (length shuffled) i)))))
          (def tmp (shuffled i))
          (put shuffled i (shuffled j))
          (put shuffled j tmp)
          (array/push sampled (shuffled i))))

      sampled)))

(defn should-skip-combo?
  "Check if combo should be skipped based on skip-cases."
  [combo skip-cases]
  (some |(combo-matches-case? combo (if (tuple? $) (first $) $))
        skip-cases))

(defn get-skip-reason
  "Get skip reason for combo from skip-cases."
  [combo skip-cases]
  (each case skip-cases
    (def pattern (if (tuple? case) (first case) case))
    (def reason (if (tuple? case) (get case 1) nil))
    (when (combo-matches-case? combo pattern)
      (break reason)))
  nil)

(defn is-expected-fail?
  "Check if combo is expected to fail."
  [combo fail-cases]
  (some |(combo-matches-case? combo (if (tuple? $) (first $) $))
        fail-cases))

(defn get-fail-reason
  "Get expected fail reason for combo."
  [combo fail-cases]
  (each case fail-cases
    (def pattern (if (tuple? case) (first case) case))
    (def reason (if (tuple? case) (get case 1) nil))
    (when (combo-matches-case? combo pattern)
      (break reason)))
  nil)

#
# Snapshot for mutation detection
#

(defn snapshot-combo
  "Create a JDN snapshot of combo values for mutation detection."
  [combo]
  (jdn/encode combo))

(defn check-mutation
  "Check if combo was mutated. Returns nil if ok, error message if mutated."
  [before-snapshot combo]
  (def after-snapshot (jdn/encode combo))
  (when (not= before-snapshot after-snapshot)
    (string "Matrix value mutation detected! Before: " before-snapshot " After: " after-snapshot)))

#
# Matrix sample parsing
#

(defn parse-matrix-sample
  "Parse :matrix-sample value into a table with :global and :per-matrix.
   Supports:
   - String '5' -> {:global 5}
   - String 'TestA:10,TestB:20' -> {:per-matrix {'TestA' 10 'TestB' 20}}
   - Integer: {:global N}
   - {:global N :per-matrix {'TestName' M ...}}
   Returns nil if sample-value is nil."
  [sample-value]
  (when sample-value
    (cond
      (string? sample-value)
      (do
        (def result @{:per-matrix @{}})
        # Check if it's just a number (global)
        (def global-num (scan-number sample-value))
        (if global-num
          (put result :global global-num)
          # Parse per-matrix specs like "TestA:10,TestB:20"
          (each spec (string/split "," sample-value)
            (def parts (string/split ":" spec 0 2))
            (when (= (length parts) 2)
              (def name (string/trim (parts 0)))
              (def count (scan-number (string/trim (parts 1))))
              (when (and name count)
                (put (result :per-matrix) name count)))))
        result)

      (number? sample-value)
      @{:global sample-value :per-matrix @{}}

      (table? sample-value)
      (do
        (def result @{:global (sample-value :global) :per-matrix @{}})
        (when-let [pm (sample-value :per-matrix)]
          (put result :per-matrix (table ;(kvs pm))))
        result)

      (struct? sample-value)
      (do
        (def result @{:global (sample-value :global) :per-matrix @{}})
        (when-let [pm (sample-value :per-matrix)]
          (put result :per-matrix (table ;(kvs pm))))
        result)

      nil)))

(defn get-sample-size-for-test
  "Get the sample size for a specific test based on matrix-sample config.
   Returns nil if no sampling should occur."
  [test-name sample-config]
  (when sample-config
    # Check per-matrix first
    (def per-matrix (sample-config :per-matrix))
    (var found-size nil)
    (when per-matrix
      (each [name size] (pairs per-matrix)
        (when (string/find name test-name)
          (set found-size size)
          (break))))
    # Return found size or fall back to global
    (or found-size (sample-config :global))))

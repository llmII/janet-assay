
# Table of Contents

1.  [Overview](#org0123d57)
2.  [Status](#orgb223a29)
3.  [Quick Start](#org80863de)
    1.  [Installation](#org79b6634)
    2.  [Basic Usage](#org258e898)
4.  [Test Types](#org9be9807)
    1.  [Simple Tests](#orga1fb35c)
    2.  [Matrix Tests](#orga07e4eb)
        1.  [Matrix Options](#orgd8ea7b6)
    3.  [Coordinated Tests](#org6694e69)
        1.  [Coordinated Options](#org1a982e6)
5.  [Test Body Bindings](#org8dba8c6)
    1.  [All Test Types](#orgfb868e7)
    2.  [Matrix Tests](#org311a4e1)
    3.  [Coordinated Tests](#org338148b)
6.  [Harness (Setup/Teardown)](#org7d3be46)
7.  [CLI Reference](#org68e121d)
8.  [Filtering](#orgb557360)
9.  [Verbosity Levels](#org54602c7)
10. [Memory Tracking](#orge3cc4dd)
11. [Architecture](#orgcd88c9f)
    1.  [Subprocess Isolation](#orgf6710d0)
    2.  [Wire Protocol](#org8a380f4)
    3.  [Directory Structure](#orgbe1d2dd)
12. [BEJ Symlink Configuration](#org8db5ec8)
13. [Examples](#orgf4e8100)
14. [Design Principles](#org460b006)
    1.  [No Global State](#orgb4644b1)
    2.  [Macro Hygiene](#org2bc9f54)
    3.  [Matrix Value Immutability](#org8a2b9fc)
15. [Self-Testing](#org10db0b4)
16. [Roadmap & Contributing](#org9acc235)
    1.  [Areas Seeking Help](#org9a42618)
        1.  [Core Framework](#org90daee6)
        2.  [Tooling](#org828e7fc)
    2.  [How to Contribute](#org2c3bce1)
17. [Acknowledgments](#org6417c75)
18. [License](#org583c876)



<a id="org0123d57"></a>

# Overview

janet-assay is an ambitious testing framework for Janet that supports
sophisticated testing patterns beyond simple unit tests:

-   **Matrix Testing**: Generate test combinations from parameter matrices
-   **Coordinated Tests**: Server/client patterns with emit/await signaling
-   **Subprocess Isolation**: Each suite runs in its own subprocess
-   **Parallel Execution**: Run tests across fibers, threads, or subprocesses
-   **Flexible Output**: Configurable verbosity with display groups
-   **Production Ready**: BEJ symlink config, JSON output, filtering


<a id="orgb223a29"></a>

# Status

**Experimental** - The framework is functional and used in production by
[jsec](https://github.com/llmII/jsec) (a Janet security/cryptography project), but internals may change.

**What is stable:**

-   Test definition API (`def-suite`, `def-test`, `:type`, `:matrix`,
    `:coordinated`)
-   Test body semantics (harness, skip/fail cases, timeout, etc.)
-   Basic runner invocation patterns

**What may change:**

-   Runner CLI arguments and output formatting
-   Internal wire protocol and worker architecture
-   JSON output schema
-   Some advanced filtering syntax details

We recommend pinning to a specific commit if stability is critical.


<a id="org80863de"></a>

# Quick Start


<a id="org79b6634"></a>

## Installation

janet-assay is designed to be included as a sub-project within your Janet
project.


<a id="org258e898"></a>

## Basic Usage

    # suites/unit/suite-example.janet
    (import assay :prefix "")
    
    (def-suite :name "Example Tests"
    
      (def-test "simple test"
        (assert (= 4 (+ 2 2))))
    
      (def-test "matrix test"
        :type :matrix
        :matrix {:a [1 2] :b [3 4]}
        (assert (< a b))))

    # test/runner.janet
    (import ../assay :prefix "")
    
    (def-runner
      :name "My Test Runner"
      :suites-dir "../suites"
      :env-prefix "MYTEST")

Run tests:

    janet test/runner.janet
    janet test/runner.janet -v      # verbosity level 1
    janet test/runner.janet -vvv    # verbosity level 3
    janet test/runner.janet --help  # show all options


<a id="org9be9807"></a>

# Test Types


<a id="orga1fb35c"></a>

## Simple Tests

Basic tests with assertions:

    (def-test "addition"
      (assert (= 4 (+ 2 2))))
    
    (def-test "expected to fail"
      :expected-fail "this test intentionally errors"
      (error "expected error"))
    
    (def-test "skipped test"
      :skip-reason "not implemented"
      (assert false))


<a id="orga07e4eb"></a>

## Matrix Tests

Generate combinations from all matrix values:

    (def-test "connection test"
      :type :matrix
      :matrix {:protocol [:tcp :unix]
               :ssl [:on :off]}
      # Generates 4 combos: tcp/on, tcp/off, unix/on, unix/off
      # Variables 'protocol' and 'ssl' are bound in test body
      (test-connection protocol ssl))


<a id="orgd8ea7b6"></a>

### Matrix Options

<table border="2" cellspacing="0" cellpadding="6" rules="groups" frame="hsides">


<colgroup>
<col  class="org-left" />

<col  class="org-left" />
</colgroup>
<thead>
<tr>
<th scope="col" class="org-left">Option</th>
<th scope="col" class="org-left">Description</th>
</tr>
</thead>
<tbody>
<tr>
<td class="org-left">:skip-cases</td>
<td class="org-left">Combos to skip: <code>[{:key val} "reason"]</code></td>
</tr>

<tr>
<td class="org-left">:fail-cases</td>
<td class="org-left">Combos expected to fail</td>
</tr>

<tr>
<td class="org-left">:ensured-cases</td>
<td class="org-left">Combos that always run (even when sampling)</td>
</tr>

<tr>
<td class="org-left">:dedup-groups</td>
<td class="org-left">Groups where value swaps are duplicates</td>
</tr>
</tbody>
</table>

    (def-test "with options"
      :type :matrix
      :matrix {:x [1 2 3] :y [1 2 3]}
      :skip-cases [{:x 1 :y 1} "same value"]
      :fail-cases [{:x 3 :y 1} "known issue"]
      :ensured-cases [{:x 1 :y 2}]
      :dedup-groups [[:x :y]]  # x=1,y=2 same as x=2,y=1
      body...)


<a id="org6694e69"></a>

## Coordinated Tests

Multiple participants with emit/await signaling:

    (def-test "server-client"
      :type :coordinated
    
      (def-test "server"
        (emit :ready "listening")
        (serve-forever))
    
      (def-test "client"
        (await :server :ready)
        (connect-and-test)))


<a id="org1a982e6"></a>

### Coordinated Options

<table border="2" cellspacing="0" cellpadding="6" rules="groups" frame="hsides">


<colgroup>
<col  class="org-left" />

<col  class="org-left" />
</colgroup>
<thead>
<tr>
<th scope="col" class="org-left">Option</th>
<th scope="col" class="org-left">Description</th>
</tr>
</thead>
<tbody>
<tr>
<td class="org-left">:count</td>
<td class="org-left">Number of participant instances (or array for matrix)</td>
</tr>

<tr>
<td class="org-left">:spawn-type</td>
<td class="org-left">:fiber, :thread, or :subprocess (or array for matrix)</td>
</tr>
</tbody>
</table>

    (def-test "load test"
      :type :coordinated
    
      (def-test "server"
        :spawn-type :subprocess
        (emit :ready)
        (serve))
    
      (def-test "client"
        :count 100
        :spawn-type :thread
        (await :server :ready)
        (run-client)))


<a id="org8dba8c6"></a>

# Test Body Bindings

Inside test bodies, these local functions are automatically bound by macros
(not exported from `assay` module):


<a id="orgfb868e7"></a>

## All Test Types

<table border="2" cellspacing="0" cellpadding="6" rules="groups" frame="hsides">


<colgroup>
<col  class="org-left" />

<col  class="org-left" />
</colgroup>
<thead>
<tr>
<th scope="col" class="org-left">Binding</th>
<th scope="col" class="org-left">Description</th>
</tr>
</thead>
<tbody>
<tr>
<td class="org-left">scratch-dir</td>
<td class="org-left"><code>(scratch-dir)</code> - returns temp directory path</td>
</tr>

<tr>
<td class="org-left">should-stop?</td>
<td class="org-left"><code>(should-stop?)</code> - true when graceful shutdown</td>
</tr>

<tr>
<td class="org-left">time-remaining</td>
<td class="org-left"><code>(time-remaining)</code> - seconds until hard kill</td>
</tr>

<tr>
<td class="org-left">log-message</td>
<td class="org-left"><code>(log-message level msg)</code> - send to runner</td>
</tr>

<tr>
<td class="org-left">report-data</td>
<td class="org-left"><code>(report-data table)</code> - send metrics</td>
</tr>
</tbody>
</table>


<a id="org311a4e1"></a>

## Matrix Tests

Matrix dimension keys become local bindings:

    :matrix {:protocol [:tcp :tls] :size [1024 4096]}
    # 'protocol' and 'size' are local vars in test body


<a id="org338148b"></a>

## Coordinated Tests

<table border="2" cellspacing="0" cellpadding="6" rules="groups" frame="hsides">


<colgroup>
<col  class="org-left" />

<col  class="org-left" />
</colgroup>
<thead>
<tr>
<th scope="col" class="org-left">Binding</th>
<th scope="col" class="org-left">Description</th>
</tr>
</thead>
<tbody>
<tr>
<td class="org-left">emit</td>
<td class="org-left"><code>(emit event &amp;opt value)</code> - signal event</td>
</tr>

<tr>
<td class="org-left">await</td>
<td class="org-left"><code>(await participant event &amp;opt timeout)</code> - wait</td>
</tr>
</tbody>
</table>


<a id="org7d3be46"></a>

# Harness (Setup/Teardown)

    (def-test "with resources"
      :harness [:server {:setup (fn [cfg ctx] (start-server cfg))
                         :close (fn [srv] (:close srv))}
                :client {:setup (fn [cfg ctx] (connect (ctx :server)))
                         :close (fn [c] (:close c))}]
      # 'server' and 'client' are bound from setup return values
      (test-with server client))


<a id="org68e121d"></a>

# CLI Reference

<table border="2" cellspacing="0" cellpadding="6" rules="groups" frame="hsides">


<colgroup>
<col  class="org-left" />

<col  class="org-left" />
</colgroup>
<thead>
<tr>
<th scope="col" class="org-left">Option</th>
<th scope="col" class="org-left">Description</th>
</tr>
</thead>
<tbody>
<tr>
<td class="org-left">-v</td>
<td class="org-left">Increase verbosity (stack: -vvv)</td>
</tr>

<tr>
<td class="org-left">&#x2013;verbosity N</td>
<td class="org-left">Set verbosity 0-6</td>
</tr>

<tr>
<td class="org-left">-f, &#x2013;filter EXPR</td>
<td class="org-left">Filter expression (see Filtering)</td>
</tr>

<tr>
<td class="org-left">&#x2013;parallel MODE:N</td>
<td class="org-left">fiber:N, thread:N, or subprocess:N</td>
</tr>

<tr>
<td class="org-left">&#x2013;timeout N</td>
<td class="org-left">Test timeout in seconds</td>
</tr>

<tr>
<td class="org-left">&#x2013;matrix-sample N</td>
<td class="org-left">Sample N combos per matrix</td>
</tr>

<tr>
<td class="org-left">&#x2013;ensured-only</td>
<td class="org-left">Run only ensured combos</td>
</tr>

<tr>
<td class="org-left">&#x2013;dry-run</td>
<td class="org-left">Show what would run</td>
</tr>

<tr>
<td class="org-left">&#x2013;list MODE</td>
<td class="org-left">List categories/suites/tests/all</td>
</tr>

<tr>
<td class="org-left">&#x2013;json FILE</td>
<td class="org-left">JSON output</td>
</tr>

<tr>
<td class="org-left">&#x2013;memory N</td>
<td class="org-left">Memory tracking verbosity 0-3</td>
</tr>

<tr>
<td class="org-left">&#x2013;show-forms</td>
<td class="org-left">Show failing assertion forms</td>
</tr>

<tr>
<td class="org-left">&#x2013;help</td>
<td class="org-left">Show all options</td>
</tr>
</tbody>
</table>


<a id="orgb557360"></a>

# Filtering

Unified filter syntax: `category/suite/test[matrix]<coordinated>`

    # Category/suite filtering
    janet runner.janet -f 'unit/*'           # all unit tests
    janet runner.janet -f 'unit/TLS*'        # TLS suites
    janet runner.janet -f '!unit/Slow*'      # skip slow tests
    
    # Matrix filtering
    janet runner.janet -f '[size=1024]'      # specific value
    janet runner.janet -f '[size=1..10]'     # range
    janet runner.janet -f '[size=1,2,4..8]'  # mixed
    
    # Coordinated params
    janet runner.janet -f '<server=2,client=4>'


<a id="org54602c7"></a>

# Verbosity Levels

<table border="2" cellspacing="0" cellpadding="6" rules="groups" frame="hsides">


<colgroup>
<col  class="org-right" />

<col  class="org-left" />
</colgroup>
<thead>
<tr>
<th scope="col" class="org-right">Level</th>
<th scope="col" class="org-left">Display</th>
</tr>
</thead>
<tbody>
<tr>
<td class="org-right">0</td>
<td class="org-left">Final summary only (default)</td>
</tr>

<tr>
<td class="org-right">1</td>
<td class="org-left">+ Suite pass/fail status</td>
</tr>

<tr>
<td class="org-right">2</td>
<td class="org-left">+ Category headers, timing, matrix counts</td>
</tr>

<tr>
<td class="org-right">3</td>
<td class="org-left">+ Suite-level details</td>
</tr>

<tr>
<td class="org-right">4</td>
<td class="org-left">+ Skip/expected-fail reasons</td>
</tr>

<tr>
<td class="org-right">5</td>
<td class="org-left">+ Individual combo results</td>
</tr>

<tr>
<td class="org-right">6</td>
<td class="org-left">+ Stack traces, failing forms</td>
</tr>
</tbody>
</table>


<a id="orge3cc4dd"></a>

# Memory Tracking

    janet runner.janet --memory 2 -v2

Memory tracking uses a native C module for cross-platform support (Linux,
BSD, macOS). Returns RSS, virtual memory, and platform-specific extras.

> **Note:** Memory tracking is experimental. Values are approximate, especially
> in parallel execution modes.


<a id="orgcd88c9f"></a>

# Architecture


<a id="orgf6710d0"></a>

## Subprocess Isolation

Suites run in separate subprocesses providing:

-   Crash isolation
-   Clean state between suites
-   Automatic resource cleanup
-   True parallelism


<a id="org8a380f4"></a>

## Wire Protocol

The wire module provides unified IPC across transport types:

-   Channels (fibers)
-   Thread channels (threads)
-   Pipes (subprocesses)
-   TCP/Unix sockets

The wire protocol uses length-prefixed JDN for reliable message framing.
This design was inspired by the [spork](https://github.com/janet-lang/spork) project's approach to IPC.


<a id="orgbe1d2dd"></a>

## Directory Structure

    project/
    ├── test/
    │   └── runner.janet
    ├── suites/
    │   ├── unit/
    │   │   └── suite-*.janet
    │   └── integration/
    │       └── suite-*.janet
    └── assay/


<a id="org8db5ec8"></a>

# BEJ Symlink Configuration

Create pre-configured runner aliases using Base64-encoded JDN in symlinks:

    # Create config
    janet runner.janet --configure-symlink "fast:verbosity=3,filter=unit/*"
    
    # Use it
    ./fast


<a id="orgf4e8100"></a>

# Examples

See `examples/` directory:

-   `basic-suite.janet` - Simple tests, expected failures, skips
-   `matrix-suite.janet` - Matrix testing with all options
-   `coordinated-suite.janet` - Server/client coordination
-   `custom-runner.janet` - Runner configuration reference


<a id="org460b006"></a>

# Design Principles


<a id="orgb4644b1"></a>

## No Global State

All state is passed explicitly via tables, closures, and config objects.
Critical for subprocess and thread safety.


<a id="org2bc9f54"></a>

## Macro Hygiene

User-visible names (`protocol`, `server`, `emit`) are bound directly.
Internal variables use `gensym`.


<a id="org8a2b9fc"></a>

## Matrix Value Immutability

Matrix values must be JDN-encodable. The framework verifies values are not
mutated during test execution. Use harness for complex objects.


<a id="org10db0b4"></a>

# Self-Testing

    cd janet-assay
    janet test/runner.janet -v


<a id="org9acc235"></a>

# Roadmap & Contributing

We welcome contributions! janet-assay is evolving rapidly, and there are several high-impact features we are looking to implement.


<a id="org9a42618"></a>

## Areas Seeking Help


<a id="org90daee6"></a>

### Core Framework

-   **Hang Detection:** Mechanism to detect true hangs (blocked on sync I/O) vs long-running tests.
-   **Dynamic Matrix Logic:** Support for function-based matrix decisions (`:skip-fn`, `:accept-fn`) to allow more complex filtering than static values.
-   **Flaky Test Detection:** Automated logic to re-run parallel failures in serial mode to distinguish concurrency bugs from logic errors.


<a id="org828e7fc"></a>

### Tooling

-   **Regression Analysis:** Standalone tool to compare two JSON output files to detect performance regressions or status changes between runs.
-   **Test Bisection:** Automated bisection to locate the specific test causing a suite hang or crash.


<a id="org2c3bce1"></a>

## How to Contribute

1.  Check existing issues.
2.  Open an issue to discuss the approach for major features.
3.  Ensure tests pass: `janet test/runner.janet`
4.  Submit a PR or patch for fossil.


<a id="org6417c75"></a>

# Acknowledgments

-   JDN utilities based on [janet-jdn](https://github.com/andrewchambers/janet-jdn) by Andrew Chambers (MIT License)
-   Wire protocol design inspired by [spork](https://github.com/janet-lang/spork)'s IPC patterns
-   Used in production by [jsec](https://github.com/llmII/jsec), a project for bringing TLS to Janet
-   The Janet Community - Your code has helped me in numerous ways, if you feel
    you've been left out of acknowledgements and should be acknowledged let me
    know and I'll rectify it accordingly.


<a id="org583c876"></a>

# License

ISC License. See LICENSE file.

The JDN module (`assay/jdn.janet`) is based on code by Andrew Chambers and
is licensed under the MIT License. See the file header for details.


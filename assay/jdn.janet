# JDN encode/decode utilities
#
# JDN (Janet Data Notation) is Janet's native data serialization format.
# These functions provide encode/decode for IPC and config storage.
#
# Based on janet-jdn by Andrew Chambers
# (https://github.com/andrewchambers/janet-jdn)
#
# MIT License
#
# Copyright (c) 2020 andrewchambers
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in
# all copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
# FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
# IN THE SOFTWARE.

(defn encode
  "Encode a Janet value as a JDN string."
  [value]
  (string/format "%j" value))

(defn decode
  "Decode a JDN string to a Janet value.
   Returns nil on parse error."
  [s]
  (def p (parser/new))
  (parser/consume p s)
  (parser/eof p)
  (when (= :error (parser/status p))
    (break nil))
  (unless (parser/has-more p)
    (break nil))
  (parser/produce p))

# Wire module - unified IPC abstraction
#
# Provides a common interface for communication across different transports:
# - pipe (for subprocesses via stdin/stdout)
# - channel (for fibers)
# - thread-channel (for threads)
# - tcp (network sockets)
# - unix (unix domain sockets)
#
# All wire objects support:
#   (:send wire data)  - send data (msg-mode: length-prefixed JDN)
#   (:recv wire)       - receive data (msg-mode: length-prefixed JDN)
#   (:close wire)      - close the wire
#   (:raw-mode wire)   - switch to raw mode (no framing)
#   (:msg-mode wire)   - switch to msg-mode (length-prefixed)

(import ./jdn)

# Wire prototype - defines the common interface
(def- wire-proto
  @{:send (fn [self data]
            ((self :_send) self data))
    :recv (fn [self]
            ((self :_recv) self))
    :close (fn [self]
             (when-let [close-fn (self :_close)]
               (close-fn self)))
    :raw-mode (fn [self]
                (put self :_mode :raw)
                self)
    :msg-mode (fn [self]
                (put self :_mode :msg)
                self)})

# Helper: Write length-prefixed message to file handle
(defn- write-msg-to-file [f msg]
  (def len (length msg))
  (def header (buffer/new 4))
  (buffer/push-byte header (band len 0xff))
  (buffer/push-byte header (band (brshift len 8) 0xff))
  (buffer/push-byte header (band (brshift len 16) 0xff))
  (buffer/push-byte header (band (brshift len 24) 0xff))
  (file/write f header)
  (file/write f msg)
  (file/flush f))

# Helper: Read length-prefixed message from file handle
(defn- read-msg-from-file [f]
  (def header (file/read f 4))
  (when (and header (= (length header) 4))
    (def [b0 b1 b2 b3] header)
    (def len (+ b0 (* b1 0x100) (* b2 0x10000) (* b3 0x1000000)))
    (def data (file/read f len))
    (when (and data (= (length data) len))
      (string data))))

# Helper: Write length-prefixed message to stream
(defn- write-msg-to-stream [s msg]
  (def len (length msg))
  (def header (buffer/new 4))
  (buffer/push-word header len)
  (:write s header)
  (:write s msg))

# Helper: Read length-prefixed message from stream
(defn- read-msg-from-stream [s]
  (def header @"")
  (unless (:chunk s 4 header)
    (break nil))
  (def [b0 b1 b2 b3] header)
  (def len (+ b0 (* b1 0x100) (* b2 0x10000) (* b3 0x1000000)))
  (def data @"")
  (unless (:chunk s len data)
    (break nil))
  (string data))

# Pipe wire (for subprocesses via stdin/stdout using file handles)
(defn- make-pipe-wire [in-handle out-handle]
  (def wire
    @{:_mode :msg
      :_in in-handle
      :_out out-handle
      :_send (fn [self data]
               (def encoded (jdn/encode data))
               (if (= (self :_mode) :msg)
                 (write-msg-to-file (self :_out) encoded)
                 (do
                   (file/write (self :_out) encoded)
                   (file/write (self :_out) "\n")
                   (file/flush (self :_out)))))
      :_recv (fn [self]
               (if (= (self :_mode) :msg)
                 (when-let [data (read-msg-from-file (self :_in))]
                   (jdn/decode data))
                 (when-let [line (file/read (self :_in) :line)]
                   (jdn/decode (string/trimr line)))))
      :_close (fn [self]
                # Don't close stdin/stdout
                nil)})
  (table/setproto wire wire-proto))

# Stream wire (for subprocess pipes that are streams, tcp, unix)
(defn- make-stream-wire [in-stream out-stream]
  (def wire
    @{:_mode :msg
      :_in in-stream
      :_out (or out-stream in-stream)
      :_send (fn [self data]
               (def encoded (jdn/encode data))
               (if (= (self :_mode) :msg)
                 (write-msg-to-stream (self :_out) encoded)
                 (:write (self :_out) encoded)))
      :_recv (fn [self]
               (if (= (self :_mode) :msg)
                 (when-let [data (read-msg-from-stream (self :_in))]
                   (jdn/decode data))
                 (jdn/decode (:read (self :_in) :all))))
      :_close (fn [self]
                (:close (self :_in))
                (when (not= (self :_in) (self :_out))
                  (:close (self :_out))))})
  (table/setproto wire wire-proto))

# Channel wire (for fibers)
(defn- make-channel-wire [ch-in &opt ch-out]
  (def wire
    @{:_mode :msg
      :_ch-in ch-in
      :_ch-out (or ch-out ch-in)
      :_send (fn [self data]
               (ev/give (self :_ch-out) data))
      :_recv (fn [self]
               (ev/take (self :_ch-in)))
      :_close (fn [self]
                (ev/chan-close (self :_ch-in))
                (when (not= (self :_ch-in) (self :_ch-out))
                  (ev/chan-close (self :_ch-out))))})
  (table/setproto wire wire-proto))

# Thread channel wire (for threads)
(defn- make-thread-channel-wire [tc-in &opt tc-out]
  (def wire
    @{:_mode :msg
      :_tc-in tc-in
      :_tc-out (or tc-out tc-in)
      :_send (fn [self data]
               (ev/give (self :_tc-out) data))
      :_recv (fn [self]
               (ev/take (self :_tc-in)))
      :_close (fn [self]
                # Thread channels don't have explicit close
                nil)})
  (table/setproto wire wire-proto))

(defn connect
  ``Create a wire connection of the specified type.
   
   Types and arguments:
   - :pipe [in-file out-file] - file handles (stdin/stdout)
   - :stream [in-stream out-stream] - Janet streams
   - :channel [ch] or [ch-in ch-out] - fiber channel(s)
   - :thread-channel [tc] or [tc-in tc-out] - thread channel(s)
   - :tcp [host port] - TCP socket (connects to host:port)
   - :unix [path] - Unix socket (connects to path)
   
   Returns a wire object with methods:
   - (:send wire data) - send data
   - (:recv wire) - receive data
   - (:close wire) - close connection
   - (:raw-mode wire) - switch to raw mode
   - (:msg-mode wire) - switch to msg-mode``
  [wire-type & args]
  (case wire-type
    :pipe (make-pipe-wire ;args)
    :stream (make-stream-wire ;args)
    :channel (make-channel-wire ;args)
    :thread-channel (make-thread-channel-wire ;args)
    :tcp (let [[host port] args
               conn (net/connect host port)]
           (make-stream-wire conn conn))
    :unix (let [[path] args
                conn (net/connect :unix path)]
            (make-stream-wire conn conn))
    (errorf "unknown wire type: %v" wire-type)))

(defn wrap-connection
  "Wrap an existing connection as a wire.
   Used for connections from net/accept."
  [conn]
  (make-stream-wire conn conn))

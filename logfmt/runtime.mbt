///|
/// Configuration for the logfmt formatter runtime.
pub struct LogfmtOptions {
  /// Capacity of the bounded record queue used by the hot path.
  record_queue_capacity : Int32
  /// Capacity of the dedicated control queue used by `flush` and `shutdown`.
  control_queue_capacity : Int32
  /// Capacity of the acknowledgement queue paired with the control queue.
  ack_queue_capacity : Int32
  /// Buffer size used by the background `BufferedWriter`.
  writer_buffer_size : Int32
  /// Timeout used by `LogfmtRuntime::flush` and `LogfmtRuntime::shutdown` while
  /// waiting for a writer acknowledgement.
  command_timeout_ms : Int32
  /// Timeout used by `with_logfmt_*` helpers when they attempt protected
  /// shutdown during scope exit.
  shutdown_timeout_ms : Int32
}

///|
/// Snapshot of runtime health counters.
#derive(Debug)
pub struct LogfmtStats {
  /// Records dropped because the runtime stopped accepting or the queue filled.
  dropped_records : Int32
  /// Writer failures observed by flush or shutdown.
  writer_errors : Int32
  /// Current count of started spans that have not been closed yet.
  unclosed_spans : Int32
}

///|
#deprecated
#doc(hidden)
pub extend LogfmtStats with Debug::{to_repr}

///|
/// Errors raised by `LogfmtRuntime::flush` and `LogfmtRuntime::shutdown`.
#derive(Debug)
pub suberror LogfmtRuntimeError {
  WriterFailed(String)
  ChannelClosed(String)
  TimedOut(String)
}

///|
#deprecated
#doc(hidden)
pub extend LogfmtRuntimeError with Debug::{to_repr}

///|
/// Errors raised by `with_logfmt_*` helpers when both user code and shutdown
/// fail.
#derive(Debug)
pub suberror LogfmtHelperError {
  UserAndShutdownFailed(Error, LogfmtRuntimeError)
}

///|
#deprecated
#doc(hidden)
pub extend LogfmtHelperError with Debug::{to_repr}

///|
priv enum ControlCommand {
  Flush(Int64)
  Shutdown(Int64)
}

///|
priv enum RuntimeAck {
  Ok(Int64)
  Failed(Int64, String)
}

///|
priv enum ShutdownState {
  Running
  ShuttingDown(Int64)
  Succeeded
  FailedState(LogfmtRuntimeError)
}

///|
priv struct LogfmtSubscriber {
  record_queue : @aqueue.Queue[String]
  wake_queue : @aqueue.Queue[Unit]
  accepting : Ref[Bool]
  dropped_records : Ref[Int32]
  open_spans : Ref[Set[@tracing.SpanRef]]
  unclosed_spans : Ref[Int32]
}

///|
fn append_hex4(builder : StringBuilder, value : Int32) -> Unit {
  let digits = "0123456789abcdef"
  builder.write_char(digits[(value >> 12) & 0xF].to_int().unsafe_to_char())
  builder.write_char(digits[(value >> 8) & 0xF].to_int().unsafe_to_char())
  builder.write_char(digits[(value >> 4) & 0xF].to_int().unsafe_to_char())
  builder.write_char(digits[value & 0xF].to_int().unsafe_to_char())
}

///|
fn append_hex(builder : StringBuilder, value : Int32) -> Unit {
  let digits = "0123456789abcdef"
  let mut wrote = false
  for shift in [20, 16, 12, 8, 4, 0] {
    let digit = (value >> shift) & 0xF
    if wrote || digit != 0 || shift == 0 {
      builder.write_char(digits[digit].to_int().unsafe_to_char())
      wrote = true
    }
  }
}

///|
fn append_logfmt_string(builder : StringBuilder, value : String) -> Unit {
  builder.write_char('"')
  for ch in value {
    match ch {
      '"' => builder.write_string("\\\"")
      '\\' => builder.write_string("\\\\")
      '\n' => builder.write_string("\\n")
      '\r' => builder.write_string("\\r")
      '\t' => builder.write_string("\\t")
      '\u0008' => builder.write_string("\\b")
      '\u000c' => builder.write_string("\\f")
      ch if ch.to_int() < 0x20 => {
        builder.write_string("\\u")
        append_hex4(builder, ch.to_int())
      }
      ch => builder.write_char(ch)
    }
  }
  builder.write_char('"')
}

///|
fn level_name(level : @tracing.Level) -> String {
  match level {
    Trace => "trace"
    Debug => "debug"
    Info => "info"
    Warn => "warn"
    Error => "error"
  }
}

///|
fn status_name(status : @tracing.SpanStatus) -> String {
  match status {
    Ok => "ok"
    Error => "error"
    Cancelled => "cancelled"
  }
}

///|
fn append_pair_prefix(builder : StringBuilder, wrote_before : Bool) -> Unit {
  if wrote_before {
    builder.write_char(' ')
  }
}

///|
fn append_text_pair(
  builder : StringBuilder,
  key : String,
  value : String,
  wrote_before : Bool,
) -> Bool {
  append_pair_prefix(builder, wrote_before)
  builder.write_string(key)
  builder.write_char('=')
  append_logfmt_string(builder, value)
  true
}

///|
fn is_field_name_char(ch : Char) -> Bool {
  let code = ch.to_int()
  (code >= 'a'.to_int() && code <= 'z'.to_int()) ||
  (code >= 'A'.to_int() && code <= 'Z'.to_int()) ||
  (code >= '0'.to_int() && code <= '9'.to_int()) ||
  ch == '.' ||
  ch == '-'
}

///|
fn append_field_name(builder : StringBuilder, name : String) -> Unit {
  if name == "" {
    builder.write_string("_empty")
    return
  }
  for ch in name {
    if is_field_name_char(ch) {
      builder.write_char(ch)
    } else if ch == '_' {
      builder.write_string("__")
    } else {
      builder.write_string("_u")
      append_hex(builder, ch.to_int())
      builder.write_char('_')
    }
  }
}

///|
fn append_double(builder : StringBuilder, value : Double) -> Unit {
  if value.is_nan() || value.is_inf() {
    builder.write_string("null")
  } else {
    builder.write_object(value)
  }
}

///|
fn append_value(builder : StringBuilder, value : @tracing.Value) -> Unit {
  match value {
    Null => builder.write_string("null")
    Bool(value) => builder.write_string(if value { "true" } else { "false" })
    Int(value) => builder.write_object(value)
    Int64(value) => builder.write_string(value.to_string())
    UInt(value) => builder.write_object(value)
    UInt64(value) => builder.write_string(value.to_string())
    Double(value) => append_double(builder, value)
    String(value) => append_logfmt_string(builder, value)
    Bytes(value) => append_logfmt_string(builder, @base64.encode(value[:]))
    Array(values) =>
      append_logfmt_string(builder, @tracing.Array(values).to_json_string())
    Object(entries) =>
      append_logfmt_string(builder, @tracing.Object(entries).to_json_string())
  }
}

///|
fn append_fields(
  builder : StringBuilder,
  fields : ArrayView[@tracing.Field],
  wrote_before : Bool,
) -> Bool {
  let mut wrote = wrote_before
  for field in fields {
    append_pair_prefix(builder, wrote)
    builder.write_string("field.")
    append_field_name(builder, field.name)
    builder.write_char('=')
    append_value(builder, field.value)
    wrote = true
  }
  wrote
}

///|
fn append_metadata_fields(
  builder : StringBuilder,
  metadata : @tracing.Metadata,
  wrote_before : Bool,
) -> Bool {
  let mut wrote = wrote_before
  wrote = append_text_pair(builder, "level", level_name(metadata.level), wrote)
  wrote = append_text_pair(builder, "name", metadata.name, wrote)
  wrote = append_text_pair(builder, "target", metadata.target, wrote)
  append_text_pair(builder, "loc", metadata.loc.to_string(), wrote)
}

///|
fn encode_span_start(record : @tracing.SpanStart) -> String {
  let builder = StringBuilder()
  let mut wrote = false
  wrote = append_text_pair(builder, "kind", "span_start", wrote)
  wrote = append_text_pair(
    builder,
    "trace_id",
    record.span.trace_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(
    builder,
    "span_id",
    record.span.span_id.to_hex(),
    wrote,
  )
  if record.parent is Some(parent) {
    wrote = append_text_pair(
      builder,
      "parent_span_id",
      parent.span_id.to_hex(),
      wrote,
    )
  }
  wrote = append_metadata_fields(builder, record.metadata, wrote)
  ignore(append_fields(builder, record.fields[:], wrote))
  builder.to_string()
}

///|
fn encode_span_record(record : @tracing.SpanRecord) -> String {
  let builder = StringBuilder()
  let mut wrote = false
  wrote = append_text_pair(builder, "kind", "span_record", wrote)
  wrote = append_text_pair(
    builder,
    "trace_id",
    record.span.trace_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(
    builder,
    "span_id",
    record.span.span_id.to_hex(),
    wrote,
  )
  ignore(append_fields(builder, record.fields[:], wrote))
  builder.to_string()
}

///|
fn encode_event(record : @tracing.EventRecord) -> String {
  let builder = StringBuilder()
  let mut wrote = false
  wrote = append_text_pair(builder, "kind", "event", wrote)
  wrote = append_text_pair(builder, "trace_id", record.trace_id.to_hex(), wrote)
  if record.span is Some(span) {
    wrote = append_text_pair(builder, "span_id", span.span_id.to_hex(), wrote)
  }
  wrote = append_metadata_fields(builder, record.metadata, wrote)
  if record.message is Some(message) {
    wrote = append_text_pair(builder, "message", message, wrote)
  }
  ignore(append_fields(builder, record.fields[:], wrote))
  builder.to_string()
}

///|
fn encode_span_end(record : @tracing.SpanEnd) -> String {
  let builder = StringBuilder()
  let mut wrote = false
  wrote = append_text_pair(builder, "kind", "span_end", wrote)
  wrote = append_text_pair(
    builder,
    "trace_id",
    record.span.trace_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(
    builder,
    "span_id",
    record.span.span_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(builder, "status", status_name(record.status), wrote)
  if record.error is Some(text) {
    wrote = append_text_pair(builder, "error", text, wrote)
  }
  ignore(wrote)
  builder.to_string()
}

///|
fn encode_span_link(record : @tracing.SpanLink) -> String {
  let builder = StringBuilder()
  let mut wrote = false
  wrote = append_text_pair(builder, "kind", "span_link", wrote)
  wrote = append_text_pair(
    builder,
    "trace_id",
    record.span.trace_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(
    builder,
    "span_id",
    record.span.span_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(
    builder,
    "follows_from_trace_id",
    record.follows_from.trace_id.to_hex(),
    wrote,
  )
  wrote = append_text_pair(
    builder,
    "follows_from_span_id",
    record.follows_from.span_id.to_hex(),
    wrote,
  )
  ignore(wrote)
  builder.to_string()
}

///|
fn LogfmtSubscriber::notify(self : LogfmtSubscriber) -> Unit {
  ignore(self.wake_queue.try_put(())) catch {
    _ => ()
  }
}

///|
fn LogfmtSubscriber::enqueue(self : LogfmtSubscriber, line : String) -> Unit {
  if !self.accepting.val {
    self.dropped_records.val += 1
    return
  }
  let accepted = self.record_queue.try_put(line) catch { _ => false }
  if accepted {
    self.notify()
  } else {
    self.dropped_records.val += 1
  }
}

///|
impl @tracing.Subscriber for LogfmtSubscriber with fn on_span_start(
  self,
  record,
) {
  self.open_spans.val.insert(record.span)
  self.unclosed_spans.val = self.open_spans.val.length()
  self.enqueue(encode_span_start(record))
}

///|
impl @tracing.Subscriber for LogfmtSubscriber with fn on_span_record(
  self,
  record,
) {
  self.enqueue(encode_span_record(record))
}

///|
impl @tracing.Subscriber for LogfmtSubscriber with fn on_event(self, record) {
  self.enqueue(encode_event(record))
}

///|
impl @tracing.Subscriber for LogfmtSubscriber with fn on_span_end(self, record) {
  self.open_spans.val.remove(record.span)
  self.unclosed_spans.val = self.open_spans.val.length()
  self.enqueue(encode_span_end(record))
}

///|
impl @tracing.Subscriber for LogfmtSubscriber with fn on_span_link(self, record) {
  self.enqueue(encode_span_link(record))
}

///|
fn remember_writer_error(
  accepting : Ref[Bool],
  writer_errors : Ref[Int32],
  writer_error_text : Ref[String?],
  err : Error,
) -> Unit {
  writer_errors.val += 1
  accepting.val = false
  if writer_error_text.val is None {
    let cause = for cause = err {
      match cause {
        @io.WriterError::TransportError(inner, ..) => continue inner
        _ => break cause
      }
    }
    writer_error_text.val = Some(cause.to_string())
  }
}

///|
async fn drain_records(
  record_queue : @aqueue.Queue[String],
  buffered : @io.BufferedWriter[&@io.BinaryWriter],
  accepting : Ref[Bool],
  writer_errors : Ref[Int32],
  writer_error_text : Ref[String?],
) -> Unit {
  for ;; {
    let item = record_queue.try_get() catch { _ => None }
    match item {
      Some(line) =>
        if writer_error_text.val is None {
          try {
            buffered.write(@utf8.encode(line))
            buffered.write(b"\n")
          } catch {
            err =>
              remember_writer_error(
                accepting, writer_errors, writer_error_text, err,
              )
          }
        }
      None => break
    }
  }
}

///|
async fn flush_buffered(
  buffered : @io.BufferedWriter[&@io.BinaryWriter],
  accepting : Ref[Bool],
  writer_errors : Ref[Int32],
  writer_error_text : Ref[String?],
) -> String? {
  if writer_error_text.val is Some(text) {
    return Some(text)
  }
  buffered.flush() catch {
    err =>
      remember_writer_error(accepting, writer_errors, writer_error_text, err)
  }
  writer_error_text.val
}

///|
async fn ack_result(
  ack_queue : @aqueue.Queue[RuntimeAck],
  wake_queue : @aqueue.Queue[Unit],
  id : Int64,
  error_text : String?,
) -> Unit {
  let ack = match error_text {
    Some(text) => Failed(id, text)
    None => Ok(id)
  }
  ack_queue.put(ack) catch {
    _ => ()
  }
  ignore(wake_queue.try_put(())) catch {
    _ => ()
  }
}

///|
async fn writer_loop(
  writer : &@io.BinaryWriter,
  options : LogfmtOptions,
  record_queue : @aqueue.Queue[String],
  control_queue : @aqueue.Queue[ControlCommand],
  ack_queue : @aqueue.Queue[RuntimeAck],
  wake_queue : @aqueue.Queue[Unit],
  accepting : Ref[Bool],
  writer_errors : Ref[Int32],
  writer_error_text : Ref[String?],
  open_spans : Ref[Set[@tracing.SpanRef]],
  unclosed_spans : Ref[Int32],
) -> Unit {
  let buffered = @io.BufferedWriter(writer, size=options.writer_buffer_size)
  for ;; {
    wake_queue.get() catch {
      _ => break
    }
    let mut should_stop = false
    for ;; {
      let control = control_queue.try_get() catch { _ => None }
      match control {
        Some(Flush(id)) => {
          drain_records(
            record_queue, buffered, accepting, writer_errors, writer_error_text,
          )
          let error_text = flush_buffered(
            buffered, accepting, writer_errors, writer_error_text,
          )
          ack_result(ack_queue, wake_queue, id, error_text)
        }
        Some(Shutdown(id)) => {
          drain_records(
            record_queue, buffered, accepting, writer_errors, writer_error_text,
          )
          let error_text = flush_buffered(
            buffered, accepting, writer_errors, writer_error_text,
          )
          unclosed_spans.val = open_spans.val.length()
          ack_result(ack_queue, wake_queue, id, error_text)
          should_stop = true
          break
        }
        None => ()
      }
      if should_stop {
        break
      }
      let item = record_queue.try_get() catch { _ => None }
      match item {
        Some(line) =>
          if writer_error_text.val is None {
            try {
              buffered.write(@utf8.encode(line))
              buffered.write(b"\n")
            } catch {
              err =>
                remember_writer_error(
                  accepting, writer_errors, writer_error_text, err,
                )
            }
          }
        None => break
      }
    }
    if should_stop {
      break
    }
  }
}

///|
fn shutdown_timeout_message(timeout_ms : Int32) -> String {
  "shutdown timed out after \{timeout_ms.to_string()}ms"
}

///|
async fn protected_shutdown(runtime : LogfmtRuntime) -> Unit nocancel {
  let result : Unit? = @async.protect_from_cancel(() => {
    @async.with_timeout_opt(runtime.shutdown_timeout_ms, () => {
      runtime.shutdown()
    })
  })
  if result is None {
    raise TimedOut(shutdown_timeout_message(runtime.shutdown_timeout_ms))
  }
}

///|
fn runtime_error_of_error(err : Error) -> LogfmtRuntimeError? {
  match err {
    WriterFailed(text) => Some(WriterFailed(text))
    ChannelClosed(text) => Some(ChannelClosed(text))
    TimedOut(text) => Some(TimedOut(text))
    _ => None
  }
}

///|
/// Background logfmt runtime used by the formatter package.
pub struct LogfmtRuntime {
  priv dispatch : @tracing.Dispatch
  priv control_queue : @aqueue.Queue[ControlCommand]
  priv ack_queue : @aqueue.Queue[RuntimeAck]
  priv wake_queue : @aqueue.Queue[Unit]
  priv control_gate : @async.Semaphore
  priv next_command_id : Ref[Int64]
  priv dropped_records : Ref[Int32]
  priv writer_errors : Ref[Int32]
  priv unclosed_spans : Ref[Int32]
  priv accepting : Ref[Bool]
  priv shutdown_state : Ref[ShutdownState]
  priv command_timeout_ms : Int32
  priv shutdown_timeout_ms : Int32
}

///|
pub impl Default for LogfmtOptions with fn default() {
  {
    record_queue_capacity: 8192,
    control_queue_capacity: 8,
    ack_queue_capacity: 8,
    writer_buffer_size: 16 * 1024,
    command_timeout_ms: 2000,
    shutdown_timeout_ms: 2000,
  }
}

///|
#deprecated
#doc(hidden)
pub extend LogfmtOptions with Default::{default}

///|
/// Create formatter options explicitly.
pub fn LogfmtOptions::new(
  record_queue_capacity~ : Int32 = 8192,
  control_queue_capacity~ : Int32 = 8,
  ack_queue_capacity~ : Int32 = 8,
  writer_buffer_size~ : Int32 = 16 * 1024,
  command_timeout_ms~ : Int32 = 2000,
  shutdown_timeout_ms~ : Int32 = 2000,
) -> LogfmtOptions {
  {
    record_queue_capacity,
    control_queue_capacity,
    ack_queue_capacity,
    writer_buffer_size,
    command_timeout_ms,
    shutdown_timeout_ms,
  }
}

///|
fn next_command_id(counter : Ref[Int64]) -> Int64 {
  counter.val += 1L
  counter.val
}

///|
async fn LogfmtRuntime::await_shutdown_ack(
  self : LogfmtRuntime,
  id : Int64,
) -> Unit {
  self.await_ack_bounded(id, "shutdown") catch {
    WriterFailed(text) => {
      let err = WriterFailed(text)
      self.shutdown_state.val = FailedState(err)
      raise err
    }
    ChannelClosed(text) => {
      let err = ChannelClosed(text)
      self.shutdown_state.val = FailedState(err)
      raise err
    }
    TimedOut(text) => raise TimedOut(text)
    err => raise err
  }
  self.shutdown_state.val = Succeeded
}

///|
async fn[X] LogfmtRuntime::with_control_gate(
  self : LogfmtRuntime,
  f : async () -> X,
) -> X {
  self.control_gate.acquire()
  defer self.control_gate.release()
  f()
}

///|
async fn LogfmtRuntime::await_ack(self : LogfmtRuntime, id : Int64) -> Unit {
  for ;; {
    let ack = self.ack_queue.get() catch {
      _ => raise ChannelClosed("ack queue closed")
    }
    match ack {
      Ok(ack_id) if ack_id == id => return
      Failed(ack_id, text) if ack_id == id => raise WriterFailed(text)
      _ => ()
    }
  }
}

///|
async fn LogfmtRuntime::await_ack_bounded(
  self : LogfmtRuntime,
  id : Int64,
  command : String,
) -> Unit {
  let result : Unit? = @async.with_timeout_opt(self.command_timeout_ms, () => {
    self.await_ack(id)
  }) catch {
    WriterFailed(text) => raise WriterFailed(text)
    ChannelClosed(text) => raise ChannelClosed(text)
    TimedOut(text) => raise TimedOut(text)
    err => raise err
  }
  if result is None {
    raise TimedOut(
      "\{command} timed out after \{self.command_timeout_ms.to_string()}ms",
    )
  }
}

///|
/// Start a background logfmt runtime inside an existing task group.
pub fn LogfmtRuntime::start_in(
  group : @async.TaskGroup,
  writer : &@io.BinaryWriter,
  options~ : LogfmtOptions = Default::default(),
) -> LogfmtRuntime {
  guard options.record_queue_capacity > 0 else {
    abort("LogfmtOptions.record_queue_capacity must be positive")
  }
  guard options.control_queue_capacity > 0 else {
    abort("LogfmtOptions.control_queue_capacity must be positive")
  }
  guard options.ack_queue_capacity > 0 else {
    abort("LogfmtOptions.ack_queue_capacity must be positive")
  }
  guard options.writer_buffer_size > 0 else {
    abort("LogfmtOptions.writer_buffer_size must be positive")
  }
  guard options.command_timeout_ms > 0 else {
    abort("LogfmtOptions.command_timeout_ms must be positive")
  }
  guard options.shutdown_timeout_ms > 0 else {
    abort("LogfmtOptions.shutdown_timeout_ms must be positive")
  }
  let record_queue = @async.Queue(kind=Blocking(options.record_queue_capacity))
  let control_queue = @async.Queue(
    kind=Blocking(options.control_queue_capacity),
  )
  let ack_queue = @async.Queue(kind=Blocking(options.ack_queue_capacity))
  let wake_queue = @async.Queue(kind=DiscardLatest(1))
  let dropped_records = Ref(0)
  let writer_errors = Ref(0)
  let writer_error_text = Ref(None)
  let unclosed_spans = Ref(0)
  let accepting = Ref(true)
  let open_spans = Ref(Set([]))
  let subscriber = {
    record_queue,
    wake_queue,
    accepting,
    dropped_records,
    open_spans,
    unclosed_spans,
  }
  let dispatch = @tracing.Dispatch::from_subscriber(subscriber)
  group.spawn_bg(no_wait=true, allow_failure=true, () => {
    writer_loop(
      writer, options, record_queue, control_queue, ack_queue, wake_queue, accepting,
      writer_errors, writer_error_text, open_spans, unclosed_spans,
    )
  })
  {
    dispatch,
    control_queue,
    ack_queue,
    wake_queue,
    control_gate: Semaphore(1),
    next_command_id: Ref(0L),
    dropped_records,
    writer_errors,
    unclosed_spans,
    accepting,
    shutdown_state: Ref(Running),
    command_timeout_ms: options.command_timeout_ms,
    shutdown_timeout_ms: options.shutdown_timeout_ms,
  }
}

///|
/// Return the dispatch that forwards tracing records into this runtime.
pub fn LogfmtRuntime::dispatch(self : LogfmtRuntime) -> @tracing.Dispatch {
  self.dispatch
}

///|
/// Snapshot formatter runtime counters.
pub fn LogfmtRuntime::stats(self : LogfmtRuntime) -> LogfmtStats {
  {
    dropped_records: self.dropped_records.val,
    writer_errors: self.writer_errors.val,
    unclosed_spans: self.unclosed_spans.val,
  }
}

///|
/// Ask the background writer to flush all records accepted so far.
pub async fn LogfmtRuntime::flush(self : LogfmtRuntime) -> Unit {
  self.with_control_gate(() => {
    match self.shutdown_state.val {
      Succeeded => ()
      FailedState(err) => raise err
      ShuttingDown(id) => self.await_shutdown_ack(id)
      Running => {
        let id = next_command_id(self.next_command_id)
        self.control_queue.put(Flush(id)) catch {
          _ => raise ChannelClosed("control queue closed")
        }
        ignore(self.wake_queue.try_put(())) catch {
          _ => ()
        }
        self.await_ack_bounded(id, "flush")
      }
    }
  })
}

///|
/// Ask the background writer to drain, terminate, and stop accepting new
/// records.
///
/// The method is idempotent.
pub async fn LogfmtRuntime::shutdown(self : LogfmtRuntime) -> Unit {
  self.with_control_gate(() => {
    match self.shutdown_state.val {
      Succeeded => return
      FailedState(err) => raise err
      ShuttingDown(id) => return self.await_shutdown_ack(id)
      Running => ()
    }
    self.accepting.val = false
    let id = next_command_id(self.next_command_id)
    self.control_queue.put(Shutdown(id)) catch {
      _ => {
        let err = ChannelClosed("control queue closed")
        self.shutdown_state.val = FailedState(err)
        raise err
      }
    }
    ignore(self.wake_queue.try_put(())) catch {
      _ => ()
    }
    self.shutdown_state.val = ShuttingDown(id)
    self.await_shutdown_ack(id)
  })
}

///|
/// Run `f` with a fresh root trace context that writes logfmt to `writer`.
pub async fn[X] with_logfmt_writer(
  writer : &@io.BinaryWriter,
  options~ : LogfmtOptions = Default::default(),
  f : async (@tracing.TraceContext) -> X,
) -> X {
  let mut output = None
  @async.with_task_group(group => {
    let runtime = LogfmtRuntime::start_in(group, writer, options~)
    let ctx = @tracing.TraceContext::root(
      runtime.dispatch(),
      @tracing.TraceIdAllocator::new(),
    )
    let mut shutdown_error : Error? = None
    let result : Result[X, Error] = {
      defer (protected_shutdown(runtime) catch {
        err => shutdown_error = Some(err)
      })
      Ok(f(ctx)) catch {
        err => Err(err)
      }
    }
    match (result, shutdown_error) {
      (Ok(value), None) => output = Some(value)
      (Err(err), None) | (Ok(_), Some(err)) => raise err
      (Err(err), Some(shutdown_err)) =>
        match runtime_error_of_error(shutdown_err) {
          Some(runtime_err) => raise UserAndShutdownFailed(err, runtime_err)
          None => raise shutdown_err
        }
    }
  })
  output.unwrap()
}

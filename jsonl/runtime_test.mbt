///|
#derive(Debug)
suberror SinkFailed

///|
#derive(Debug)
suberror UserFailed

///|
struct Capture {
  starts : Ref[Array[@tracing.SpanStart]]
}

///|
fn Capture::new() -> Capture {
  { starts: Ref([]), }
}

///|
impl @tracing.Subscriber for Capture with fn on_span_start(self, record) {
  self.starts.val.push(record)
}

///|
impl @tracing.Subscriber for Capture with fn on_event(_self, _record) {

}

///|
impl @tracing.Subscriber for Capture with fn on_span_end(_self, _record) {

}

///|
struct MemoryWriter {
  controller : @io.BinaryWriterController
  output : @buffer.Buffer
  delay_ms : Int32
  fail_after : Int32?
  writes : Ref[Int32]
}

///|
fn MemoryWriter::new(
  delay_ms~ : Int32 = 0,
  fail_after? : Int32,
) -> MemoryWriter {
  {
    controller: @io.BinaryWriterController(),
    output: @buffer.Buffer(),
    delay_ms,
    fail_after,
    writes: Ref(0),
  }
}

///|
fn MemoryWriter::contents(self : MemoryWriter) -> String {
  @utf8.decode(self.output.to_bytes()) catch {
    _ => panic()
  }
}

///|
fn MemoryWriter::lines(self : MemoryWriter) -> Array[String] {
  let lines : Array[String] = []
  for line in self.contents().split("\n") {
    let line = line.to_owned()
    if line != "" {
      lines.push(line)
    }
  }
  lines
}

///|
fn MemoryWriter::json_lines(
  self : MemoryWriter,
) -> Array[Json] raise @json.ParseError {
  let lines : Array[Json] = []
  for line in self.lines() {
    lines.push(@json.parse(line))
  }
  lines
}

///|
fn root_ctx(dispatch : @tracing.Dispatch) -> @tracing.TraceContext {
  @tracing.TraceContext::root(dispatch, @tracing.TraceIdAllocator::new())
}

///|
impl @io.BinaryWriter for MemoryWriter

///|
impl @io.BinaryWriterImpl for MemoryWriter with fn name(_self) {
  "MemoryWriter"
}

///|
impl @io.BinaryWriterImpl for MemoryWriter with fn get_controller(self) {
  self.controller
}

///|
impl @io.BinaryWriterImpl for MemoryWriter with fn flush_partial_data(_self) {

}

///|
impl @io.BinaryWriterImpl for MemoryWriter with fn raw_write_impl(
  self,
  buf,
  offset~,
  len~,
) {
  if self.delay_ms > 0 {
    @async.sleep(self.delay_ms)
  }
  self.writes.val += 1
  if self.fail_after is Some(limit) && self.writes.val > limit {
    raise SinkFailed
  }
  self.output.write_bytesview(buf[offset:offset + len])
  len
}

///|
async test "spawn_child_span preserves caller callsite across packages" {
  let capture = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(capture))
  ctx.with_span(Info, "parent", parent_ctx => {
    @async.with_task_group(group => {
      let child_task : @async.Task[@tracing.SpanRef] = @tracing.spawn_child_span(
        group,
        parent_ctx,
        Info,
        "child",
        child_ctx => child_ctx.current_span().unwrap(),
      )
      let follower_task : @async.Task[@tracing.SpanRef] = @tracing.spawn_follower_span(
        group,
        parent_ctx,
        Info,
        "follower",
        follower_ctx => follower_ctx.current_span().unwrap(),
      )
      ignore(child_task.wait())
      ignore(follower_task.wait())
    })
  })
  @debug.assert_eq(3, capture.starts.val.length())
  let child_start = if capture.starts.val[0].metadata.name == "child" {
    capture.starts.val[0]
  } else if capture.starts.val[1].metadata.name == "child" {
    capture.starts.val[1]
  } else {
    capture.starts.val[2]
  }
  let follower_start = if capture.starts.val[0].metadata.name == "follower" {
    capture.starts.val[0]
  } else if capture.starts.val[1].metadata.name == "follower" {
    capture.starts.val[1]
  } else {
    capture.starts.val[2]
  }
  @debug.assert_eq(follower_start.metadata.target, child_start.metadata.target)
  let child_loc = child_start.metadata.loc.to_string()
  let follower_loc = follower_start.metadata.loc.to_string()
  assert_true(child_loc.contains("runtime_test.mbt"))
  assert_true(follower_loc.contains("runtime_test.mbt"))
  assert_true(!child_loc.contains("trace_context.mbt"))
}

///|
async test "with_json_writer emits JSON lines" {
  let writer = MemoryWriter::new()
  @jsonl.with_json_writer(writer, ctx => {
    ctx.event(Info, "ready", message="booting", fields=[
      @tracing.field("worker", 1),
    ])
    ctx.with_span(Info, "parent", parent => {
      parent.event(Warn, "warn", fields=[@tracing.field("ok", true)])
      parent.with_span(Info, "child", child => {
        child.event(Error, "boom", message="bad")
      })
    })
  })
  let lines = writer.json_lines()
  @debug.assert_eq(7, lines.length())
  assert_true(
    lines[0]
    is Object(
      {
        "kind": "event",
        "trace_id": String(_),
        "level": "info",
        "name": "ready",
        "target": String(_),
        "loc": String(_),
        "message": "booting",
        "fields": Object({ "worker": Number(1, ..), .. }),
        ..
      },
    ),
  )
  assert_true(
    lines[1]
    is Object(
      {
        "kind": "span_start",
        "trace_id": String(_),
        "span_id": String(_),
        "level": "info",
        "name": "parent",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ),
  )
  assert_true(
    lines[2]
    is Object(
      {
        "kind": "event",
        "trace_id": String(_),
        "span_id": String(_),
        "level": "warn",
        "name": "warn",
        "target": String(_),
        "loc": String(_),
        "fields": Object({ "ok": True, .. }),
        ..
      },
    ),
  )
  assert_true(
    lines[3]
    is Object(
      {
        "kind": "span_start",
        "trace_id": String(_),
        "span_id": String(_),
        "parent_span_id": String(_),
        "level": "info",
        "name": "child",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ),
  )
  assert_true(
    lines[4]
    is Object(
      {
        "kind": "event",
        "trace_id": String(_),
        "span_id": String(_),
        "level": "error",
        "name": "boom",
        "target": String(_),
        "loc": String(_),
        "message": "bad",
        "fields": Object(_),
        ..
      },
    ),
  )
  assert_true(
    lines[5]
    is Object(
      {
        "kind": "span_end",
        "trace_id": String(_),
        "span_id": String(_),
        "status": "ok",
        ..
      },
    ),
  )
  assert_true(
    lines[6]
    is Object(
      {
        "kind": "span_end",
        "trace_id": String(_),
        "span_id": String(_),
        "status": "ok",
        ..
      },
    ),
  )
}

///|
async test "with_json_writer surfaces writer failures on the success path" {
  let writer = MemoryWriter::new(fail_after=0)
  let result : Result[Unit, _] = Ok(
    @jsonl.with_json_writer(writer, ctx => {
      ctx.event(Info, "before-shutdown-failure")
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Err(@jsonl.WriterFailed(_)))
}

///|
async test "with_json_writer encodes error span ends precisely" {
  let writer = MemoryWriter::new()
  let result : Result[Unit, _] = Ok(
    @jsonl.with_json_writer(writer, ctx => {
      ctx.with_span(Info, "error-span", _ctx => raise UserFailed)
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Err(UserFailed))
  let lines = writer.json_lines()
  @debug.assert_eq(2, lines.length())
  let span_id = match lines[0] {
    Object(
      {
        "kind": "span_start",
        "span_id": String(span_id),
        "level": "info",
        "name": "error-span",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ) => span_id
    _ => abort("expected span_start for error-span")
  }
  match lines[1] {
    Object(
      {
        "kind": "span_end",
        "span_id": String(end_span_id),
        "status": "error",
        "error": String(error_text),
        ..
      },
    ) => {
      @debug.assert_eq(span_id, end_span_id)
      assert_true(error_text.contains("UserFailed"))
    }
    _ => abort("expected error span_end")
  }
}

///|
async test "with_json_writer encodes cancelled span ends precisely" {
  let writer = MemoryWriter::new()
  @jsonl.with_json_writer(writer, ctx => {
    ignore(
      @async.with_timeout_opt(10, () => {
        ctx.with_span(Info, "cancelled-span", _ctx => @async.sleep(100))
      }),
    )
  })
  let lines = writer.json_lines()
  @debug.assert_eq(2, lines.length())
  let span_id = match lines[0] {
    Object(
      {
        "kind": "span_start",
        "span_id": String(span_id),
        "level": "info",
        "name": "cancelled-span",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ) => span_id
    _ => abort("expected span_start for cancelled-span")
  }
  match lines[1] {
    Object(
      {
        "kind": "span_end",
        "span_id": String(end_span_id),
        "status": "cancelled",
        ..
      },
    ) => @debug.assert_eq(span_id, end_span_id)
    _ => abort("expected cancelled span_end")
  }
}

///|
async test "with_json_writer maps non-finite doubles to null" {
  let nan = 0.0 / 0.0
  let pos_inf = 1.0 / 0.0
  let neg_inf = -1.0 / 0.0
  let writer = MemoryWriter::new()
  @jsonl.with_json_writer(writer, ctx => {
    ctx.event(Info, "non-finite", fields=[
      @tracing.field("nan", @tracing.Double(nan)),
      @tracing.field("pos_inf", @tracing.Double(pos_inf)),
      @tracing.field(
        "payload",
        @tracing.Object([("neg_inf", Double(neg_inf)), ("finite", Double(1.5))]),
      ),
    ])
  })

  let lines = writer.json_lines()
  @debug.assert_eq(1, lines.length())
  assert_true(
    lines[0]
    is Object(
      {
        "kind": "event",
        "name": "non-finite",
        "fields": Object(
          {
            "nan": Null,
            "pos_inf": Null,
            "payload": Object(
              { "neg_inf": Null, "finite": Number(1.5, ..), .. },
            ),
            ..
          },
        ),
        ..
      },
    ),
  )
}

///|
async test "with_json_writer encodes follows-from links precisely" {
  let writer = MemoryWriter::new()
  @jsonl.with_json_writer(writer, ctx => {
    ctx.with_span(Info, "parent", parent_ctx => {
      @async.with_task_group(group => {
        let task : @async.Task[Unit] = @tracing.spawn_follower_span(
          group,
          parent_ctx,
          Info,
          "follower",
          _follower_ctx => (),
        )
        task.wait()
      })
    })
  })
  let lines = writer.json_lines()
  @debug.assert_eq(5, lines.length())
  let parent_span_id = match lines[0] {
    Object(
      {
        "kind": "span_start",
        "span_id": String(span_id),
        "level": "info",
        "name": "parent",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ) => span_id
    _ => abort("expected parent span_start")
  }
  let follower_span_id = match lines[1] {
    Object(
      {
        "kind": "span_start",
        "span_id": String(span_id),
        "level": "info",
        "name": "follower",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ) => span_id
    _ => abort("expected follower span_start")
  }
  match lines[2] {
    Object(
      {
        "kind": "span_link",
        "span_id": String(link_span_id),
        "follows_from_span_id": String(parent_link_id),
        ..
      },
    ) => {
      @debug.assert_eq(follower_span_id, link_span_id)
      @debug.assert_eq(parent_span_id, parent_link_id)
    }
    _ => abort("expected span_link")
  }
  match lines[3] {
    Object(
      { "kind": "span_end", "span_id": String(end_span_id), "status": "ok", .. },
    ) => @debug.assert_eq(follower_span_id, end_span_id)
    _ => abort("expected follower span_end")
  }
  match lines[4] {
    Object(
      { "kind": "span_end", "span_id": String(end_span_id), "status": "ok", .. },
    ) => @debug.assert_eq(parent_span_id, end_span_id)
    _ => abort("expected parent span_end")
  }
}

///|
async test "with_json_writer flushes accepted records on exception path" {
  let writer = MemoryWriter::new()
  let result : Result[Unit, _] = Ok(
    @jsonl.with_json_writer(writer, ctx => {
      ctx.event(Info, "before-fail")
      raise UserFailed
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Err(UserFailed))
  let lines = writer.json_lines()
  @debug.assert_eq(1, lines.length())
  assert_true(
    lines[0]
    is Object(
      {
        "kind": "event",
        "trace_id": String(_),
        "level": "info",
        "name": "before-fail",
        "target": String(_),
        "loc": String(_),
        "fields": Object(_),
        ..
      },
    ),
  )
}

///|
async test "with_json_writer combines user and shutdown failures" {
  let writer = MemoryWriter::new(fail_after=0)
  let result : Result[Unit, _] = Ok(
    @jsonl.with_json_writer(writer, ctx => {
      ctx.event(Info, "before-double-fail")
      raise UserFailed
    }),
  ) catch {
    err => Err(err)
  }

  match result {
    Err(@jsonl.UserAndShutdownFailed(user_err, WriterFailed(text))) => {
      assert_true(user_err is UserFailed)
      assert_true(text.contains("SinkFailed"))
    }
    _ => fail("expected combined helper error")
  }
}

///|
async test "with_json_writer handles enclosing cancellation without hanging" {
  let writer = MemoryWriter::new()
  let result : Unit? = @async.with_timeout_opt(10, () => {
    @jsonl.with_json_writer(writer, ctx => {
      ctx.event(Info, "before-cancel")
      @async.sleep(100)
    })
  })
  @debug.assert_eq(None, result)
}

///|
async test "with_json_writer shutdown attempt stays within the configured timeout" {
  let writer = MemoryWriter::new(delay_ms=50)
  let result : Result[Unit?, _] = Ok(
    @async.with_timeout_opt(100, () => {
      @jsonl.with_json_writer(
        writer,
        options=@jsonl.JsonOptions::new(
          command_timeout_ms=5,
          shutdown_timeout_ms=5,
        ),
        ctx => {
          ctx.event(Info, "slow")
          raise UserFailed
        },
      )
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Err(@jsonl.UserAndShutdownFailed(UserFailed, _)))
}

///|
async test "JsonRuntime counts dropped records when queue is full" {
  let writer = MemoryWriter::new(delay_ms=50)
  let mut stopped_runtime = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(
      group,
      writer,
      options=@jsonl.JsonOptions::new(
        record_queue_capacity=1,
        control_queue_capacity=2,
        ack_queue_capacity=2,
        writer_buffer_size=32,
        command_timeout_ms=1000,
        shutdown_timeout_ms=1000,
      ),
    )
    let ctx = root_ctx(runtime.dispatch())
    for _ in 0..<32 {
      ctx.event(Info, "burst")
    }
    runtime.shutdown()
    stopped_runtime = Some(runtime)
  })
  let runtime = stopped_runtime.unwrap()
  assert_true(runtime.stats().dropped_records > 0)
}

///|
async test "JsonRuntime flush still works when the record queue is saturated" {
  let writer = MemoryWriter::new(delay_ms=10)
  let mut stopped_runtime = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(
      group,
      writer,
      options=@jsonl.JsonOptions::new(
        record_queue_capacity=1,
        control_queue_capacity=1,
        ack_queue_capacity=1,
        writer_buffer_size=32,
        command_timeout_ms=200,
        shutdown_timeout_ms=200,
      ),
    )
    let ctx = root_ctx(runtime.dispatch())
    for _ in 0..<16 {
      ctx.event(Info, "burst")
    }
    runtime.flush()
    runtime.shutdown()
    stopped_runtime = Some(runtime)
  })
  let runtime = stopped_runtime.unwrap()
  assert_true(runtime.stats().dropped_records > 0)
  let lines = writer.json_lines()
  assert_true(lines.length() > 0)
  for line in lines {
    assert_true(
      line
      is Object(
        {
          "kind": "event",
          "trace_id": String(_),
          "level": "info",
          "name": "burst",
          "target": String(_),
          "loc": String(_),
          "fields": Object(_),
          ..
        },
      ),
    )
  }
}

///|
async test "JsonRuntime reports unclosed spans on shutdown" {
  let writer = MemoryWriter::new()
  let mut stopped_runtime = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(group, writer)
    let ctx = root_ctx(runtime.dispatch())
    ignore(ctx.span(Info, "leaked"))
    runtime.shutdown()
    stopped_runtime = Some(runtime)
  })
  let runtime = stopped_runtime.unwrap()
  @debug.assert_eq(1, runtime.stats().unclosed_spans)
}

///|
async test "JsonRuntime stats tracks unclosed spans before shutdown" {
  let writer = MemoryWriter::new()
  let mut recorded_stats = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(group, writer)
    let ctx = root_ctx(runtime.dispatch())
    let (handle, _) = ctx.span(Info, "live")
    let started = runtime.stats().unclosed_spans
    ignore(handle.close())
    let closed = runtime.stats().unclosed_spans
    runtime.shutdown()
    recorded_stats = Some((started, closed, runtime.stats().unclosed_spans))
  })
  let stats = recorded_stats.unwrap()
  @debug.assert_eq((1, 0, 0), stats)
}

///|
async test "JsonRuntime reports writer failures through flush" {
  let writer = MemoryWriter::new(fail_after=0)
  let result : Result[Unit, _] = Ok(
    @async.with_task_group(group => {
      let runtime = @jsonl.JsonRuntime::start_in(group, writer)
      let ctx = root_ctx(runtime.dispatch())
      ctx.event(Info, "first")
      ctx.event(Info, "second")
      runtime.flush()
      runtime.shutdown()
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Err(@jsonl.WriterFailed(_)))
}

///|
async test "JsonRuntime drops new records after a writer failure" {
  let writer = MemoryWriter::new(fail_after=0)
  let mut stopped_runtime = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(group, writer)
    let ctx = root_ctx(runtime.dispatch())
    ctx.event(Info, "first")
    ignore(Ok(runtime.flush()) catch { err => Err(err) })
    ctx.event(Info, "after-writer-failure")
    ignore(Ok(runtime.shutdown()) catch { err => Err(err) })
    stopped_runtime = Some(runtime)
  })
  let runtime = stopped_runtime.unwrap()
  @debug.assert_eq(1, runtime.stats().writer_errors)
  @debug.assert_eq(1, runtime.stats().dropped_records)
}

///|
async test "JsonRuntime concurrent flush calls do not steal acknowledgements" {
  let writer = MemoryWriter::new(delay_ms=20)
  let options = @jsonl.JsonOptions::new(
    record_queue_capacity=8,
    control_queue_capacity=1,
    ack_queue_capacity=1,
    writer_buffer_size=32,
    command_timeout_ms=2000,
    shutdown_timeout_ms=2000,
  )
  let mut outcomes = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(group, writer, options~)
    let ctx = root_ctx(runtime.dispatch())
    for _ in 0..<4 {
      ctx.event(Info, "flush-race")
    }
    let first_task : @async.Task[Result[Unit, _]] = group.spawn(() => {
      Ok(runtime.flush()) catch {
        err => Err(err)
      }
    })
    let second_task : @async.Task[Result[Unit, _]] = group.spawn(() => {
      Ok(runtime.flush()) catch {
        err => Err(err)
      }
    })
    let first_result = first_task.wait()
    let second_result = second_task.wait()
    ignore(Ok(runtime.shutdown()) catch { err => Err(err) })
    outcomes = Some((first_result, second_result, runtime.stats()))
  })
  let (first_result, second_result, stats) = outcomes.unwrap()
  assert_true(first_result is Ok(_))
  assert_true(second_result is Ok(_))
  @debug.assert_eq(0, stats.writer_errors)
  assert_true(writer.lines().length() > 0)
}

///|
async test "JsonRuntime concurrent flush and shutdown do not steal acknowledgements" {
  let writer = MemoryWriter::new(delay_ms=20)
  let options = @jsonl.JsonOptions::new(
    record_queue_capacity=8,
    control_queue_capacity=1,
    ack_queue_capacity=1,
    writer_buffer_size=32,
    command_timeout_ms=2000,
    shutdown_timeout_ms=2000,
  )
  let mut outcomes = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(group, writer, options~)
    let ctx = root_ctx(runtime.dispatch())
    for _ in 0..<4 {
      ctx.event(Info, "flush-shutdown-race")
    }
    let flush_task : @async.Task[Result[Unit, _]] = group.spawn(() => {
      Ok(runtime.flush()) catch {
        err => Err(err)
      }
    })
    let shutdown_task : @async.Task[Result[Unit, _]] = group.spawn(() => {
      Ok(runtime.shutdown()) catch {
        err => Err(err)
      }
    })
    let flush_result = flush_task.wait()
    let shutdown_result = shutdown_task.wait()
    outcomes = Some((flush_result, shutdown_result, runtime.stats()))
  })
  let (flush_result, shutdown_result, stats) = outcomes.unwrap()
  match flush_result {
    Ok(_) => ()
    Err(err) => raise err
  }
  match shutdown_result {
    Ok(_) => ()
    Err(err) => raise err
  }
  @debug.assert_eq(0, stats.writer_errors)
  assert_true(writer.lines().length() > 0)
}

///|
async test "JsonRuntime concurrent shutdown is idempotent" {
  let writer = MemoryWriter::new(delay_ms=20)
  let options = @jsonl.JsonOptions::new(
    record_queue_capacity=8,
    control_queue_capacity=1,
    ack_queue_capacity=1,
    writer_buffer_size=32,
    command_timeout_ms=2000,
    shutdown_timeout_ms=2000,
  )
  let mut outcomes = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(group, writer, options~)
    let ctx = root_ctx(runtime.dispatch())
    for _ in 0..<4 {
      ctx.event(Info, "shutdown-race")
    }
    let first_task : @async.Task[Result[Unit, _]] = group.spawn(() => {
      Ok(runtime.shutdown()) catch {
        err => Err(err)
      }
    })
    let second_task : @async.Task[Result[Unit, _]] = group.spawn(() => {
      Ok(runtime.shutdown()) catch {
        err => Err(err)
      }
    })
    let first_result = first_task.wait()
    let second_result = second_task.wait()
    outcomes = Some((first_result, second_result, runtime.stats()))
  })
  let (first_result, second_result, stats) = outcomes.unwrap()
  assert_true(first_result is Ok(_))
  assert_true(second_result is Ok(_))
  @debug.assert_eq(0, stats.writer_errors)
  assert_true(writer.lines().length() > 0)
}

///|
async test "JsonRuntime flush is bounded by command timeout" {
  let writer = MemoryWriter::new(delay_ms=100)
  let result : Result[Result[Unit, _]?, _] = Ok(
    @async.with_timeout_opt(500, () => {
      let mut outcome = None
      @async.with_task_group(group => {
        let runtime = @jsonl.JsonRuntime::start_in(
          group,
          writer,
          options=@jsonl.JsonOptions::new(
            command_timeout_ms=10,
            shutdown_timeout_ms=200,
          ),
        )
        let ctx = root_ctx(runtime.dispatch())
        ctx.event(Info, "slow-flush")
        let flush_result : Result[Unit, _] = Ok(runtime.flush()) catch {
          err => Err(err)
        }
        @async.sleep(120)
        ignore(Ok(runtime.shutdown()) catch { err => Err(err) })
        outcome = Some(flush_result)
      })
      outcome.unwrap()
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Ok(Some(Err(@jsonl.TimedOut(_)))))
}

///|
async test "JsonRuntime shutdown is bounded by command timeout" {
  let writer = MemoryWriter::new(delay_ms=100)
  let result : Result[Result[Unit, _]?, _] = Ok(
    @async.with_timeout_opt(500, () => {
      let mut outcome = None
      @async.with_task_group(group => {
        let runtime = @jsonl.JsonRuntime::start_in(
          group,
          writer,
          options=@jsonl.JsonOptions::new(
            command_timeout_ms=10,
            shutdown_timeout_ms=200,
          ),
        )
        let ctx = root_ctx(runtime.dispatch())
        ctx.event(Info, "slow-shutdown")
        let shutdown_result : Result[Unit, _] = Ok(runtime.shutdown()) catch {
          err => Err(err)
        }
        outcome = Some(shutdown_result)
      })
      outcome.unwrap()
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Ok(Some(Err(@jsonl.TimedOut(_)))))
}

///|
async test "JsonRuntime shutdown can be retried after timing out" {
  let writer = MemoryWriter::new(delay_ms=100)
  let mut outcomes = None
  @async.with_task_group(group => {
    let runtime = @jsonl.JsonRuntime::start_in(
      group,
      writer,
      options=@jsonl.JsonOptions::new(
        command_timeout_ms=10,
        shutdown_timeout_ms=200,
      ),
    )
    let ctx = root_ctx(runtime.dispatch())
    ctx.event(Info, "slow-shutdown-retry")
    let first_result : Result[Unit, _] = Ok(runtime.shutdown()) catch {
      err => Err(err)
    }
    @async.sleep(120)
    let second_result : Result[Unit, _] = Ok(runtime.shutdown()) catch {
      err => Err(err)
    }
    outcomes = Some((first_result, second_result))
  })
  let (first_result, second_result) = outcomes.unwrap()
  assert_true(first_result is Err(@jsonl.TimedOut(_)))
  assert_true(second_result is Ok(_))
}

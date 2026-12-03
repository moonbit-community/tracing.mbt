///|
#derive(Debug)
suberror TestErr

///|
struct Capture {
  starts : Ref[Array[@tracing.SpanStart]]
  records : Ref[Array[@tracing.SpanRecord]]
  events : Ref[Array[@tracing.EventRecord]]
  ends : Ref[Array[@tracing.SpanEnd]]
  links : Ref[Array[@tracing.SpanLink]]
}

///|
fn Capture::new() -> Capture {
  {
    starts: Ref([]),
    records: Ref([]),
    events: Ref([]),
    ends: Ref([]),
    links: Ref([]),
  }
}

///|
fn fake_source_loc(repr : String) -> SourceLoc = "%identity"

///|
fn root_ctx(dispatch : @tracing.Dispatch) -> @tracing.TraceContext {
  @tracing.TraceContext::root(dispatch, @tracing.TraceIdAllocator::new())
}

///|
impl Subscriber for Capture with fn on_span_start(self, record) {
  self.starts.val.push(record)
}

///|
impl Subscriber for Capture with fn on_span_record(self, record) {
  self.records.val.push(record)
}

///|
impl Subscriber for Capture with fn on_event(self, record) {
  self.events.val.push(record)
}

///|
impl Subscriber for Capture with fn on_span_end(self, record) {
  self.ends.val.push(record)
}

///|
impl Subscriber for Capture with fn on_span_link(self, record) {
  self.links.val.push(record)
}

///|
test "Value JSON encoding preserves order and scalar fidelity" {
  let encoded = @tracing.Object([
    ("int64", Int64(@string.parse_int64("9007199254740993"))),
    ("uint64", UInt64(@string.parse_uint64("18446744073709551615"))),
    ("text", String("line\n\"quoted\"")),
    ("bytes", Bytes(b"hi")),
    ("items", Array([Bool(true), Null])),
  ]).to_json_string()
  @debug.assert_eq(
    "{\"int64\":9007199254740993,\"uint64\":18446744073709551615,\"text\":\"line\\n\\\"quoted\\\"\",\"bytes\":\"aGk=\",\"items\":[true,null]}",
    encoded,
  )
}

///|
test "panic field rejects duplicate object field names" {
  ignore(
    @tracing.field(
      "payload",
      @tracing.Object([("dup", Int(1)), ("dup", Int(2))]),
    ),
  )
}

///|
test "root event carries trace id and derived target" {
  let capture = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(capture))
  ctx.event(Info, "ready", message="booting")
  @debug.assert_eq(1, capture.events.val.length())
  let event = capture.events.val[0]
  @debug.assert_eq(None, event.span)
  @debug.assert_eq("ready", event.metadata.name)
  @debug.assert_eq("moonbit-community/tracing", event.metadata.target)
}

///|
test "level-specific event helpers preserve level and payload" {
  let capture = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(capture))
  ctx.trace("trace")
  ctx.debug("debug", target="debug-target")
  ctx.info("info", message="booting")
  ctx.warn("warn", fields=[@tracing.field("retry", true)])
  ctx.error("error", message="boom", target="error-target", fields=[
    @tracing.field("code", 500),
  ])
  @debug.assert_eq(5, capture.events.val.length())
  @debug.assert_eq(@tracing.Trace, capture.events.val[0].metadata.level)
  @debug.assert_eq("trace", capture.events.val[0].metadata.name)
  @debug.assert_eq(@tracing.Debug, capture.events.val[1].metadata.level)
  @debug.assert_eq("debug-target", capture.events.val[1].metadata.target)
  @debug.assert_eq(@tracing.Info, capture.events.val[2].metadata.level)
  @debug.assert_eq(Some("booting"), capture.events.val[2].message)
  @debug.assert_eq(@tracing.Warn, capture.events.val[3].metadata.level)
  @debug.assert_eq(
    [@tracing.field("retry", true)],
    capture.events.val[3].fields,
  )
  @debug.assert_eq(@tracing.Level::Error, capture.events.val[4].metadata.level)
  @debug.assert_eq(Some("boom"), capture.events.val[4].message)
  @debug.assert_eq("error-target", capture.events.val[4].metadata.target)
  @debug.assert_eq([@tracing.field("code", 500)], capture.events.val[4].fields)
}

///|
test "normalize_target falls back to unknown without package suffix" {
  let capture = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(capture))
  ctx.event(Info, "fallback", loc=fake_source_loc("missing-at"))
  ctx.event(
    Info,
    "explicit",
    target="explicit",
    loc=fake_source_loc("missing-at"),
  )
  @debug.assert_eq(2, capture.events.val.length())
  @debug.assert_eq("unknown", capture.events.val[0].metadata.target)
  @debug.assert_eq("explicit", capture.events.val[1].metadata.target)
}

///|
test "TargetFilter matches the derived module target" {
  let capture = Capture::new()
  let ctx = root_ctx(
    @tracing.Dispatch::from_subscriber(capture).filtered(
      TargetFilter({ "moonbit-community/tracing": Info }),
    ),
  )
  ctx.event(Info, "allowed")
  ctx.event(Debug, "blocked")
  @debug.assert_eq(1, capture.events.val.length())
  @debug.assert_eq("allowed", capture.events.val[0].metadata.name)
  @debug.assert_eq(
    "moonbit-community/tracing",
    capture.events.val[0].metadata.target,
  )
}

///|
test "disabled span returns original context and disabled handle" {
  let capture = Capture::new()
  let ctx = root_ctx(
    @tracing.Dispatch::from_subscriber(capture).filtered(LevelFilter(Warn)),
  )
  let (handle, child_ctx) = ctx.span(Info, "filtered")
  @debug.assert_eq(None, handle.span_ref())
  @debug.assert_eq(ctx.current_span(), child_ctx.current_span())
  @debug.assert_eq(0, capture.starts.val.length())
}

///|
test "SpanHandle records links and closes only once" {
  let capture = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(capture))
  let (handle, child_ctx) = ctx.span(Info, "manual")
  let cause = child_ctx.current_span().unwrap()
  assert_true(handle.record([@tracing.field("answer", 42)]))
  assert_true(handle.follows_from(cause))
  assert_true(handle.close(status=Error, error="boom"))
  assert_true(!handle.record([@tracing.field("late", true)]))
  assert_true(!handle.follows_from(cause))
  assert_true(!handle.close())
  @debug.assert_eq(1, capture.records.val.length())
  @debug.assert_eq(1, capture.links.val.length())
  @debug.assert_eq(1, capture.ends.val.length())
  @debug.assert_eq(Some("boom"), capture.ends.val[0].error)
}

///|
async test "with_span classifies cancellation and cleanup errors" {
  let cancelled = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(cancelled))
  ignore(
    @async.with_timeout_opt(10, () => {
      ctx.with_span(Info, "cancelled", _ctx => @async.sleep(100))
    }),
  )
  @debug.assert_eq(1, cancelled.ends.val.length())
  @debug.assert_eq(@tracing.SpanStatus::Cancelled, cancelled.ends.val[0].status)

  let failed = Capture::new()
  let failed_ctx = root_ctx(@tracing.Dispatch::from_subscriber(failed))
  let result : Result[Unit?, _] = Ok(
    @async.with_timeout_opt(10, () => {
      failed_ctx.with_span(Info, "cleanup-error", _ctx => {
        match @async.handle_cancellation(() => @async.sleep(100)) {
          None => raise TestErr
          Some(_) => ()
        }
      })
    }),
  ) catch {
    err => Err(err)
  }
  assert_true(result is Err(TestErr))
  @debug.assert_eq(1, failed.ends.val.length())
  @debug.assert_eq(@tracing.SpanStatus::Error, failed.ends.val[0].status)
  assert_true(failed.ends.val[0].error.unwrap().contains("TestErr"))
}

///|
async test "spawn_inherit preserves the exact trace context" {
  let capture = Capture::new()
  root_ctx(@tracing.Dispatch::from_subscriber(capture)).with_span(
    Info,
    "parent",
    parent_ctx => {
      let mut inherited = None
      @async.with_task_group(group => {
        let task : @async.Task[@tracing.SpanRef?] = @tracing.spawn_inherit(
          group,
          parent_ctx,
          inherited => {
            inherited.event(Info, "inside-inherit")
            inherited.current_span()
          },
        )
        inherited = task.wait()
      })
      @debug.assert_eq(parent_ctx.current_span(), inherited)
      @debug.assert_eq(1, capture.events.val.length())
      @debug.assert_eq(parent_ctx.current_span(), capture.events.val[0].span)
    },
  )
}

///|
test "span lifecycle stays on the lanes captured at start" {
  let left = Capture::new()
  let right = Capture::new()
  let ctx = root_ctx(
    @tracing.Dispatch::fanout([
      @tracing.Dispatch::from_subscriber(left),
      @tracing.Dispatch::from_subscriber(right).filtered(
        TargetFilter({ "span-target": Info }),
      ),
    ]),
  )
  let (handle, child_ctx) = ctx.span(Info, "fixed", target="span-target")
  child_ctx.event(Info, "derived-event")
  assert_true(handle.record([@tracing.field("answer", 42)]))
  assert_true(handle.close())
  @debug.assert_eq(1, left.starts.val.length())
  @debug.assert_eq(1, right.starts.val.length())
  @debug.assert_eq(1, left.records.val.length())
  @debug.assert_eq(1, right.records.val.length())
  @debug.assert_eq(1, left.ends.val.length())
  @debug.assert_eq(1, right.ends.val.length())
  @debug.assert_eq(1, left.events.val.length())
  @debug.assert_eq(0, right.events.val.length())
}

///|
async test "fanout and async propagation preserve child and follower semantics" {
  let left = Capture::new()
  let right = Capture::new()
  let dispatch = @tracing.Dispatch::fanout([
    @tracing.Dispatch::from_subscriber(left),
    @tracing.Dispatch::from_subscriber(right).filtered(
      TargetFilter({ "allowed": Info }),
    ),
  ])
  let ctx = root_ctx(dispatch)
  ctx.with_span(Info, "parent", parent_ctx => {
    @async.with_task_group(group => {
      let child_task : @async.Task[@tracing.SpanRef] = @tracing.spawn_child_span(
        group,
        parent_ctx,
        Info,
        "child",
        child_ctx => child_ctx.current_span().unwrap(),
        target="allowed",
      )
      let follower_task : @async.Task[@tracing.SpanRef] = @tracing.spawn_follower_span(
        group,
        parent_ctx,
        Info,
        "follower",
        follower_ctx => follower_ctx.current_span().unwrap(),
        target="allowed",
      )
      ignore(child_task.wait())
      ignore(follower_task.wait())
    })
  })
  @debug.assert_eq(3, left.starts.val.length())
  @debug.assert_eq(2, right.starts.val.length())
  let parent_span = left.starts.val[0].span
  let child_start = if left.starts.val[1].metadata.name == "child" {
    left.starts.val[1]
  } else {
    left.starts.val[2]
  }
  let follower_start = if left.starts.val[1].metadata.name == "follower" {
    left.starts.val[1]
  } else {
    left.starts.val[2]
  }
  @debug.assert_eq(Some(parent_span), child_start.parent)
  @debug.assert_eq(None, follower_start.parent)
  @debug.assert_eq(1, left.links.val.length())
  @debug.assert_eq(parent_span, left.links.val[0].follows_from)
}

///|
async test "spawn_follower_span without current span keeps the trace and skips links" {
  let capture = Capture::new()
  let ctx = root_ctx(@tracing.Dispatch::from_subscriber(capture))
  let mut follower = None
  @async.with_task_group(group => {
    let task : @async.Task[@tracing.SpanRef] = @tracing.spawn_follower_span(
      group,
      ctx,
      Info,
      "follower-root",
      follower_ctx => follower_ctx.current_span().unwrap(),
    )
    follower = Some(task.wait())
  })
  let follower = follower.unwrap()
  @debug.assert_eq(1, capture.starts.val.length())
  @debug.assert_eq(capture.starts.val[0].span.trace_id, follower.trace_id)
  @debug.assert_eq(None, capture.starts.val[0].parent)
  @debug.assert_eq(0, capture.links.val.length())
}

///|
test "filtered root span keeps span ids untouched" {
  let capture = Capture::new()
  let ids = @tracing.TraceIdAllocator::new_seeded(0UL)
  let filtered = @tracing.TraceContext::root(
    @tracing.Dispatch::from_subscriber(capture).filtered(LevelFilter(Warn)),
    ids,
  )
  let (filtered_handle, _) = filtered.span(Info, "ignored")
  @debug.assert_eq(None, filtered_handle.span_ref())
  let enabled = @tracing.TraceContext::root(
    @tracing.Dispatch::from_subscriber(capture),
    ids,
  )
  let (handle, _) = enabled.span(Info, "emitted")
  ignore(handle.close())
  @debug.assert_eq(1, capture.starts.val.length())
  @debug.assert_eq(
    @tracing.SpanId::from_hex("0000000000000001").unwrap(),
    capture.starts.val[0].span.span_id,
  )
}

///|
fn trace_state_header_with_count(count : Int32) -> String {
  let builder = StringBuilder()
  for index in 0..<count {
    if index > 0 {
      builder.write_char(',')
    }
    builder.write_string("k")
    builder.write_string(index.to_string())
    builder.write_string("=v")
    builder.write_string(index.to_string())
  }
  builder.to_string()
}

///|
test "Baggage::from_header rejects malformed UTF-8 percent encodings" {
  assert_true(@tracing.Baggage::from_header("x=%FF") is None)
  assert_true(@tracing.Baggage::from_header("x=%E2%82") is None)
}

///|
test "Baggage percent-encoded UTF-8 round trips" {
  let expected = @utf8.decode(b"\xE2\x82\xAC")
  let baggage = @tracing.Baggage::from_header("currency=%E2%82%AC").unwrap()
  let entry = baggage.get("currency").unwrap()
  @debug.assert_eq("currency", entry.name)
  @debug.assert_eq(expected, entry.value)
  let encoded = @tracing.Baggage::empty()
    .insert("currency", expected)
    .unwrap()
    .header()
  @debug.assert_eq("currency=%E2%82%AC", encoded)
  @debug.assert_eq(
    expected,
    @tracing.Baggage::from_header(encoded).unwrap().get("currency").unwrap().value,
  )
}

///|
test "TraceState::from_header rejects duplicate oversized and invalid members" {
  assert_true(@tracing.TraceState::from_header("rojo=00,rojo=01") is None)
  assert_true(
    @tracing.TraceState::from_header(trace_state_header_with_count(33)) is None,
  )
  assert_true(@tracing.TraceState::from_header("Upper=1") is None)
  assert_true(@tracing.TraceState::from_header("ok=a=b") is None)
  @debug.assert_eq(
    32,
    @tracing.TraceState::from_header(trace_state_header_with_count(32))
    .unwrap()
    .entries()
    .length(),
  )
}

///|
test "root_with_parent exposes only valid propagated parents" {
  let remote_parent = @tracing.SpanContext::new(
    @tracing.TraceId::from_hex("00000000000000000000000000000001").unwrap(),
    @tracing.SpanId::from_hex("0000000000000002").unwrap(),
    is_remote=true,
  )
  let capture = Capture::new()
  let ctx = @tracing.TraceContext::root_with_parent(
    @tracing.Dispatch::from_subscriber(capture),
    @tracing.TraceIdAllocator::new_seeded(0UL),
    remote_parent,
  )
  @debug.assert_eq(Some(remote_parent), ctx.propagated_span())
  let (handle, child_ctx) = ctx.span(Info, "local-child")
  ignore(handle.close())
  @debug.assert_eq(1, capture.starts.val.length())
  @debug.assert_eq(Some(remote_parent), capture.starts.val[0].parent)
  @debug.assert_eq(
    Some(capture.starts.val[0].span),
    child_ctx.propagated_span(),
  )

  let invalid_capture = Capture::new()
  let invalid_ctx = @tracing.TraceContext::root_with_parent(
    @tracing.Dispatch::from_subscriber(invalid_capture),
    @tracing.TraceIdAllocator::new_seeded(0UL),
    @tracing.SpanContext::invalid(),
  )
  @debug.assert_eq(None, invalid_ctx.propagated_span())
  let (invalid_handle, _) = invalid_ctx.span(Info, "local-root")
  ignore(invalid_handle.close())
  @debug.assert_eq(1, invalid_capture.starts.val.length())
  @debug.assert_eq(None, invalid_capture.starts.val[0].parent)
}

///|
test "panic TraceIdAllocator::new_seeded rejects max Int64 seed" {
  ignore(@tracing.TraceIdAllocator::new_seeded(9223372036854775807UL))
}

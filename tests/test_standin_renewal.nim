## `testing/standin`, what it does for route leases (docs/ROUTE-LEASE.md R10)
## [IMPL]: a renewal applied in place, a remote route's session and what its
## renewal answers, an event a renewal takes away, refused calls and renewals,
## a `materialize_route` that takes its time, and the small `connect_remote`.
##
## The provider and the consumer are procedures of this program with no kit:
## `Library` holds their addresses, so the suite builds nothing and loads
## nothing. The provider's contract is INTERFACE §3.9.1's meter. Every case
## runs in a child process, and under each `Order` where the order can matter.

when defined(posix):
  import std/[atomics, os, strutils]
  import unittest2
  import results
  import logos_sdk_common/abi/types
  import logos_sdk_common/base/entry
  import logos_sdk_common/cbor
  import logos_sdk_common/contracts/rc_types
  import logos_sdk_common/iface/[provider, surface]
  import logos_sdk_common/testing/[specdata, standin]

  const
    V = 60_000'i64 ## the route validity of these cases
    changedEvent = "meter.changed_event"

  func cerr(e: ErrorCode): CErrorCode =
    CErrorCode(ord(e))

  func cok(): CErrorCode =
    CErrorCode(0)

  proc ptrTo(b: openArray[byte]): ptr UncheckedArray[uint8] =
    if b.len == 0:
      nil
    else:
      cast[ptr UncheckedArray[uint8]](unsafeAddr b[0])

  # The provider -----------------------------------------------------------------------------

  proc cMalloc(n: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
  proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

  var
    cell: array[2, int] ## the storage of the two contexts
    meterCalls: seq[byte] ## the meter's call surface, set before any library entry
    meterRuns: Atomic[int] ## how often its `read` ran

  proc meterName(): cstring {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "a literal".} =
    cstring("meter_module")

  proc meterInit(
      input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "keeps nothing".} =
    {.cast(gcsafe).}:
      outContext[] = cast[ptr LogosModuleContext](addr cell[0])
    LogosResult()

  proc noDestroy(
      m: ptr LogosModuleContext
  ) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "holds nothing".} =
    discard

  proc meterSurface(
      outLen: ptr csize_t
  ): ptr uint8 {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "a global's bytes".} =
    {.cast(gcsafe).}:
      outLen[] = csize_t(meterCalls.len)
      result = addr meterCalls[0]

  proc meterFree(
      m: ptr LogosModuleContext, p: pointer
  ) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "C memory".} =
    cFree(p)

  proc meterDispatch(
      m: ptr LogosModuleContext,
      methodName: cstring,
      params: ptr UncheckedArray[uint8],
      len: csize_t,
      outResponse: ptr ptr UncheckedArray[uint8],
      outLen: ptr csize_t,
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnCallback.} =
    ## `read` answers 40.
    meterRuns += 1
    let resp = encodeCbor(
      cborMap(
        (cbor("label"), cbor("ch4")),
        (cbor("reading"), cborMap((cbor("value"), cbor(40'u64)))),
      )
    )
    let p = cast[ptr UncheckedArray[uint8]](cMalloc(csize_t(resp.len)))
    copyMem(p, unsafeAddr resp[0], resp.len)
    outResponse[] = p
    outLen[] = csize_t(resp.len)
    LogosResult()

  # The consumer -----------------------------------------------------------------------------

  var
    rc: ptr LogosRuntimeControlBinding ## the consumer's own binding
    destroyHook: proc() {.nimcall, gcsafe, raises: [].}
    ended: array[8, Atomic[int]] ## a handle's reported end, by its number + 1
    endCount: Atomic[int]
    subEnded: Atomic[int] ## the code of the last subscription-end report
    heard: Atomic[int]

  proc rawName(): cstring {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "a literal".} =
    cstring("raw_module")

  proc rawInit(
      input: ptr LogosModuleInitInput, outContext: ptr ptr LogosModuleContext
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "copies into globals".} =
    {.cast(gcsafe).}:
      rc = input.runtimeControl
      outContext[] = cast[ptr LogosModuleContext](addr cell[1])
    LogosResult()

  proc rawDestroy(
      m: ptr LogosModuleContext
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    {.cast(gcsafe).}:
      if not destroyHook.isNil:
        destroyHook()

  proc rawSurface(
      outLen: ptr csize_t
  ): ptr uint8 {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "no surface".} =
    outLen[] = 0
    nil

  proc rawFree(
      m: ptr LogosModuleContext, p: pointer
  ) {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "frees nothing".} =
    discard

  proc rawDispatch(
      m: ptr LogosModuleContext,
      methodName: cstring,
      params: ptr UncheckedArray[uint8],
      len: csize_t,
      outResponse: ptr ptr UncheckedArray[uint8],
      outLen: ptr csize_t,
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "no method".} =
    LogosResult(code: cerr(ecMethodNotFound))

  type Case = object ## one stage with the meter and the raw consumer
    s: ptr Stage
    p: ProviderId
    c: ConsumerId
    root: ContractRoot
    schema: seq[byte]

  proc newCase(order: Order, validity = V): Case =
    let doc = mirror("IFC/3.9.1.module.cddl")
    let binding = acceptBinding("meter_module", Opt.some(doc), [], [])
    need(binding.isOk, "the meter's contract")
    meterCalls = callSurfaceDescriptor(binding.get).get
    let s = newStage(order, caseMs = 20_000)
    s.script.routeValidityMs = validity
    let p = s.provider(
      Library(
        name: meterName,
        init: meterInit,
        destroy: noDestroy,
        callSurface: meterSurface,
        free: meterFree,
        dispatch: meterDispatch,
      )
    )
    let (root, schema) = s.contract(p)
    let c = s.consumer(
      Library(
        name: rawName,
        init: rawInit,
        destroy: rawDestroy,
        callSurface: rawSurface,
        free: rawFree,
        dispatch: rawDispatch,
      )
    )
    s.start()
    Case(s: s, p: p, c: c, root: root, schema: schema)

  # Its operations

  proc ask(
      b: ptr LogosRuntimeControlBinding, bare: string, params: seq[byte]
  ): (CErrorCode, seq[byte]) =
    var outp: ptr UncheckedArray[uint8] = nil
    var n: csize_t = 0
    let r = b.vtable.call(
      b, cstring(bare), ptrTo(params), csize_t(params.len), addr outp, addr n
    )
    var resp: seq[byte]
    if r.code == cok() and not outp.isNil:
      resp = @(outp.toOpenArray(0, int(n) - 1))
      b.vtable.releaseResponse(b, outp, n)
    (r.code, resp)

  proc establish(
      x: Case, key = "open", b = rc
  ): (CErrorCode, LogosNSRuntimeControlRouteRecord) =
    let req = LogosNSRuntimeControlEstablishRouteRequest(
      request_key: key,
      contract: SchemaCommitment(schema_root: @(x.root)),
      cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
        kind: LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
      ),
    )
    let (code, bytes) = ask(b, "establish_route", encode(req).get)
    result[0] = code
    if code == cok():
      result[1] =
        LogosNSRuntimeControlEstablishRouteResponse.decode(bytes).get.routes[0]

  proc renew(
      route, key: string, b = rc
  ): (CErrorCode, LogosNSRuntimeControlRenewRouteResponse) =
    let req = LogosNSRuntimeControlRenewRouteRequest(request_key: key, route: route)
    let (code, bytes) = ask(b, "renew_route", encode(req).get)
    result[0] = code
    if code == cok():
      result[1] = LogosNSRuntimeControlRenewRouteResponse.decode(bytes).get

  proc closeRoute(route: string, b = rc): CErrorCode =
    ask(
      b, "close_route", encode(LogosNSRuntimeControlCloseRouteRequest(route: route)).get
    )[0]

  proc onEnd(
      code: CErrorCode, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    ended[cast[int](user)].store(int(code))
    discard endCount.fetchAdd(1)

  proc onSubEnd(
      id: LogosSubscriptionId, code: CErrorCode, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    subEnded.store(int(code))

  proc onEvent(
      name: cstring, data: ptr UncheckedArray[uint8], len: csize_t, user: pointer
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    discard heard.fetchAdd(1)

  proc materialize(
      x: Case, route: string, number: int, b = rc
  ): (CErrorCode, ptr LogosRouteHandle) =
    ## A handle on `route`, its ends noted under `number`.
    var expected = x.root
    let h = createShared(LogosRouteHandle)
    let r = b.vtable.materializeRoute(
      b, cstring(route), addr expected, ptrTo(x.schema), csize_t(x.schema.len), h
    )
    if r.code == cok():
      need(h.vtable.observeEnd(h, onEnd, cast[pointer](number)).code == cok())
      need(h.vtable.observeSubscriptionEnd(h, onSubEnd, nil).code == cok())
    (r.code, h)

  proc read(h: ptr LogosRouteHandle): CErrorCode =
    let p = encodeCbor(cborMap((cbor("channel"), cbor(4'u64))))
    var outp: ptr UncheckedArray[uint8] = nil
    var n: csize_t = 0
    let r =
      h.vtable.call(h, cstring("read"), ptrTo(p), csize_t(p.len), addr outp, addr n)
    if r.code == cok():
      h.vtable.releaseResponse(h, outp, n)
    r.code

  proc subscribe(h: ptr LogosRouteHandle): CErrorCode =
    var id: LogosSubscriptionId
    h.vtable.subscribe(h, cstring(changedEvent), onEvent, nil, addr id).code

  proc publish(x: Case): ErrorCode =
    x.s.publish(x.p, changedEvent, encodeCbor(cborMap((cbor("value"), cbor(1'u64)))))

  proc release(h: ptr LogosRouteHandle) =
    h.vtable.release(h)

  proc waitUntil(what: string, cond: proc(): bool) =
    for _ in 0 ..< 5_000:
      if cond():
        return
      sleep(1)
    failCase("waited 5 s for " & what)

  template needCode(got: CErrorCode, want: ErrorCode, what: string) =
    need(got == cerr(want), what & ": " & $int(got) & ", not " & $want)

  proc onRead(
      user: pointer,
      r: LogosResult,
      response: ptr UncheckedArray[uint8],
      len: csize_t,
      owner: LogosResponseOwner,
  ) {.cdecl, gcsafe, raises: [], lcnCallback.} =
    if not response.isNil:
      owner.release(owner.state)
    cast[ptr Atomic[int]](user)[].store(int(r.code))

  proc prepareRead(h: ptr LogosRouteHandle, answer: ptr Atomic[int]): LogosAsyncCall =
    ## `read` as a prepared call, whose code goes to `answer` (-1 until then).
    answer[].store(-1)
    let p = encodeCbor(cborMap((cbor("channel"), cbor(4'u64))))
    var options = LogosAsyncOptions(
      abiVersion: AsyncCallAbiVersion, structSize: csize_t(sizeof(LogosAsyncOptions))
    )
    var callbacks = LogosAsyncCallbacks(
      abiVersion: AsyncCallAbiVersion,
      structSize: csize_t(sizeof(LogosAsyncCallbacks)),
      complete: onRead,
      userData: answer,
    )
    needCode h.vtable.prepareCall(
      h,
      cstring("read"),
      ptrTo(p),
      csize_t(p.len),
      addr options,
      addr callbacks,
      addr result,
    ).code, ecOk, "prepare_call"

  proc outcome(r: LogosNSRuntimeControlRenewRouteResponse): string =
    if r.session.isNone:
      return "none"
    case r.session.get.kind
    of LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_continued:
      "continued"
    of LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_not_continued:
      "not-continued"
    of LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_unconfirmed:
      "unconfirmed"

  # The cases --------------------------------------------------------------------------------

  standinCase "same_runtime":
    # [SPEC RUNTIME l.3598] The renewal is applied to the live handle.
    let x = newCase(order)
    let t0 = x.s.clock
    let (code, rec) = x.establish()
    needCode code, ecOk, "establish"
    need rec.invocation.isNone, "a direct route has a descriptor"
    let (m1, h1) = x.materialize(rec.route, 1)
    needCode m1, ecOk, "materialize"
    needCode subscribe(h1), ecOk, "subscribe"
    x.s.advanceClock(V - 1_000)
    let (r1, resp) = renew(rec.route, "renew-1")
    needCode r1, ecOk, "renew"
    need outcome(resp) == "none", "a session for a same-Runtime route"
    need resp.route.expires_at.get == uint64(t0 + V - 1_000 + V), "expires_at"
    x.s.setClock(t0 + V)
    need x.s.handleEnds(rec.route) == @[ecOk], "the handle ended at its old end"
    needCode read(h1), ecOk, "a call past the old end"
    need x.publish() == ecOk
    waitUntil("the event past the old end") do() -> bool:
      heard.load == 1
    x.s.setClock(t0 + V - 1_000 + V)
    need x.s.handleEnds(rec.route) == @[ecNotAuthorised], "it outlived the new end"
    need x.s.routeKind(rec.route) == rkRevoked
    needCode read(h1), ecNotAuthorised, "a call past the new end"
    need x.s.renewals(rec.route) == 1
    release(h1)
    x.s.stop()

  standinCase "same_runtime_control":
    # The control of `same_runtime`: with no renewal the handle ends.
    let x = newCase(order)
    let (_, rec) = x.establish()
    let (_, h1) = x.materialize(rec.route, 1)
    x.s.advanceClock(V)
    need x.s.handleEnds(rec.route) == @[ecNotAuthorised]
    release(h1)
    x.s.stop()

  standinCase "continued":
    # A session has its own end, which `continued` moves, and one is shared by
    # the route's handles.
    let x = newCase(order)
    x.s.script.remoteRoutes = true
    x.s.script.sessionValidityMs = 10_000
    let t0 = x.s.clock
    let (_, rec) = x.establish()
    need rec.invocation.isSome, "no descriptor for a remote route"
    let (m1, h1) = x.materialize(rec.route, 1)
    let (m2, h2) = x.materialize(rec.route, 2)
    needCode m1, ecOk, "materialize"
    needCode m2, ecOk, "a second handle on the live session"
    need x.s.sessionsMade(rec.route) == 1, "two sessions"
    release(h2)
    x.s.advanceClock(9_000)
    needCode read(h1), ecOk, "the other handle's release ended the session"
    let (r1, resp) = renew(rec.route, "renew-1")
    needCode r1, ecOk, "renew"
    need outcome(resp) == "continued", outcome(resp)
    need resp.route.invocation.isNone, "a descriptor with continued"
    let live = resp.session.get.arm_logos_NS_runtime_control_Renewal_session_continued
    need live.revision == 2, "revision " & $live.revision
    need live.expires_at == uint64(t0 + 19_000), "the session's expires_at"
    need live.valid_for_ms == 10_000, "valid_for_ms"
    need resp.route.expires_at.get == uint64(t0 + 9_000 + V)
    x.s.setClock(t0 + 18_999)
    needCode read(h1), ecOk, "the session ended at its old end"
    x.s.setClock(t0 + 19_000)
    needCode read(h1), ecNotAuthorised, "the session outlived its new end"
    need x.s.routeKind(rec.route) == rkReady, "the route ended with its session"
    release(h1)
    x.s.stop()

  standinCase "not_applied":
    # The three answers that leave the session at its end.
    let x = newCase(order)
    x.s.script.remoteRoutes = true
    x.s.script.sessionValidityMs = 10_000
    let (_, rec) = x.establish()
    let (_, h1) = x.materialize(rec.route, 1)
    x.s.advanceClock(9_000)
    for (does, says, descriptor) in [
      (rsUnconfirmed, "unconfirmed", false),
      (rsRefused, "not-continued", false),
      (rsPending, "not-continued", true),
    ]:
      withStage:
        x.s.script.renewSession = does
      let (code, resp) = renew(rec.route, "renew-" & $does)
      needCode code, ecOk, $does
      need outcome(resp) == says, $does & ": " & outcome(resp)
      need resp.route.invocation.isSome == descriptor, $does & "'s descriptor"
    # On the old session, though a descriptor is there.
    let (m2, h2) = x.materialize(rec.route, 2)
    needCode m2, ecOk, "materialize beside the old session"
    need x.s.sessionsMade(rec.route) == 1, "a second live session"
    x.s.advanceClock(1_000)
    need x.s.handleEnds(rec.route) == @[ecNotAuthorised, ecNotAuthorised],
      "the session's end moved"
    # The descriptor opens the next session, once.
    let (m3, h3) = x.materialize(rec.route, 3)
    needCode m3, ecOk, "materialize with the descriptor"
    need x.s.sessionsMade(rec.route) == 2
    x.s.endHandles(rec.route, ecTransport)
    needCode x.materialize(rec.route, 4)[0], ecNotReady, "a spent descriptor"
    # With no live session there is nothing to continue.
    withStage:
      x.s.script.renewSession = rsContinued
    let (_, resp) = renew(rec.route, "renew-none-live")
    need outcome(resp) == "not-continued" and resp.route.invocation.isSome,
      "a renewal without a live session: " & outcome(resp)
    let (m5, h5) = x.materialize(rec.route, 5)
    needCode m5, ecOk, "materialize after it"
    for h in [h1, h2, h3, h5]:
      release(h)
    x.s.stop()

  standinCase "replay":
    # [SPEC RUNTIME l.3327, l.3643] A replay leaves the descriptor out, says
    # `unconfirmed`, and changes nothing.
    let x = newCase(order)
    x.s.script.remoteRoutes = true
    x.s.script.sessionValidityMs = 10_000
    let (_, rec) = x.establish("open")
    let (again, rec2) = x.establish("open")
    needCode again, ecOk, "establish replayed"
    need rec2.route == rec.route and rec.invocation.isSome and rec2.invocation.isNone,
      "the replayed route's descriptor"
    let (_, h1) = x.materialize(rec.route, 1)
    x.s.advanceClock(5_000)
    let (_, resp) = renew(rec.route, "renew-1")
    need outcome(resp) == "continued"
    x.s.advanceClock(1_000)
    let (code, resp2) = renew(rec.route, "renew-1")
    needCode code, ecOk, "renew replayed"
    need outcome(resp2) == "unconfirmed" and resp2.route.invocation.isNone,
      "a replayed renewal: " & outcome(resp2)
    need resp2.route.expires_at == resp.route.expires_at, "the replay renewed"
    need x.s.renewals(rec.route) == 1, "the replay was counted"
    release(h1)
    x.s.stop()

  standinCase "refused":
    # A refused renewal ends nothing, and a refused call leaves its handle.
    let x = newCase(order)
    let t0 = x.s.clock
    let (_, rec) = x.establish()
    let (_, h1) = x.materialize(rec.route, 1)
    withStage:
      x.s.script.renewFail = cerr(ecNotAuthorised)
      x.s.script.refuseCalls = 1
      x.s.script.refuseCode = cerr(ecNotReady)
    needCode renew(rec.route, "renew-1")[0], ecNotAuthorised, "renew"
    needCode read(h1), ecNotReady, "the refused call"
    needCode read(h1), ecOk, "the next call"
    need x.s.routeKind(rec.route) == rkReady and x.s.handleEnds(rec.route) == @[ecOk],
      "a refusal ended something"
    x.s.setClock(t0 + V)
    need x.s.handleEnds(rec.route) == @[ecNotAuthorised], "a refused renewal extended"
    withStage:
      x.s.script.renewFail = cok()
    needCode renew(rec.route, "renew-2")[0], ecNotAuthorised, "a late renewal"
    need x.s.renewals(rec.route) == 2
    release(h1)
    x.s.stop()

  standinCase "calls_counted":
    # Each call that a consumer makes on a route handle, in both forms, whether
    # it is refused or its provider runs or not. Runtime Control's do not count.
    let x = newCase(order)
    let (_, rec) = x.establish()
    let (_, h1) = x.materialize(rec.route, 1)
    need x.s.routeCalls(x.c) == 0, "Runtime Control's calls were counted"
    needCode read(h1), ecOk, "a blocking call"
    need x.s.routeCalls(x.c) == 1 and meterRuns.load == 1
    withStage:
      x.s.script.refuseCalls = 1
      x.s.script.refuseCode = cerr(ecNotReady)
    needCode read(h1), ecNotReady, "the refused call"
    need x.s.routeCalls(x.c) == 2 and meterRuns.load == 1
    let answer = createShared(Atomic[int])
    var call = prepareRead(h1, answer)
    call.vtable.release(addr call)
    need x.s.routeCalls(x.c) == 2, "a call that was not submitted was counted"
    call = prepareRead(h1, answer)
    call.vtable.submit(addr call)
    waitUntil("the prepared call") do() -> bool:
      answer[].load != -1
    call.vtable.release(addr call)
    need answer[].load == 0 and x.s.routeCalls(x.c) == 3 and meterRuns.load == 2
    # An end that meets an admitted call: the blocking one's provider runs all the
    # same, the prepared one's does not. So a meter's own count says less.
    withStage:
      x.s.script.endAt = epWhileAdmitted
      x.s.script.endReason = cerr(ecNotAuthorised)
    needCode read(h1), ecTransport, "a blocking call that the end met"
    need x.s.routeCalls(x.c) == 4 and meterRuns.load == 3
    release(h1)
    let (_, rec2) = x.establish("again")
    let (_, h2) = x.materialize(rec2.route, 2)
    withStage:
      x.s.script.endAt = epWhileAdmitted
      x.s.script.endReason = cerr(ecNotAuthorised)
    call = prepareRead(h2, answer)
    call.vtable.submit(addr call)
    waitUntil("the prepared call that the end met") do() -> bool:
      answer[].load != -1
    call.vtable.release(addr call)
    need answer[].load == int(cerr(ecTransport)), "it answered " & $answer[].load
    need x.s.routeCalls(x.c) == 5 and meterRuns.load == 3
    release(h2)
    x.s.stop()

  standinCase "event_lost":
    # [SPEC RUNTIME l.960-961] The subscription ends, its handle goes on, and
    # the event is refused until a renewal allows it again.
    let x = newCase(order)
    let (_, rec) = x.establish()
    let (_, h1) = x.materialize(rec.route, 1)
    needCode subscribe(h1), ecOk, "subscribe"
    withStage:
      x.s.script.renewLosesEvent = toName(changedEvent)
    needCode renew(rec.route, "renew-1")[0], ecOk, "renew"
    waitUntil("the subscription's end") do() -> bool:
      subEnded.load == ord(ecNotAuthorised)
    need x.publish() == ecOk
    need heard.load == 0, "an event after the subscription's end"
    needCode read(h1), ecOk, "the handle ended"
    needCode subscribe(h1), ecNotAuthorised, "a subscription to the lost event"
    need x.s.subscribesMade(x.c, changedEvent) == 1 and
      x.s.subscribed(x.c, changedEvent) == 0
    withStage:
      x.s.script.renewLosesEvent = toName("")
    needCode renew(rec.route, "renew-2")[0], ecOk, "renew again"
    needCode subscribe(h1), ecOk, "a subscription once it is allowed"
    release(h1)
    x.s.stop()

  type Dial = object ## a `materialize_route` on a thread of its own
    x: Case
    route: string
    code: Atomic[int]

  var
    dial: Dial
    dialThread: Thread[void]

  proc dialNow() {.thread.} =
    {.cast(gcsafe).}:
      let (code, h) = dial.x.materialize(dial.route, 1)
      if code == cok():
        release(h)
      dial.code.store(int(code))

  proc startDial(x: Case, route: string) =
    dial.x = x
    dial.route = route
    dial.code.store(-1)
    createThread(dialThread, dialNow)
    waitUntil("the held materialize_route") do() -> bool:
      x.s.materializesHeld == 1

  standinCase "slow_materialize":
    # It waits outside the lock, and goes on when the test lets it.
    let x = newCase(order)
    let (_, rec) = x.establish()
    x.s.holdMaterialize(true)
    startDial(x, rec.route)
    needCode renew(rec.route, "beside")[0], ecOk, "a request beside it"
    need dial.code.load == -1, "it did not wait"
    x.s.holdMaterialize(false)
    joinThread(dialThread)
    needCode CErrorCode(dial.code.load), ecOk, "materialize"
    # A local one ends with its route; a remote one does not (as core's).
    x.s.holdMaterialize(true)
    startDial(x, rec.route)
    needCode closeRoute(rec.route), ecOk, "close"
    joinThread(dialThread)
    needCode CErrorCode(dial.code.load), ecNotReady, "after the local route's end"
    withStage:
      x.s.script.remoteRoutes = true
    let (_, far) = x.establish("remote")
    startDial(x, far.route)
    needCode closeRoute(far.route), ecOk, "close the remote one"
    sleep(50)
    need dial.code.load == -1, "a close cut a remote dial short"
    x.s.holdMaterialize(false)
    joinThread(dialThread)
    needCode CErrorCode(dial.code.load), ecNotReady, "after the remote route's end"
    x.s.stop()

  standinCase "slow_materialize_stop":
    # The consumer's stop ends it: its destroy may wait for the thread.
    let x = newCase(order)
    withStage:
      x.s.script.remoteRoutes = true
    let (_, rec) = x.establish()
    x.s.holdMaterialize(true)
    startDial(x, rec.route)
    destroyHook = proc() {.nimcall, gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        joinThread(dialThread)
    x.s.stop()
    needCode CErrorCode(dial.code.load), ecNotReady, "at the stop"

  proc connect(
      x: Case, b = rc, wrongRoot = false, endpoint = remoteEndpoint()
  ): (CErrorCode, ptr LogosRuntimeControlBinding) =
    let o = createShared(LogosRuntimeControlBinding)
    var root = rc.vtable.schemaRoot
    if wrongRoot:
      root[0] = root[0] xor 1
    let r =
      rc.vtable.connectRemote(b, ptrTo(endpoint), csize_t(endpoint.len), addr root, o)
    (r.code, o)

  standinCase "admission":
    # [SPEC RUNTIME §9.3.9.2] Routes under an admission end with it, and a live
    # one is shared. Its own decisions are no end of theirs: the Runtime
    # refreshes them by itself, and they bound no `expires_at`.
    let x = newCase(order)
    x.s.script.admissionValidityMs = 100_000
    let t0 = x.s.clock
    let (c1, b1) = x.connect()
    needCode c1, ecOk, "connect_remote"
    needCode x.connect(b = b1)[0], ecInvalidParams, "through an acquired binding"
    needCode x.connect(wrongRoot = true)[0], ecVersionMismatch, "another contract"
    needCode x.connect(endpoint = @[0xA0'u8])[0], ecInvalidParams, "another endpoint"
    let (e1, rec) = x.establish("open", b1)
    needCode e1, ecOk, "establish"
    need rec.invocation.isSome and rec.expires_at.get == uint64(t0 + V)
    needCode x.materialize(rec.route, 7)[0],
      ecNotAuthorised, "materialize through the other binding"
    let (m1, h1) = x.materialize(rec.route, 1, b1)
    needCode m1, ecOk, "materialize"
    proc renewed(at: int64, key: string, b: ptr LogosRuntimeControlBinding) =
      x.s.setClock(t0 + at)
      let (code, resp) = renew(rec.route, key, b)
      needCode code, ecOk, key
      need resp.route.expires_at.get == uint64(t0 + at + V), key & ": its end"

    renewed(59_000, "renew-1", b1)
    # A second binding shares the admission, also once the first is released: the
    # route holds it.
    b1.vtable.release(b1)
    let (c2, b2) = x.connect()
    needCode c2, ecOk, "connect again"
    need x.s.admissionsMade(x.c) == 1, "a live admission was not shared"
    need x.s.bindingsHeld(x.c) == 1
    needCode read(h1), ecOk, "the release ended the route"
    # Two refreshes, which only the count shows.
    renewed(118_000, "renew-2", b2)
    renewed(177_000, "renew-3", b2)
    renewed(236_000, "renew-4", b2)
    renewed(290_000, "renew-5", b2)
    let refreshes = x.s.admissionRefreshes(x.c)
    need refreshes == 2, $refreshes & " refreshes"
    need x.s.admissionsMade(x.c) == 1, "a refresh is a new admission"
    needCode read(h1), ecOk, "a refresh ended the handle"
    # The next one fails, and the admission ends with the decision it has: the
    # route is revoked, the handle ends, requests are refused.
    x.s.script.refreshFails = true
    x.s.setClock(t0 + 299_999)
    needCode read(h1), ecOk, "before the decision's end"
    x.s.setClock(t0 + 300_000)
    need x.s.routeKind(rec.route) == rkRevoked, "the route goes on"
    need x.s.handleEnds(rec.route) == @[ecNotAuthorised]
    needCode renew(rec.route, "renew-6", b2)[0], ecNotAuthorised, "renew after the end"
    needCode x.establish("open-2", b2)[0], ecNotAuthorised, "establish after the end"
    need x.s.admissionRefreshes(x.c) == 2, "a failed refresh was counted"
    # A new one once nothing holds the old.
    release(h1)
    b2.vtable.release(b2)
    x.s.script.refreshFails = false
    let (c3, b3) = x.connect()
    needCode c3, ecOk, "connect once more"
    need x.s.admissionsMade(x.c) == 2, "an ended admission was given again"
    let (_, rec3) = x.establish("open-3", b3)
    x.s.endAdmissions(x.c)
    need x.s.routeKind(rec3.route) == rkRevoked, "an end by policy"
    b3.vtable.release(b3)
    x.s.stop()

  standinCase "admission_closed":
    # The route closed by name before the release: nothing holds the admission.
    let x = newCase(order)
    x.s.script.admissionValidityMs = 100_000
    let (_, b1) = x.connect()
    let (_, rec) = x.establish("open", b1)
    x.s.advanceClock(5_000)
    needCode closeRoute(rec.route, b1), ecOk, "close"
    need x.s.closes(rec.route) == 1
    b1.vtable.release(b1)
    let (_, b2) = x.connect()
    need x.s.admissionsMade(x.c) == 2, "the closed route kept the old admission"
    b2.vtable.release(b2)
    x.s.stop()

  standinCase "admission_long_away":
    # A clock that jumps a year, over decisions of one millisecond; then a script
    # that gives them no validity any more.
    let x = newCase(order)
    x.s.script.admissionValidityMs = 1
    let (_, b1) = x.connect()
    x.s.advanceClock(365 * 86_400_000'i64)
    let refreshed = x.s.admissionRefreshes(x.c)
    need refreshed == 365 * 86_400_000, "refreshed " & $refreshed & " times"
    let (_, rec) = x.establish("open", b1)
    x.s.script.admissionValidityMs = 0
    x.s.advanceClock(1)
    need x.s.routeKind(rec.route) == rkRevoked, "no validity, and the admission lives"
    b1.vtable.release(b1)
    x.s.stop()

  # What the witness catches: each of these children must fail with its line.

  standinCase "witness_unreleased":
    let x = newCase(order)
    x.s.script.admissionValidityMs = 100_000
    discard x.connect()
    x.s.stop()

  standinCase "witness_released_twice":
    let x = newCase(order)
    x.s.script.admissionValidityMs = 100_000
    let (_, b1) = x.connect()
    let again = b1[]
    b1.vtable.release(b1)
    again.vtable.release(unsafeAddr again)

  standinCase "witness_used_after":
    let x = newCase(order)
    x.s.script.admissionValidityMs = 100_000
    let (_, b1) = x.connect()
    let again = b1[]
    b1.vtable.release(b1)
    discard x.establish("open", unsafeAddr again)

  standinCase "unserved_connect":
    let x = newCase(order)
    discard x.connect()

  proc everyOrder(id: string) =
    for (o, r) in runOrders(id):
      checkpoint id & " under " & $o & ": " & r.describe
      check r.passed

  proc failsWith(id, line: string) =
    let r = runChild(id)
    checkpoint r.describe
    check not r.passed
    check line in r.describe

  suite "the stand-in for route leases (docs/ROUTE-LEASE.md R10) [IMPL]":
    test "a same-Runtime renewal moves the live handle's end; control: without one it ends":
      everyOrder "same_runtime"
      everyOrder "same_runtime_control"

    test "a remote route's session is shared, has its own end, and continues":
      everyOrder "continued"

    test "a renewal that is not applied leaves the session at its end":
      everyOrder "not_applied"

    test "a replay leaves the descriptor out and renews nothing":
      everyOrder "replay"

    test "a refused renewal and a refused call end nothing":
      everyOrder "refused"

    test "the calls that a consumer makes on its handles are counted":
      everyOrder "calls_counted"

    test "a renewal can take an event away, and its handle goes on":
      everyOrder "event_lost"

    test "a materialize_route that takes its time":
      everyOrder "slow_materialize"
      everyOrder "slow_materialize_stop"

    test "connect_remote: an admission, its refreshes, its sharing and its end":
      everyOrder "admission"
      everyOrder "admission_closed"
      everyOrder "admission_long_away"

    test "the witness on an acquired binding; connect_remote only when asked":
      failsWith "witness_unreleased",
        "an acquired Runtime Control binding not released when _MODULE_destroy returned"
      failsWith "witness_released_twice",
        "a second release of an acquired Runtime Control binding"
      failsWith "witness_used_after",
        "a Runtime Control operation after its acquired binding's release"
      failsWith "unserved_connect", "the library called connect_remote"

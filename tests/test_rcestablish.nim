## Tests for `testing/rcestablish`: an `establish_route` request read as the
## Runtime reads one, and its answers with no provider ready, shared by
## lcn-conform's route-refusing binding and the consumer stand-in [IMPL;
## Fable's conform-route-refusal decision B3, B7]. Core's
## `test_standin_runtime` holds the stand-in to the Runtime's answer itself.

import unittest2
import results
import logos_sdk_common/abi/cstatus
import logos_sdk_common/codegen/common_types
import logos_sdk_common/testing/rcestablish
when defined(posix):
  import logos_sdk_common/[cbor, commitment]
  import logos_sdk_common/base/hex
  import logos_sdk_common/iface/[accept, provider, surface]
  import logos_sdk_common/testing/standin/contracts

const InChild = defined(posix) and not defined(ios) and not defined(android)
  ## A stage runs in a child process of this program
when InChild:
  import std/[algorithm, atomics, os, typedthreads]
  import logos_sdk_common/abi/types
  import logos_sdk_common/base/perthread {.all.} # `pending`: a thread's tables
  import logos_sdk_common/contracts/rc_types
  import logos_sdk_common/testing/standin
  from logos_sdk_common/testing/kitruntime import activeContext
  from logos_sdk_common/testing/standin/core import copyBuf, locked, stage
  from logos_sdk_common/testing/standin/events import stagePublishOp

func sel(b: uint8): seq[byte] =
  ## A method selector: 32 bytes [SPEC RUNTIME §9.3.2, route_access], the
  ## first one `b`.
  result = newSeq[byte](32)
  result[0] = b

func request(
    root = newSeq[byte](32),
    all = false,
    provider = false,
    methods: seq[seq[byte]] = @[],
): LogosNSRuntimeControlEstablishRouteRequest =
  LogosNSRuntimeControlEstablishRouteRequest(
    request_key: "k",
    contract: SchemaCommitment(schema_root: root),
    cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
      kind:
        if all:
          LogosNSRuntimeControlProviderRequirementCardinalityKind.All_runtime_visible
        else:
          LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
    ),
    provider:
      if provider:
        Opt.some(LogosNSRuntimeModuleProviderAddress(provider: "p"))
      else:
        Opt.none(LogosNSRuntimeModuleProviderAddress),
    access: LogosNSRuntimeControlRouteAccess(
      methods:
        if methods.len > 0:
          Opt.some(methods)
        else:
          Opt.none(seq[seq[byte]])
    ),
  )

proc refusal(req: LogosNSRuntimeControlEstablishRouteRequest): InvocationFailure =
  let bytes = req.encode().get
  let r = establishRequest(bytes)
  check r.isErr
  if r.isErr:
    r.error
  else:
    InvocationFailure()

when defined(posix):
  const AlertDoc =
    "_interface = \"alert\"\n\nalert.clear_request = {}\nalert.clear_response = {}\n\n" &
    "alert.raised_event = {}\n"
  let
    alert = acceptContractSet(AlertDoc).tryGet.primary
    siren = acceptBinding(
      "siren",
      Opt.some(
        "_module = \"siren\"\n_implements = [h'" & toHex(alert.root) & "']\n\n" &
          "_sensitive = [\"siren.hum_request\"]\n\n" &
          "siren.test_request = {}\nsiren.test_response = {}\n\n" &
          "siren.hum_request = {}\nsiren.hum_response = {}\n\n" &
          "siren.rang_event = {}\n\nsiren.fell_event = {}\n"
      ),
      [AlertDoc],
    ).tryGet
    sirenRoot = siren.primary.get.root

  proc rootOf(c: Contract, name: string): seq[byte] =
    @(declarationRoot(c.model, c.model.find(name).get))

  proc access(
      methods, publish, subscribe = Opt.none(seq[seq[byte]])
  ): LogosNSRuntimeControlRouteAccess =
    LogosNSRuntimeControlRouteAccess(
      methods: methods, publish_events: publish, subscribe_events: subscribe
    )

when InChild:
  proc sirenName(): cstring {.cdecl, gcsafe, raises: [].} =
    "siren"

  var
    sirenBytes: seq[byte] ## the child's main thread only
    heard: array[2, Atomic[int]] ## the siren's two events, as `onEvent` got them
    published: array[2, Atomic[int]] ## what `test` read when it published them

  const SirenEvents = ["siren.rang_event", "siren.fell_event"]

  proc raw(bytes: openArray[byte]): ptr UncheckedArray[uint8] =
    cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0])

  proc sirenSurface(outLen: ptr csize_t): ptr uint8 {.cdecl, gcsafe, raises: [].} =
    {.cast(gcsafe).}:
      outLen[] = csize_t(sirenBytes.len)
      addr sirenBytes[0]

  proc sirenDispatch(
      module: ptr LogosModuleContext,
      methodName: cstring,
      params: ptr UncheckedArray[uint8],
      paramsLen: csize_t,
      outResp: ptr ptr UncheckedArray[uint8],
      outLen: ptr csize_t,
  ): LogosResult {.cdecl, gcsafe, raises: [].} =
    ## Every method answers `{}`, and publishes the siren's events in its call's
    ## scope. The boundary answers `logos.schema`, no module.
    if $methodName == "schema":
      return LogosResult(code: CErrorCode(ord(ecModule)))
    let call = activeContext
    for i, name in SirenEvents:
      published[i].store(
        int(call.vtable.publish(call, cstring(name), raw([0xA0'u8]), 1).code)
      )
    let buf = cast[ptr UncheckedArray[uint8]](allocShared0(1))
    buf[0] = 0xA0
    outResp[] = buf
    outLen[] = 1

  proc sirenFree(
      module: ptr LogosModuleContext, p: pointer
  ) {.cdecl, gcsafe, raises: [].} =
    if not p.isNil:
      deallocShared(p)

  proc sirenSubmit(
      module: ptr LogosModuleContext, invocation: ptr LogosProviderInvocation
  ) {.cdecl, gcsafe, raises: [].} =
    ## A deferred surface that answers nothing.
    discard

  type Answered = object ## a prepared call's end
    done: Atomic[bool]
    code: CErrorCode
    bytes: array[4096, uint8]
    len: int

  proc onAnswer(
      userData: pointer,
      res: LogosResult,
      response: ptr UncheckedArray[uint8],
      len: csize_t,
      owner: LogosResponseOwner,
  ) {.cdecl, gcsafe, raises: [].} =
    let a = cast[ptr Answered](userData)
    a.code = res.code
    if not response.isNil and int(len) <= a.bytes.len:
      a.len = int(len)
      copyMem(addr a.bytes[0], response, a.len)
      owner.release(owner.state)
    a.done.store(true)

  proc onEvent(
      name: cstring, data: ptr UncheckedArray[uint8], len: csize_t, userData: pointer
  ) {.cdecl, gcsafe, raises: [].} =
    for i, known in SirenEvents:
      if $name == known:
        heard[i] += 1

  type Elsewhere = object ## a route's calls on a thread of their own
    h: ptr LogosRouteHandle
    test, hum: CErrorCode
    loaded: bool ## the thread came to hold the Runtime Control schema

  proc callElsewhere(e: ptr Elsewhere) {.thread.} =
    for (name, code) in [(cstring("test"), addr e.test), (cstring("hum"), addr e.hum)]:
      var
        answer: ptr UncheckedArray[uint8]
        len: csize_t
      code[] = e.h.vtable.call(e.h, name, raw([0xA0'u8]), 1, addr answer, addr len).code
      if not answer.isNil:
        e.h.vtable.releaseResponse(e.h, answer, len)
    let tables = pending
    discard rcSchema()
    e.loaded = pending == tables

  proc elsewhere(h: ptr LogosRouteHandle): Elsewhere =
    var t: Thread[ptr Elsewhere]
    result.h = h
    createThread(t, callElsewhere, addr result)
    joinThread(t)

  const
    Fine = CErrorCode(ord(ecOk))
    Invalid = CErrorCode(ord(ecInvalidParams))
    Refused = CErrorCode(ord(ecNotAuthorised))

  template sirenCase(id: string, body: untyped) =
    ## A stage with the siren as its provider and as its consumer, whose binding a
    ## case uses as the module would. No init runs: the siren has no state.
    standinCase id:
      sirenBytes = callSurfaceDescriptor(siren).tryGet
      let
        s = newStage(order)
        lib = Library(
          name: sirenName,
          callSurface: sirenSurface,
          dispatch: sirenDispatch,
          free: sirenFree,
        )
      discard s.provider(lib)
      discard s.consumer(lib)
      locked:
        stage.providers[0].started = true
      var rc {.inject.} = addr stage.consumers[0].binding
      var asked = 0

      proc establish(
          root: ContractRoot, a = access()
      ): (CErrorCode, string, seq[LogosNSRuntimeControlRouteRecord]) {.inject.} =
        ## The status, its message, and the routes made.
        inc asked
        var req = request(root = @root)
        req.request_key = "k" & $asked
        req.access = a
        let bytes = req.encode().get
        var
          answer: ptr UncheckedArray[uint8]
          len: csize_t
        let r = rc.vtable.call(
          rc, "establish_route", raw(bytes), csize_t(bytes.len), addr answer, addr len
        )
        result = (r.code, (if r.message.isNil: "" else: $r.message), @[])
        if not answer.isNil:
          result[2] = LogosNSRuntimeControlEstablishRouteResponse.decode(
            answer.toOpenArray(0, int(len) - 1)
          ).get.routes
          rc.vtable.releaseResponse(rc, answer, len)

      proc materialize(
          route: string, root: ContractRoot, h: ptr LogosRouteHandle
      ): CErrorCode {.inject, used.} =
        let schema = encodeCbor(schemaResponse(siren, root).tryGet)
        var expected = root
        rc.vtable.materializeRoute(
          rc, cstring(route), addr expected, raw(schema), csize_t(schema.len), h
        ).code

      proc renew(route: string): LogosNSRuntimeControlRouteRecord {.inject, used.} =
        ## The record of `route`, renewed.
        inc asked
        let bytes = LogosNSRuntimeControlRenewRouteRequest(
          request_key: "k" & $asked, route: route
        ).encode().get
        var
          answer: ptr UncheckedArray[uint8]
          len: csize_t
        need(
          rc.vtable.call(
            rc, "renew_route", raw(bytes), csize_t(bytes.len), addr answer, addr len
          ).code == Fine,
          "renewed",
        )
        result = LogosNSRuntimeControlRenewRouteResponse.decode(
          answer.toOpenArray(0, int(len) - 1)
        ).get.route
        rc.vtable.releaseResponse(rc, answer, len)

      proc open(
          root: ContractRoot, a = access()
      ): ptr LogosRouteHandle {.inject, used.} =
        ## A handle on a new route.
        let (code, message, made) = establish(root, a)
        need(code == Fine and made.len == 1, "no route: " & message)
        need(made[0].access == a, "the record's access list")
        result = createShared(LogosRouteHandle)
        need(materialize(made[0].route, root, result) == Fine, "materialized")

      proc ask(
          h: ptr LogosRouteHandle, name: string
      ): (CErrorCode, string) {.inject, used.} =
        ## A call of `name` with `{}`: its status and message.
        var
          answer: ptr UncheckedArray[uint8]
          len: csize_t
        let r =
          h.vtable.call(h, cstring(name), raw([0xA0'u8]), 1, addr answer, addr len)
        if not answer.isNil:
          h.vtable.releaseResponse(h, answer, len)
        (r.code, (if r.message.isNil: "" else: $r.message))

      proc listen(
          h: ptr LogosRouteHandle, name: string
      ): (CErrorCode, string) {.inject, used.} =
        ## A subscription to `name`: its status and message.
        var made: LogosSubscriptionId
        let r = h.vtable.subscribe(h, cstring(name), onEvent, nil, addr made)
        (r.code, (if r.message.isNil: "" else: $r.message))

      body

  sirenCase "access list":
    need(establish(sirenRoot)[0] == Fine, "no list")
    let own = access(methods = Opt.some(@[rootOf(siren.primary.get, "siren.test")]))
    need(establish(sirenRoot, own)[0] == Fine, "the contract's own method")
    let other = access(methods = Opt.some(@[rootOf(alert, "alert.clear")]))
    let (code, message, _) = establish(sirenRoot, other)
    need(
      code == Invalid and
        message == "a method root is not a method of the selected contract",
      "the interface's method",
    )
    need(stage.nRoutes == 2, "a refused request makes no route")

  sirenCase "interface route":
    for (root, mine, other, event, otherEvent) in [
      (alert.root, "clear", "test", "alert.raised_event", "siren.rang_event"),
      (sirenRoot, "test", "clear", "siren.rang_event", "alert.raised_event"),
    ]:
      let (code, message, made) = establish(root)
      need(code == Fine and made.len == 1, mine & ": no route: " & message)
      need(made[0].expected_contract.get.schema_root == @root, mine & ": its record")
      need(made[0].target_provider.provider == "siren-0", mine & ": its provider")
      # The access list is read under the contract asked for.
      let (c, oc) =
        if root == sirenRoot:
          (siren.primary.get, alert)
        else:
          (alert, siren.primary.get)
      let ownName = c.model.namespace & "." & mine
      let otherName = oc.model.namespace & "." & other
      need(
        establish(root, access(methods = Opt.some(@[rootOf(c, ownName)])))[0] == Fine,
        mine & ": its own method listed",
      )
      need(
        establish(root, access(methods = Opt.some(@[rootOf(oc, otherName)])))[0] ==
          Invalid,
        mine & ": the other contract's method listed",
      )
      # Only the contract's own input and root materialize it.
      let wrong = (if root == sirenRoot: alert.root else: sirenRoot)
      var none = createShared(LogosRouteHandle)
      need(
        materialize(made[0].route, wrong, none) == CErrorCode(ord(ecVersionMismatch)),
        mine & ": the other contract's input",
      )
      let h = createShared(LogosRouteHandle)
      need(materialize(made[0].route, root, h) == Fine, mine & ": materialized")
      need(ask(h, mine)[0] == Fine, mine & ": called")
      need(
        ask(h, other)[0] == CErrorCode(ord(ecMethodNotFound)),
        mine & ": the other contract's method",
      )
      var id: LogosSubscriptionId
      need(
        h.vtable.subscribe(h, cstring(event), onEvent, nil, addr id).code == Fine,
        mine & ": its event",
      )
      need(h.vtable.unsubscribe(h, id).code == Fine, mine & ": unsubscribed")
      need(
        listen(h, otherEvent) ==
          (Refused, otherEvent & " is not an event of the selected contract"),
        mine & ": the other contract's event",
      )
      h.vtable.release(h)
    var unknown = sirenRoot
    unknown[0] = unknown[0] xor 1
    need(
      establish(unknown)[0] == CErrorCode(ord(ecNotReady)),
      "a contract that the provider does not expose",
    )

  sirenCase "schema":
    var
      deferred = LogosAsyncProviderApi(submit: sirenSubmit)
      answered = createShared(Answered)
    for surface in ["dispatch", "deferred"]:
      if surface == "deferred":
        locked:
          stage.providers[0].api = addr deferred
      for root in [sirenRoot, alert.root]:
        let
          what =
            surface & (if root == sirenRoot: ", the module" else: ", the interface")
          expected = encodeCbor(schemaResponse(siren, root).tryGet)
          h = createShared(LogosRouteHandle)
        need(
          materialize(establish(root)[2][0].route, root, h) == Fine,
          what & ": materialized",
        )
        var
          answer: ptr UncheckedArray[uint8]
          len: csize_t
        need(
          h.vtable.call(h, "schema", raw([0xA0'u8]), 1, addr answer, addr len).code ==
            Fine,
          what & ": called",
        )
        need(@(answer.toOpenArray(0, int(len) - 1)) == expected, what & ": its answer")
        h.vtable.releaseResponse(h, answer, len)
        need(
          h.vtable.call(h, "schema", raw([0x80'u8]), 1, addr answer, addr len).code ==
            Invalid,
          what & ": a request that is no logos.schema_request",
        )
        reset(answered[])
        var
          options = LogosAsyncOptions(
            abiVersion: AsyncCallAbiVersion,
            structSize: csize_t(sizeof(LogosAsyncOptions)),
            hasTimeout: true,
            timeoutMs: 5000,
          )
          callbacks = LogosAsyncCallbacks(
            abiVersion: AsyncCallAbiVersion,
            structSize: csize_t(sizeof(LogosAsyncCallbacks)),
            complete: onAnswer,
            userData: answered,
          )
          prepared: LogosAsyncCall
        need(
          h.vtable.prepareCall(
            h, "schema", raw([0xA0'u8]), 1, addr options, addr callbacks, addr prepared
          ).code == Fine,
          what & ": prepared",
        )
        prepared.vtable.submit(addr prepared)
        while not answered.done.load:
          sleep(1)
        prepared.vtable.release(addr prepared)
        need(answered.code == Fine, what & ": a prepared call")
        need(
          @(answered.bytes.toOpenArray(0, answered.len - 1)) == expected,
          what & ": a prepared call's answer",
        )
        h.vtable.release(h)

  # The lists of a route's access, applied (RUNTIME l.3133-3148) ---------------------------

  let
    own = siren.primary.get
    common = siren.context.commonModel
    schemaRoot = @(declarationRoot(common, common.find("logos.schema").get))
  const
    OutsideCall = (Refused, "the method is outside the route's access")
    OutsideEvent = (Refused, "the event is outside the route's access")

  sirenCase "listed method":
    let h = open(sirenRoot, access(methods = Opt.some(@[rootOf(own, "siren.test")])))
    need(ask(h, "test")[0] == Fine, "the listed method")
    need(ask(h, "hum") == OutsideCall, "a method that is not listed")
    let none = open(sirenRoot, access(methods = Opt.some(newSeq[seq[byte]]())))
    need(ask(none, "test") == OutsideCall, "an empty list holds none")
    let every = open(sirenRoot)
    need(ask(every, "hum")[0] == Fine, "no list holds every one")

  sirenCase "listed schema":
    let h = open(sirenRoot, access(methods = Opt.some(@[rootOf(own, "siren.test")])))
    need(ask(h, "schema") == OutsideCall, "logos.schema is not listed")
    let only = open(sirenRoot, access(methods = Opt.some(@[schemaRoot])))
    need(ask(only, "schema")[0] == Fine, "logos.schema is listed")
    need(ask(only, "test") == OutsideCall, "and no method of the contract")

  sirenCase "listed subscription":
    let h =
      open(sirenRoot, access(subscribe = Opt.some(@[rootOf(own, SirenEvents[0])])))
    need(listen(h, SirenEvents[0])[0] == Fine, "the listed event")
    need(listen(h, SirenEvents[1]) == OutsideEvent, "an event that is not listed")
    need(listen(h, "rang")[0] == Invalid, "no event identifier")

  sirenCase "listed delivery":
    proc raiseBoth() =
      ## The siren's own publication of both, outside a call.
      for name in SirenEvents:
        need(
          stagePublishOp(addr stage.providers[0], cstring(name), raw([0xA0'u8]), 1) ==
            Fine,
          name & ": published",
        )

    let every = open(sirenRoot)
    for name in SirenEvents:
      need(listen(every, name)[0] == Fine, name)
    raiseBoth()
    need(heard[0].load == 1 and heard[1].load == 1, "no list: both arrive")
    need(ask(every, "test")[0] == Fine, "called")
    need(published[0].load == 0 and published[1].load == 0, "no list: both published")
    need(heard[0].load == 2 and heard[1].load == 2, "no list: both arrive in a call")
    every.vtable.release(every)
    let h = open(sirenRoot, access(publish = Opt.some(@[rootOf(own, SirenEvents[0])])))
    for name in SirenEvents:
      need(listen(h, name)[0] == Fine, name & ": subscribed to")
    raiseBoth()
    need(heard[0].load == 3, "the listed event arrives")
    need(heard[1].load == 2, "the other does not, and its publisher hears no error")
    need(ask(h, "test")[0] == Fine, "called")
    need(heard[0].load == 4 and heard[1].load == 2, "nor in a call")
    need(
      published[0].load == 0 and published[1].load == ord(ecNotAuthorised),
      "where the publisher reads NOT_AUTHORISED",
    )
    # The test's scripted delivery inside `subscribe` keeps to the list too.
    locked:
      stage.script.windowData = copyBuf([0xA0'u8])
      stage.script.subscribeWindow = true
    need(listen(h, SirenEvents[1])[0] == Fine, "subscribed to once more")
    var armed: bool
    locked:
      armed = stage.script.subscribeWindow
    need(armed and heard[1].load == 2, "nothing arrives inside subscribe")
    # On a route to the interface no event of the module's contract is published.
    let other = open(alert.root)
    need(ask(other, "clear")[0] == Fine, "called")
    need(
      published[0].load == ord(ecNotAuthorised) and
        published[1].load == ord(ecNotAuthorised),
      "the events of another contract",
    )

  sirenCase "listed record":
    let a = access(
      methods = Opt.some(@[schemaRoot]),
      publish = Opt.some(newSeq[seq[byte]]()),
      subscribe = Opt.some(@[rootOf(own, SirenEvents[0])]),
    )
    let (_, _, made) = establish(sirenRoot, a)
    need(made[0].access == a, "a new route's record")
    need(renew(made[0].route).access == a, "a renewal's record")

  sirenCase "listed renewal":
    # A renewal keeps the lists; what it may take away is an event's authority
    # (RUNTIME l.3327-3331, l.960), which the list goes on to hold.
    let a = access(
      methods = Opt.some(@[rootOf(own, "siren.test")]),
      subscribe = Opt.some(@[rootOf(own, SirenEvents[0])]),
    )
    locked:
      stage.script.routeValidityMs = 60_000
    let (_, _, made) = establish(sirenRoot, a)
    let route = made[0].route
    let h = createShared(LogosRouteHandle)
    need(materialize(route, sirenRoot, h) == Fine, "materialized")
    for (what, lost) in [("", ""), ("renewed", SirenEvents[0]), ("renewed again", "")]:
      if what != "":
        locked:
          stage.script.renewLosesEvent = toName(lost)
        need(renew(route).access == a, what & ": the record's lists")
      let e = elsewhere(h)
      need(e.test == Fine and e.hum == Refused, what & ": the listed method alone")
      need(not e.loaded, what & ": a call loads no Runtime Control schema")
      need(
        listen(h, SirenEvents[0])[0] == (if lost == "": Fine else: Refused),
        what & ": the listed event",
      )
      need(listen(h, SirenEvents[1]) == OutsideEvent, what & ": the other event")
    let every = elsewhere(open(sirenRoot))
    need(every.test == Fine and every.hum == Fine, "no list")
    need(not every.loaded, "no list: a call loads no Runtime Control schema")

  proc ascending(roots: seq[seq[byte]]): seq[seq[byte]] =
    ## As an access list holds them.
    roots.sorted(
      proc(a, b: seq[byte]): int =
        cmp(toHex(a), toHex(b))
    )

  sirenCase "marked remote":
    # `hum` has a marked payload; the interface has none.
    let
      hum = rootOf(own, "siren.hum")
      test = rootOf(own, "siren.test")
    locked:
      stage.script.routeValidityMs = 60_000
    need(establish(sirenRoot)[0] == Fine, "a route in this Runtime may hold it")
    var made = 1

    proc refusedAndNot(at: string) =
      for (a, what) in [
        (access(), "no list, which permits every method"),
        (access(methods = Opt.some(ascending(@[test, hum]))), "listed"),
        # The Runtime reads the marks before the names of the list.
        (
          access(methods = Opt.some(ascending(@[rootOf(alert, "alert.clear"), hum]))),
          "listed beside another contract's method",
        ),
      ]:
        let (code, message, _) = establish(sirenRoot, a)
        need(
          code == Invalid and
            message ==
            "the route permits a marked method that the remote profile cannot carry",
          at & ", the marked method " & what & ": " & message,
        )
        need(stage.nRoutes == made, at & ": a refused request makes no route")
      for (root, a, what) in [
        (
          sirenRoot,
          access(methods = Opt.some(ascending(@[test, schemaRoot]))),
          "others",
        ),
        (sirenRoot, access(methods = Opt.some(newSeq[seq[byte]]())), "no method"),
        (alert.root, access(), "the interface"),
      ]:
        let (code, message, _) = establish(root, a)
        need(code == Fine, at & ", " & what & ": " & message)
        inc made

    locked:
      stage.script.remoteRoutes = true
    refusedAndNot("a remote route")
    locked:
      stage.script.remoteRoutes = false
      stage.script.admissionValidityMs = 60_000
    let
      endpoint = remoteEndpoint()
      acquired = createShared(LogosRuntimeControlBinding)
    var
      rcRoot = rc.vtable.schemaRoot
      until: uint64
    need(
      rc.vtable.connectRemote(
        rc, raw(endpoint), csize_t(endpoint.len), addr rcRoot, acquired, addr until
      ).code == Fine,
      "connected",
    )
    rc = acquired
    refusedAndNot("under an Open Admission")

suite "rcestablish: an establish_route request as the Runtime reads it [IMPL]":
  test "a valid request is read back as it was sent":
    let req = request(methods = @[sel(1), sel(2)])
    let r = establishRequest(req.encode().get)
    check r.isOk
    check r.get.request_key == "k"
    check r.get.contract.schema_root.len == 32
    check r.get.access.methods == Opt.some(@[sel(1), sel(2)])

  test "a request that does not decode is INVALID_PARAMS":
    for bytes in [newSeq[byte](), @[0xFF'u8], @[0xA0'u8]]:
      let r = establishRequest(bytes)
      check r.isErr
      check r.error.code == ecInvalidParams
      check r.error.message == Opt.some("the establish_route request does not decode")

  test "the Runtime's INVALID_PARAMS refusals, in its order, with its messages":
    # Each request below also breaks every later rule, so the message shows
    # which rule the Runtime reads first.
    let unsorted =
      refusal(request(all = true, provider = true, methods = @[sel(2), sel(1)]))
    check unsorted.code == ecInvalidParams
    check unsorted.message == Opt.some("route_access.methods is not strictly ascending")
    let twice = refusal(request(methods = @[sel(1), sel(1)]))
    check twice.message == Opt.some("route_access.methods is not strictly ascending")
    let selector = refusal(request(all = true, provider = true))
    check selector.code == ecInvalidParams
    check selector.message == Opt.some(
      "a provider selector requires single cardinality"
    )
    # The schema holds a root to 32 bytes (`bstr .size 32`), so a shorter one
    # does not decode; the engine's own check, which `checkEstablish` copies,
    # is reached only by a request built in memory.
    let root = checkEstablish(request(root = newSeq[byte](31)))
    check root.isErr
    check root.error.code == ecInvalidParams
    check root.error.message == Opt.some("the contract root is not 32 bytes")

  test "no provider ready is NOT_READY; a consumer that may not discover it, NOT_AUTHORISED":
    check noProviderReady().code == ecNotReady
    check noProviderReady().message == Opt.some("no selected provider is ready")
    check notAuthorised().code == ecNotAuthorised
    check notAuthorised().message == Opt.some("not authorised")

when defined(posix): # as the stand-in
  suite "standin/contracts: what a route of the stand-in carries [IMPL]":
    test "[DECISIONS G1425] the selected contract alone, and not the interfaces whose documents its construction input holds":
      let
        own = sirenRoot
        iface = alert.root
        empty = encodeCbor(cborMap())
      for (root, methodName, event, other, otherEvent) in [
        (own, "test", "siren.rang_event", "clear", "alert.raised_event"),
        (iface, "clear", "alert.raised_event", "test", "siren.rang_event"),
      ]:
        checkpoint methodName
        var v =
          routeValidator(encodeCbor(schemaResponse(siren, root).tryGet), root).tryGet
        check knowsMethod(addr v, methodName)
        check requestFailure(addr v, methodName, empty).isNone
        check knowsEvent(addr v, event)
        check eventFailure(addr v, event, empty).isNone
        check not knowsMethod(addr v, other)
        check requestFailure(addr v, other, empty).get.code == ecMethodNotFound
        check not knowsEvent(addr v, otherEvent)
        check eventFailure(addr v, otherEvent, empty).isSome

    test "[DECISIONS G1425] an access list that names what the route's contract does not declare is INVALID_PARAMS, an interface's method or event among them":
      let
        own = siren.primary.get
        schema = rootOf(Contract(model: siren.context.commonModel), "logos.schema")
        NoMethod = "a method root is not a method of the selected contract"
        NoEvent = "an event root is not an event of the selected contract"
      for (root, mine, other) in [
        (
          sirenRoot,
          (own, "siren.test", "siren.rang_event"),
          (alert, "alert.clear", "alert.raised_event"),
        ),
        (
          alert.root,
          (alert, "alert.clear", "alert.raised_event"),
          (own, "siren.test", "siren.rang_event"),
        ),
      ]:
        let
          (c, m, e) = mine
          (oc, om, oe) = other
          meth = rootOf(c, m)
          event = Opt.some(@[rootOf(c, e)])
        for good in [
          access(),
          access(methods = Opt.some(newSeq[seq[byte]]())),
          access(methods = Opt.some(@[meth, schema])),
          access(Opt.some(@[meth]), event, event),
        ]:
          check siren.accessRefusal(root, good).isNone
        for (a, message) in [
          (access(methods = Opt.some(@[meth, rootOf(oc, om)])), NoMethod),
          (access(methods = Opt.some(@[sel(1)])), NoMethod),
          (access(methods = event), NoMethod),
          (access(publish = Opt.some(@[rootOf(oc, oe)])), NoEvent),
          (access(subscribe = Opt.some(@[rootOf(oc, oe)])), NoEvent),
          (access(subscribe = Opt.some(@[meth])), NoEvent),
        ]:
          let r = siren.accessRefusal(root, a)
          require r.isSome
          check r.get.code == ecInvalidParams
          check r.get.message == Opt.some(message)

when InChild:
  suite "standin: establish_route [IMPL]":
    test "[DECISIONS G1425] the stand-in's binding refuses such a list and makes no route":
      let (_, c) = runOrders("access list", {Order.runtime})[0]
      checkpoint c.describe
      check c.passed

    test "[DECISIONS G1425] an interface of a module with a contract of its own has routes: the record, the access list, the input, the calls and the events are the interface's":
      let (_, c) = runOrders("interface route", {Order.runtime})[0]
      checkpoint c.describe
      check c.passed

    test "[SPEC INTERFACE l.3246-3256] logos.schema answers with the documents of the route's contract, the interface's alone on a route to an interface, and never reaches the module":
      let (_, c) = runOrders("schema", {Order.runtime})[0]
      checkpoint c.describe
      check c.passed

    for (id, what) in [
      (
        "listed method",
        "a method that the route's list does not hold is NOT_AUTHORISED; an empty list holds none",
      ),
      ("listed schema", "logos.schema is NOT_AUTHORISED when the list lacks its root"),
      (
        "listed subscription",
        "a subscription to an event that the list does not hold is NOT_AUTHORISED",
      ),
      (
        "listed delivery",
        "an event that publish_events leaves out reaches no subscriber; within a call its publisher reads NOT_AUTHORISED",
      ),
      ("listed record", "the record of a new route and of a renewed one has the lists"),
      (
        "listed renewal",
        "a renewal keeps the lists, also when it takes a listed event away; a call reads them on a new thread without the Runtime Control schema",
      ),
    ]:
      test "[SPEC RUNTIME l.3133-3148] " & what:
        let (_, c) = runOrders(id, {Order.runtime})[0]
        checkpoint c.describe
        check c.passed

    test "[SPEC RUNTIME l.1877, l.3149-3153] [SPEC TRANSPORT l.1315-1319] [DECISIONS G1354] a route between Runtimes that lets a method with a marked payload through is INVALID_PARAMS, and none is made":
      let (_, c) = runOrders("marked remote", {Order.runtime})[0]
      checkpoint c.describe
      check c.passed

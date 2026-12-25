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
  import std/[atomics, os]
  import logos_sdk_common/abi/types
  import logos_sdk_common/testing/standin
  from logos_sdk_common/testing/standin/core import locked, stage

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
          "siren.test_request = {}\nsiren.test_response = {}\n\nsiren.rang_event = {}\n"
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

  var sirenBytes: seq[byte] ## the child's main thread only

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
    ## Every method answers `{}`. The boundary answers `logos.schema`, no module.
    if $methodName == "schema":
      return LogosResult(code: CErrorCode(ord(ecModule)))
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
    discard

  proc raw(bytes: openArray[byte]): ptr UncheckedArray[uint8] =
    cast[ptr UncheckedArray[uint8]](unsafeAddr bytes[0])

  const
    Fine = CErrorCode(ord(ecOk))
    Invalid = CErrorCode(ord(ecInvalidParams))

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
      let rc {.inject.} = addr stage.consumers[0].binding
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
      proc call(name: string): CErrorCode =
        var
          answer: ptr UncheckedArray[uint8]
          len: csize_t
        let r =
          h.vtable.call(h, cstring(name), raw([0xA0'u8]), 1, addr answer, addr len)
        if not answer.isNil:
          h.vtable.releaseResponse(h, answer, len)
        r.code

      need(call(mine) == Fine, mine & ": called")
      need(
        call(other) == CErrorCode(ord(ecMethodNotFound)),
        mine & ": the other contract's method",
      )
      var id: LogosSubscriptionId
      need(
        h.vtable.subscribe(h, cstring(event), onEvent, nil, addr id).code == Fine,
        mine & ": its event",
      )
      need(h.vtable.unsubscribe(h, id).code == Fine, mine & ": unsubscribed")
      need(
        h.vtable.subscribe(h, cstring(otherEvent), onEvent, nil, addr id).code ==
          CErrorCode(ord(ecNotAuthorised)),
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

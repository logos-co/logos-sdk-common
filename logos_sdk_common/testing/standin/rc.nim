## The stand-in's Runtime Control binding (SDK-2a, I181; `stepSDK-2a-plan.md`
## §3 rows 8 and 13, §5) [IMPL]: the binding each consumer's init input
## carries.
##
## - `call` and `prepare_call` serve `establish_route`, `renew_route`,
##   `close_route`, `get_self` and `report_failure`, read and answered through
##   the kit's `kit/rc_types`. A name the Runtime Control contract does not
##   declare is METHOD_NOT_FOUND; one it declares that the stage does not serve
##   is refused as `kitruntime` refuses, so a test never passes on an answer
##   the Runtime would not give. A request that does not decode is
##   INVALID_PARAMS without detail [IMPL]; a response that does not encode is
##   MODULE_ERROR.
## - `establish_route` is read and refused as the Runtime does before it looks
##   for a provider, and with no ready provider of the contract it answers
##   NOT_READY [SPEC RUNTIME l.3063], whatever the cardinality, unless the
##   script sets the number of routes: `rcestablish`, shared with
##   lcn-conform's route-refusing binding (Fable's conform-route-refusal
##   decision, B7 and S1).
## - `materialize_route` checks, in the Runtime's order: the shape and the
##   construction input (INVALID_PARAMS), ownership (NOT_AUTHORISED), a revoked
##   route, readiness, the route's end code, then the roots (VERSION_MISMATCH)
##   (`engine.materialize`).
## - Its subscriptions get the Runtime Control events a test publishes
##   (`publishRc`), and only those: the stage emits none of its own.
## - `release` of the module's own binding is ignored; `connect_remote` is
##   refused.
## - [row 13] Once its stop is committed, a request answers NOT_READY.
## - [ROUTE-LEASE R10] With `Script.routeValidityMs`, `establish_route` and
##   `renew_route` give a route an `expires_at` that far past the stage clock,
##   and a handle keeps the one its route had when it was made. A renewal of
##   a route that has ended is refused: NOT_AUTHORISED once it is revoked, as
##   an expired route is, NOT_READY once closed or failed (RUNTIME l.3094,
##   l.3342-3344; core `engine.renew`).
## - [ROUTE-LEASE R10] With `Script.authorityUntilMs`, no `expires_at` passes
##   the authority's end, so a renewal close to it does not extend, and at it
##   both operations are refused NOT_AUTHORISED.
## - [SPEC RUNTIME l.3074-3082] Request keys: a successful `establish_route`
##   or `renew_route` result is retained for its consumer's `request_key`. The
##   key reused with the same request answers that result again, and makes,
##   renews or revives nothing; with another request it is INVALID_PARAMS.

{.push raises: [], gcsafe.}

import std/strutils
import results
import ../../contracts/rc_types
import ../../iface/surface
from ../kitruntime import runtimeId
import ../[rcestablish, sdk_mirrored_names]
import ./[calls, core, ends, events, route, witness]

const
  Served =
    ["establish_route", "renew_route", "close_route", "get_self", "report_failure"]
  RcNamespace = "logos.runtime_control."

proc declared(name: string): bool =
  for n in MirroredNames:
    if n == name:
      return true

proc isRcMethod(bare: string): bool =
  ## Declared by the mirrored Runtime Control contract.
  bare.len > 0 and declared(RcNamespace & bare & "_request") and
    declared(RcNamespace & bare & "_response")

proc isRcEvent(name: string): bool =
  name.startsWith(RcNamespace) and name.endsWith("_event") and declared(name)

# Records ----------------------------------------------------------------------------------

proc recordOf(r: int): LogosNSRuntimeControlRouteRecord =
  ## Under the lock: [SPEC RUNTIME §9.3] as `routes.record` makes it for a
  ## direct route: no `invocation`; `expires_at` only with the script's
  ## validity (ROUTE-LEASE R10).
  let x = addr stage.routes[r]
  let p = addr stage.providers[x.provider]
  let c = addr stage.consumers[x.consumer]
  LogosNSRuntimeControlRouteRecord(
    route: $x.id,
    consumer: LogosNSRuntimeConsumerReference(
      kind: LogosNSRuntimeConsumerReferenceKind.logos_NS_runtime_Module_instance_address,
      arm_logos_NS_runtime_Module_instance_address: LogosNSRuntimeModuleInstanceAddress(
        runtime_instance_id: runtimeId, module_instance_id: $c.id
      ),
    ),
    target_provider: LogosNSRuntimeModuleProviderAddress(
      provider: $p.id, runtime_instance_id: Opt.some(runtimeId)
    ),
    module: $p.module,
    instance: Opt.some($p.id),
    expected_contract: Opt.some(SchemaCommitment(schema_root: @(p.root))),
    expires_at:
      if x.expiresAt > 0:
        Opt.some(uint64(x.expiresAt))
      else:
        Opt.none(uint64),
    state: LogosNSRuntimeControlRouteState(
      kind:
        case x.kind
        of rkReady: LogosNSRuntimeControlRouteStateKind.Ready
        of rkClosed: LogosNSRuntimeControlRouteStateKind.Closed
        of rkFailed: LogosNSRuntimeControlRouteStateKind.Failed
        of rkRevoked: LogosNSRuntimeControlRouteStateKind.Revoked
    ),
  )

proc routeOf(c: int, id: string): int =
  ## Under the lock: consumer `c`'s route `id`, or -1.
  let n = toName(id)
  for r in 0 ..< stage.nRoutes:
    if stage.routes[r].id == n and stage.routes[r].consumer == c:
      return r
  -1

proc newRoute(c, p: int, kind: RouteKind): int =
  ## Under the lock.
  if stage.nRoutes >= MaxRoutes:
    fault("its route table is full")
  result = stage.nRoutes
  inc stage.nRoutes
  let r = addr stage.routes[result]
  r.used = true
  r.id = toName("route-" & $result)
  r.consumer = c
  r.provider = p
  r.kind = kind

# The methods ------------------------------------------------------------------------------

proc encoded[T](x: T): Result[seq[byte], InvocationFailure] =
  let b = encode(x)
  if b.isErr:
    return err(failure(ecModule, "the response does not match its schema"))
  ok(b.get)

proc badRequest(bare: string): InvocationFailure =
  failure(ecInvalidParams, "the " & bare & " request does not decode")

proc bytesOf(b: Buf): seq[byte] =
  if b.len > 0:
    result = @(toOpenArray(b.p, 0, b.len - 1))

proc replayLocked(
    c: int, bare, key: string, params: openArray[byte]
): Opt[Result[seq[byte], InvocationFailure]] =
  ## Under the lock: [SPEC RUNTIME l.3074-3082] the retained result of a
  ## reused `request_key` with the same request, as it was (no route is made,
  ## renewed or revived); a reused key with another request is an invalid
  ## request. One key space per consumer for both route operations.
  let k = toName(key)
  for i in 0 ..< stage.nKeys:
    let x = addr stage.keys[i]
    if x.consumer != c or x.key != k:
      continue
    if x.meth == toName(bare) and bytesOf(x.request) == @params:
      return Opt.some(Result[seq[byte], InvocationFailure].ok(bytesOf(x.response)))
    return Opt.some(
      Result[seq[byte], InvocationFailure].err(
        failure(ecInvalidParams, "the request key was used with another request")
      )
    )

proc retainLocked(c: int, bare, key: string, params, response: openArray[byte]) =
  ## Under the lock: [SPEC RUNTIME l.3075] a successful result, for its key.
  ## Retained for the stage's life; a failed attempt is not.
  if stage.nKeys >= MaxKeys:
    fault("its request-key table is full")
  stage.keys[stage.nKeys] = KeyRec(
    consumer: c,
    key: toName(key),
    meth: toName(bare),
    request: copyBuf(params),
    response: copyBuf(response),
  )
  inc stage.nKeys

template keyed(
    c: int, bare, key: string, params: seq[byte], body: untyped
): Result[seq[byte], InvocationFailure] =
  ## `body`, a route operation, unless its key replays (`replayLocked`).
  var kept: Opt[Result[seq[byte], InvocationFailure]]
  locked:
    kept = replayLocked(c, bare, key, params)
  if kept.isSome:
    kept.get
  else:
    let fresh = body
    if fresh.isOk:
      locked:
        retainLocked(c, bare, key, params, fresh.get)
    fresh

proc expiryLocked(): Result[int64, InvocationFailure] =
  ## Under the lock: [ROUTE-LEASE R10] the `expires_at` a route gets now (0:
  ## none): the script's validity past the clock, never past the authority's
  ## end (core `engine.setValidity`). At or past that end the decision is not
  ## used (core `engine.evaluated`, CAP-0260), and the operation is refused
  ## NOT_AUTHORISED [IMPL].
  let sc = addr stage.script
  if sc.authorityUntilMs > 0 and stage.clockMs >= sc.authorityUntilMs:
    return err(failure(ecNotAuthorised, "the authority's decision has expired"))
  var at = 0'i64
  if sc.routeValidityMs > 0:
    at = stage.clockMs + sc.routeValidityMs
  if sc.authorityUntilMs > 0 and (at == 0 or at > sc.authorityUntilMs):
    at = sc.authorityUntilMs
  ok(at)

proc establish(
    c: int, req: LogosNSRuntimeControlEstablishRouteRequest
): Result[seq[byte], InvocationFailure] =
  ## [SPEC RUNTIME §9.3] The Runtime's choice, unless the script sets another
  ## (plan §5). `req` passed `establishRequest`.
  let single =
    req.cardinality.kind ==
    LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
  var resp = LogosNSRuntimeControlEstablishRouteResponse()
  locked:
    let sc = addr stage.script
    if sc.establishFail != CErrorCode(0):
      return err(
        failure(ErrorCode(sc.establishFail), "establish_route failed as the test set")
      )
    let expiry = ?expiryLocked()
    var matches: seq[int]
    for p in 0 ..< stage.nProviders:
      let x = addr stage.providers[p]
      if not x.started or x.stopping or x.destroyed:
        continue
      if @(x.root) != req.contract.schema_root:
        continue
      if req.provider.isSome and req.provider.get.provider != $x.id:
        continue
      matches.add(p)
    let n =
      if sc.establishRoutes >= 0:
        sc.establishRoutes
      elif single:
        min(1, matches.len)
      else:
        matches.len
    # [SPEC RUNTIME l.3063; S1] No ready provider is NOT_READY, as core's
    # engine answers when it made no route; only a script's explicit zero
    # routes answers with none.
    if matches.len == 0 and sc.establishRoutes != 0:
      return err(noProviderReady())
    for i in 0 ..< n:
      let r = newRoute(c, matches[i mod matches.len], sc.establishState)
      stage.routes[r].expiresAt = expiry
      var rec = recordOf(r)
      rec.access = req.access
      resp.routes.add(rec)
    resp.partial = sc.establishPartial
    if sc.establishContinuation and matches.len > 0:
      resp.continuations.add(
        LogosNSRuntimeControlRouteContinuation(
          provider: LogosNSRuntimeModuleProviderAddress(
            provider: $stage.providers[matches[0]].id
          ),
          target: LogosNSRuntimeControlRemoteProviderTarget(
            runtime: LogosNSRuntimeControlRuntimeEndpoint(
              address: LogosNSRuntimeControlRuntimeAddress(
                kind:
                  LogosNSRuntimeControlRuntimeAddressKind.logos_NS_runtime_control_Unix_stream_runtime_address,
                arm_logos_NS_runtime_control_Unix_stream_runtime_address:
                  LogosNSRuntimeControlUnixStreamRuntimeAddress(path: "/standin/remote"),
              )
            )
          ),
        )
      )
  encoded(resp)

proc renew(
    c: int, req: LogosNSRuntimeControlRenewRouteRequest
): Result[seq[byte], InvocationFailure] =
  var rec: LogosNSRuntimeControlRouteRecord
  locked:
    let r = routeOf(c, req.route)
    if r < 0:
      return err(failure(ecNotAuthorised, "not authorised"))
    let x = addr stage.routes[r]
    if x.endCode == CErrorCode(ord(ecNotAuthorised)):
      # [ROUTE-LEASE R10; SPEC RUNTIME l.3094, l.3343] An expired or revoked
      # route is not renewed, by its cause (§7.5).
      return err(failure(ecNotAuthorised, "the route is " & $x.kind))
    if x.endCode != CErrorCode(0) or x.kind != rkReady:
      return err(failure(ecNotReady, "the route is " & $x.kind))
    # A new decision: its `valid_until`, which need not be later (R10).
    x.expiresAt = ?expiryLocked()
    rec = recordOf(r)
  encoded(LogosNSRuntimeControlRenewRouteResponse(route: rec))

proc serve(
    c: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] =
  ## [row 8] One Runtime Control method of consumer `c`.
  if bare notin Served:
    if isRcMethod(bare):
      refused("Runtime Control's " & bare)
    return err(InvocationFailure(code: ecMethodNotFound))
  case bare
  of "get_self":
    discard LogosNSRuntimeControlGetSelfRequest.decode(params).valueOr:
      return err(badRequest(bare))
    var id: string
    locked:
      id = $stage.consumers[c].id
    encoded(
      LogosNSRuntimeControlGetSelfResponse(
        consumer: LogosNSRuntimeModuleInstanceAddress(
          module_instance_id: id, runtime_instance_id: runtimeId
        )
      )
    )
  of "report_failure":
    let req = LogosNSRuntimeControlReportFailureRequest.decode(params).valueOr:
      return err(badRequest(bare))
    locked:
      let x = addr stage.consumers[c]
      inc x.reports
      x.lastReportSome = req.reason.isSome
      x.lastReport = toName(req.reason.get(""))
      changed()
    encoded(LogosNSRuntimeControlReportFailureResponse())
  of "establish_route":
    let req = establishRequest(params).valueOr:
      return err(error)
    keyed(c, bare, req.request_key, params):
      establish(c, req)
  of "renew_route":
    let req = LogosNSRuntimeControlRenewRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    keyed(c, bare, req.request_key, params):
      renew(c, req)
  else: # close_route
    let req = LogosNSRuntimeControlCloseRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    var resp: LogosNSRuntimeControlCloseRouteResponse
    locked:
      let r = routeOf(c, req.route)
      if r < 0:
        return err(failure(ecNotAuthorised, "not authorised"))
      endRouteLocked(r, CErrorCode(ord(ecNotReady)))
      resp = LogosNSRuntimeControlCloseRouteResponse(
        route: req.route, state: recordOf(r).state
      )
    encoded(resp)

proc serveHook(
    c: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] {.nimcall, gcsafe, raises: [].} =
  serve(c, bare, params)

rcServe = serveHook

# The vtable -------------------------------------------------------------------------------

proc enterRc(binding: ptr LogosRuntimeControlBinding, release = false): int =
  ## After the op's own `bindingEnter`.
  result = consumerIndex(binding)
  locked:
    checkBinding(result, release)

proc ready(c: int): bool =
  locked:
    result = stage.consumers[c].rcValid

proc rcCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  if outBuf.isNil or outLen.isNil:
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method`.isNil or (params.isNil and paramsLen != 0):
    return status(ecInvalidParams, "null method or request")
  if not ready(c):
    return status(ecNotReady, "the module is stopping")
  let bytes = (if params.isNil: newSeq[byte]() else: view(params, paramsLen))
  let r = serve(c, $`method`, bytes)
  if r.isErr:
    return status(r.error)
  give(c, -1, r.get, outBuf, outLen)

proc rcReleaseResponseOp(
    binding: ptr LogosRuntimeControlBinding,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
) {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  locked:
    takeBuffer(c, -1, response)
  releaseGiven(response)

proc rcSubscribeOp(
    binding: ptr LogosRuntimeControlBinding,
    eventName: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  if outId.isNil or eventName.isNil or handler.isNil:
    return status(ecInvalidParams, "a null event, handler or subscription output")
  if not ready(c):
    return status(ecNotReady, "the module is stopping")
  if not isRcEvent($eventName):
    return status(ecInvalidParams, "unknown event " & $eventName)
  locked:
    let s = newSub(c, -1, eventName, handler, userData)
    outId[] = stage.subs[s].id
  LogosResult()

proc rcUnsubscribeOp(
    binding: ptr LogosRuntimeControlBinding, id: LogosSubscriptionId
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  var s: int
  locked:
    s = subOf(c, -1, id)
  if s < 0:
    return status(ecInvalidParams, "unknown subscription")
  unsubscribe(s)

proc rcMaterializeOp(
    binding: ptr LogosRuntimeControlBinding,
    routeId: cstring,
    expectedRoot: ptr ContractRoot,
    schema: ptr UncheckedArray[uint8],
    schemaLen: csize_t,
    outRoute: ptr LogosRouteHandle,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §5.2 l.3880-3911] As `bindings.rcMaterializeOp` and
  ## `engine.materialize`.
  bindingEnter()
  let c = enterRc(binding)
  if outRoute.isNil:
    return status(ecInvalidParams, "null route output")
  outRoute.vtable = nil
  outRoute.state = nil
  checkMaterializeInput(routeId, expectedRoot, schema, schemaLen).isOkOr:
    return status(error)
  let id = $routeId
  if id.len == 0 or id.len > 128:
    return status(ecInvalidParams, "a route id has 1 to 128 UTF-8 bytes")
  let root = expectedRoot[]
  let bytes = view(schema, schemaLen)
  var rebuilt: ContractRoot
  block:
    var set: Result[ContractSet, string]
    {.cast(gcsafe).}:
      set = acceptSchemaResponse(bytes, AcceptOptions(system: true))
    if set.isErr:
      return status(ecInvalidParams, "invalid construction input: " & set.error)
    rebuilt = set.get.primary.root
  var h = -1
  locked:
    let r = routeOf(c, id)
    if r < 0:
      return status(ecNotAuthorised, "not authorised")
    let x = addr stage.routes[r]
    let sc = addr stage.script
    if sc.materializeFail != CErrorCode(0) and
        (sc.materializeRoute.len == 0 or sc.materializeRoute == x.id):
      return status(
        ErrorCode(sc.materializeFail), "materialize_route failed as the test set"
      )
    if x.endCode == CErrorCode(ord(ecNotAuthorised)):
      return status(ecNotAuthorised, "the route is " & $x.kind)
    if not stage.consumers[c].rcValid:
      return status(ecNotReady, "the module is stopping")
    if x.endCode != CErrorCode(0):
      return status(ErrorCode(x.endCode), "the route is " & $x.kind)
    if x.kind != rkReady:
      return status(ecNotReady, "the route is " & $x.kind)
    if stage.providers[x.provider].root != root or rebuilt != root:
      return status(
        ecVersionMismatch, "the expected contract root is not the route's contract"
      )
    if stage.nHandles >= MaxHandles:
      fault("its handle table is full")
    h = stage.nHandles
    inc stage.nHandles
    let hr = addr stage.handles[h]
    hr.used = true
    hr.route = r
    hr.consumer = c
    hr.provider = x.provider
    hr.schema = copyBuf(bytes)
    hr.root = root
    hr.endsAt = x.expiresAt
  outRoute.vtable = addr routeVtable
  outRoute.state = addr stage.handles[h]
  LogosResult()

proc rcConnectRemoteOp(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    expectedRoot: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
    outAdmissionValidUntil: ptr uint64,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  refused("connect_remote")

proc rcReleaseOp(
    binding: ptr LogosRuntimeControlBinding
) {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §5.2 l.3864] The init input's binding is borrowed; its
  ## release is ignored, after the witness's W2.
  bindingEnter()
  discard enterRc(binding, release = true)

proc rcPrepareCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    options: ptr LogosAsyncOptions,
    callbacks: ptr LogosAsyncCallbacks,
    outCall: ptr LogosAsyncCall,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let c = enterRc(binding)
  prepare(c, -1, `method`, params, paramsLen, options, callbacks, outCall)

proc rcObserveSubscriptionEndOp(
    binding: ptr LogosRuntimeControlBinding,
    handler: LogosSubscriptionEndHandler,
    userData: pointer,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The binding's one registration.
  bindingEnter()
  let c = enterRc(binding)
  if handler.isNil:
    return status(ecInvalidParams, "a null subscription-end handler")
  locked:
    let x = addr stage.consumers[c]
    if not x.subEnd.isNil:
      return status(ecInvalidParams, "a second subscription-end registration")
    x.subEnd = handler
    x.subEndUser = userData
  LogosResult()

var stageRcVtable* = LogosRuntimeControlVtable(
  abiVersion: RuntimeControlVtableAbiVersion,
  structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
  schemaRoot: rcSchema().root,
  call: rcCallOp,
  releaseResponse: rcReleaseResponseOp,
  subscribe: rcSubscribeOp,
  unsubscribe: rcUnsubscribeOp,
  materializeRoute: rcMaterializeOp,
  connectRemote: rcConnectRemoteOp,
  release: rcReleaseOp,
  prepareCall: rcPrepareCallOp,
  observeSubscriptionEnd: rcObserveSubscriptionEndOp,
)

proc publishRcLocked*(event: string, payload: openArray[byte]) =
  ## Under the lock: [row 8] a Runtime Control event to every active
  ## subscription to it.
  let n = toName(event)
  for s in 0 ..< stage.nSubs:
    let x = addr stage.subs[s]
    if x.handle < 0 and x.active and x.event == n:
      postRcEvent(s, event, payload)

{.pop.}

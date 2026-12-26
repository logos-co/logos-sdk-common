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
##   decision, B7 and S1). An access list that names what the provider's
##   contract does not declare, a method of one of its interfaces too, is
##   INVALID_PARAMS (`contracts.routeLists`; RUNTIME l.3139-3141). The route
##   keeps the lists: a call, a subscription and a delivery outside them are
##   refused as the Runtime refuses them (`calls`, `route`, `events`). A provider
##   is found by its own contract and by each interface it implements, and the
##   route is for the one that was asked for (DECISIONS G1425). An earlier
##   contract that the module's surface keeps (`extends`) is not offered: a request
##   for one is NOT_READY here, while the Runtime makes the route. A remote route
##   that lets a method with a marked payload through is INVALID_PARAMS
##   (`contracts.markedRefusal`; RUNTIME l.3149-3153).
## - `materialize_route` checks, in the Runtime's order: the shape and the
##   construction input (INVALID_PARAMS), ownership (NOT_AUTHORISED), a revoked
##   route, readiness, the route's end code, then the roots (VERSION_MISMATCH)
##   (`engine.materialize`).
## - Its subscriptions get the Runtime Control events a test publishes
##   (`publishRc`), and only those: the stage emits none of its own.
## - `release` of the module's own binding is ignored; `connect_remote` is
##   refused unless `Script.admissionValidityMs` is set.
## - [row 13] Once its stop is committed, a request answers NOT_READY.
## - [ROUTE-LEASE R10] With `Script.routeValidityMs`, `establish_route` and
##   `renew_route` give a route an `expires_at` that far past the stage clock.
##   A renewal of a route of the same Runtime is applied in place: its live
##   handles go on to the new end [SPEC RUNTIME l.3588]. A renewal of a route
##   that has ended is refused: NOT_AUTHORISED once it is revoked, as an
##   expired route is, NOT_READY once closed or failed (RUNTIME l.3094,
##   l.3342-3344; core `engine.renew`).
## - [ROUTE-LEASE R10] A remote route (`Script.remoteRoutes`, and every route
##   made through a `connect_remote` binding) has at most one live session, on
##   which each `materialize_route` gives a handle, and which one of them opens
##   with the descriptor of the last answer [SPEC RUNTIME l.742-743]. Without
##   either it is NOT_READY. A renewal answers `session` as
##   `Script.renewSession` says; only `continued` moves the session's end.
## - [ROUTE-LEASE R10] With `Script.admissionValidityMs`, `connect_remote`
##   gives a binding under an Open Admission with a deadline
##   [SPEC RUNTIME §9.3.9.2]. It serves `establish_route`, `renew_route`,
##   `close_route`, `materialize_route` and its release, and nothing else. The
##   admission caps each `expires_at` under it, a live one is shared (l.2985),
##   and once it ended every request under it is NOT_AUTHORISED.
## - [ROUTE-LEASE R10] With `Script.authorityUntilMs`, no `expires_at` passes
##   the authority's end, so a renewal close to it does not extend, and at it
##   both operations are refused NOT_AUTHORISED.
## - [SPEC RUNTIME l.3074-3082] Request keys: a successful `establish_route`
##   or `renew_route` result is retained for its consumer's `request_key`. The
##   key reused with the same request answers that result again, and makes,
##   renews or revives nothing; with another request it is INVALID_PARAMS. A
##   replayed record leaves `invocation` out, and a remote renewal's replayed
##   session is `unconfirmed` (l.3317, l.3632 at `513c8faa`). [IMPL] A retained
##   result is found by consumer and key alone. A Runtime scopes a key by its
##   own instance and by the admission too (l.3308-3309 at `513c8faa`), so a key
##   used on the module's own binding and again on an acquired one is a reuse
##   here only.
##
## Line numbers in the ROUTE-LEASE R10 notes here and in the other parts of the
## stand-in are those of `513c8faa`.

{.push raises: [], gcsafe.}

import std/strutils
import results
import ../../cbor
import ../../contracts/rc_types
import ../../iface/surface
from ../kitruntime import runtimeId
import ../[rcestablish, sdk_mirrored_names]
import ./[calls, contracts, core, ends, events, route, witness]

const
  Served =
    ["establish_route", "renew_route", "close_route", "get_self", "report_failure"]
  ServedRemotely = ["establish_route", "renew_route", "close_route"]
    ## on an acquired binding (ROUTE-LEASE R10)
  RemoteRuntimeId = "runtime-b" ## the target of every admission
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

proc listenerAddress(): LogosNSRuntimeRemoteListenerAddress =
  LogosNSRuntimeRemoteListenerAddress(
    kind:
      LogosNSRuntimeRemoteListenerAddressKind.logos_NS_runtime_Tls_tcp_runtime_address,
    arm_logos_NS_runtime_Tls_tcp_runtime_address: LogosNSRuntimeTlsTcpRuntimeAddress(
      host: "standin.invalid", port: 7000, profile: "logos.remote.tls-tcp"
    ),
  )

proc remoteEndpoint*(): seq[byte] =
  ## [ROUTE-LEASE R10] The one `endpoint_cbor` this stand-in's `connect_remote`
  ## takes: a `logos.capability_authority.remote_binding_input` with an
  ## `admission`, so an Open Admission.
  let address = listenerAddress().toCbor()
  encodeCbor(
    cborMap(
      (cbor("runtime_instance_id"), cbor(RemoteRuntimeId)),
      (cbor("address"), address),
      (
        cbor("admission"),
        cborMap((cbor("listener"), address), (cbor("provider"), cbor("standin"))),
      ),
    )
  )

proc descriptorOf(r: int): LogosNSRuntimeControlInvocationDescriptor =
  ## Under the lock: remote route `r`'s fresh descriptor. Its ticket is the
  ## stage's own mark (`RouteRec.ticket`); these bytes only fill its place.
  var ticket = newSeq[byte](32)
  ticket[0] = byte(r and 0xff)
  ticket[1] = byte(stage.routes[r].renewals and 0xff)
  LogosNSRuntimeControlInvocationDescriptor(
    kind: LogosNSRuntimeControlInvocationDescriptorKind.Case1,
    arm_1: LogosNSRuntimeControlInvocationDescriptorAR1Map(
      endpoint: listenerAddress(),
      provider: $stage.providers[stage.routes[r].provider].id,
      runtime: RemoteRuntimeId,
      ticket: ticket,
    ),
  )

proc recordOf(r: int): LogosNSRuntimeControlRouteRecord =
  ## Under the lock: [SPEC RUNTIME §9.3] as `routes.record` makes it for a
  ## direct route: no `invocation`; `expires_at` only with the script's
  ## validity (ROUTE-LEASE R10); `access` as it was asked for. A remote route's
  ## answer adds its descriptor (`descriptorOf`).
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
    expected_contract: Opt.some(SchemaCommitment(schema_root: @(x.root))),
    access: LogosNSRuntimeControlRouteAccess.decode(x.access.bytes).valueOr(
        fault($x.id & "'s access lists do not decode: " & error)
      ),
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

proc admissionOf(via: int): int =
  ## Under the lock: the admission of acquired binding `via`; -1 for the
  ## module's own binding.
  if via < 0:
    -1
  else:
    stage.remotes[via].admission

proc newRoute(c, p: int, kind: RouteKind, admission: int): int =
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
  r.admission = admission
  r.remote = admission >= 0 or stage.script.remoteRoutes

# The methods ------------------------------------------------------------------------------

type Answer = object ## a route operation's result, and as a replay answers it
  fresh, replay: seq[byte]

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
      return Opt.some(Result[seq[byte], InvocationFailure].ok(bytesOf(x.replay)))
    return Opt.some(
      Result[seq[byte], InvocationFailure].err(
        failure(ecInvalidParams, "the request key was used with another request")
      )
    )

proc retainLocked(c: int, bare, key: string, params, replay: openArray[byte]) =
  ## Under the lock: [SPEC RUNTIME l.3075] a successful result, for its key.
  ## Retained for the stage's life; a failed attempt is not.
  if stage.nKeys >= MaxKeys:
    fault("its request-key table is full")
  stage.keys[stage.nKeys] = KeyRec(
    consumer: c,
    key: toName(key),
    meth: toName(bare),
    request: copyBuf(params),
    replay: copyBuf(replay),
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
    let answer: Result[Answer, InvocationFailure] = body
    if answer.isOk:
      locked:
        retainLocked(c, bare, key, params, answer.get.replay)
      Result[seq[byte], InvocationFailure].ok(answer.get.fresh)
    else:
      Result[seq[byte], InvocationFailure].err(answer.error)

proc expiryLocked(admission: int): Result[int64, InvocationFailure] =
  ## Under the lock: [ROUTE-LEASE R10] the `expires_at` a route gets now (0:
  ## none): the script's validity past the clock, never past the authority's
  ## end (core `engine.setValidity`), nor past the deadline of the admission
  ## it is under. At or past the authority's end the decision is not used (core
  ## `engine.evaluated`, CAP-0260), and the operation is refused
  ## NOT_AUTHORISED [IMPL].
  let sc = addr stage.script
  if sc.authorityUntilMs > 0 and stage.clockMs >= sc.authorityUntilMs:
    return err(failure(ecNotAuthorised, "the authority's decision has expired"))
  var at = 0'i64
  if sc.routeValidityMs > 0:
    at = stage.clockMs + sc.routeValidityMs
  if sc.authorityUntilMs > 0 and (at == 0 or at > sc.authorityUntilMs):
    at = sc.authorityUntilMs
  if admission >= 0:
    let until = stage.admissions[admission].endsAt
    if at == 0 or at > until:
      at = until
  ok(at)

proc sessionEndLocked(r: int): int64 =
  ## Under the lock: [ROUTE-LEASE R10] the end of an authorization a session of
  ## remote route `r` gets now: the script's, or the route's if that is earlier.
  let at = stage.routes[r].expiresAt
  if at <= 0:
    fault("a remote route needs a validity (Script.routeValidityMs)")
  let v = stage.script.sessionValidityMs
  if v > 0:
    min(at, stage.clockMs + v)
  else:
    at

proc replayOf(rec: LogosNSRuntimeControlRouteRecord): LogosNSRuntimeControlRouteRecord =
  ## [SPEC RUNTIME l.3317] "a replayed route record omits `invocation`".
  result = rec
  result.invocation = Opt.none(LogosNSRuntimeControlInvocationDescriptor)

proc establish(
    c, admission: int, req: LogosNSRuntimeControlEstablishRouteRequest
): Result[Answer, InvocationFailure] =
  ## [SPEC RUNTIME §9.3] The Runtime's choice, unless the script sets another
  ## (plan §5). `req` passed `establishRequest`.
  let access = encode(req.access).valueOr:
    return err(badRequest("establish_route"))
  let single =
    req.cardinality.kind ==
    LogosNSRuntimeControlProviderRequirementCardinalityKind.Single
  # [SPEC RUNTIME l.411-420; DECISIONS G1425] The provider's own contract or an
  # interface it implements: the route is for that one.
  var root: ContractRoot
  for i in 0 ..< root.len:
    root[i] = req.contract.schema_root[i]
  var resp = LogosNSRuntimeControlEstablishRouteResponse()
  var replayed: LogosNSRuntimeControlEstablishRouteResponse
  locked:
    let sc = addr stage.script
    if sc.establishFail != CErrorCode(0):
      return err(
        failure(ErrorCode(sc.establishFail), "establish_route failed as the test set")
      )
    let expiry = ?expiryLocked(admission)
    var matches: seq[int]
    for p in 0 ..< stage.nProviders:
      let x = addr stage.providers[p]
      if not x.started or x.stopping or x.destroyed:
        continue
      if not x[].exposes(root):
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
    if admission >= 0 or sc.remoteRoutes:
      # In the Runtime's order: before the names of the lists.
      for p in matches:
        let refusal = markedRefusal(p, root, req.access)
        if refusal.isSome:
          return err(refusal.get)
    let lists =
      if matches.len > 0:
        ?routeLists(matches[0], root, req.access)
      else:
        RouteLists()
    for i in 0 ..< n:
      let r = newRoute(c, matches[i mod matches.len], sc.establishState, admission)
      stage.routes[r].root = root
      stage.routes[r].access = copyBuf(access)
      stage.routes[r].lists = lists # they stay with the stage, so routes may share them
      stage.routes[r].expiresAt = expiry
      var rec = recordOf(r)
      if stage.routes[r].remote:
        stage.routes[r].ticket = true
        rec.invocation = Opt.some(descriptorOf(r))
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
    replayed = resp
    for i in 0 ..< resp.routes.len:
      replayed.routes[i] = replayOf(resp.routes[i])
  let fresh = ?encoded(resp)
  let replay = ?encoded(replayed)
  ok(Answer(fresh: fresh, replay: replay))

proc continuedOutcome(
    session: ptr SessionRec
): LogosNSRuntimeControlRenewalSessionOutcome =
  ## Under the lock: `session`'s authorization, as installed now.
  LogosNSRuntimeControlRenewalSessionOutcome(
    kind:
      LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_continued,
    arm_logos_NS_runtime_control_Renewal_session_continued: LogosNSRuntimeControlRenewalSessionContinued(
      outcome: "continued",
      revision: session.revision,
      expires_at: uint64(session.endsAt),
      valid_for_ms: uint64(session.endsAt - stage.clockMs),
    ),
  )

proc notContinuedOutcome(): LogosNSRuntimeControlRenewalSessionOutcome =
  LogosNSRuntimeControlRenewalSessionOutcome(
    kind:
      LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_not_continued,
    arm_logos_NS_runtime_control_Renewal_session_not_continued:
      LogosNSRuntimeControlRenewalSessionNotContinued(outcome: "not-continued"),
  )

proc unconfirmedOutcome(): LogosNSRuntimeControlRenewalSessionOutcome =
  LogosNSRuntimeControlRenewalSessionOutcome(
    kind:
      LogosNSRuntimeControlRenewalSessionOutcomeKind.logos_NS_runtime_control_Renewal_session_unconfirmed,
    arm_logos_NS_runtime_control_Renewal_session_unconfirmed:
      LogosNSRuntimeControlRenewalSessionUnconfirmed(outcome: "unconfirmed"),
  )

proc applyEventsLocked(r: int) =
  ## Under the lock: [ROUTE-LEASE R10; SPEC RUNTIME l.961] the events the
  ## authorization just applied to route `r` allows: an active subscription to
  ## the one it lost ends, and its handle goes on.
  let lost = stage.script.renewLosesEvent
  stage.routes[r].denied = lost
  if lost.len == 0:
    return
  for s in 0 ..< stage.nSubs:
    let x = addr stage.subs[s]
    if x.handle >= 0 and x.active and x.event == lost and
        stage.handles[x.handle].route == r:
      scheduleSubEnd(s, CErrorCode(ord(ecNotAuthorised)))

proc renewSessionLocked(
    r: int, rec: var LogosNSRuntimeControlRouteRecord
): LogosNSRuntimeControlRenewalSessionOutcome =
  ## Under the lock: [ROUTE-LEASE R10; SPEC RUNTIME l.3601-3632] what renewed
  ## remote route `r`'s answer says of its session, and `rec`'s descriptor.
  let x = addr stage.routes[r]
  let s = liveSession(r)
  # An earlier answer's ticket is not used after a renewal.
  x.ticket = false
  let does = stage.script.renewSession
  if does == rsPending or (does == rsContinued and s < 0):
    x.ticket = true
    rec.invocation = Opt.some(descriptorOf(r))
    return notContinuedOutcome()
  case does
  of rsRefused:
    notContinuedOutcome()
  of rsUnconfirmed:
    unconfirmedOutcome()
  else:
    let live = addr stage.sessions[s]
    live.endsAt = sessionEndLocked(r)
    inc live.revision
    applyEventsLocked(r)
    continuedOutcome(live)

proc renew(
    c, via: int, req: LogosNSRuntimeControlRenewRouteRequest
): Result[Answer, InvocationFailure] =
  var resp, replayed: LogosNSRuntimeControlRenewRouteResponse
  locked:
    let r = routeOf(c, req.route)
    if r < 0 or (via >= 0 and stage.routes[r].admission != admissionOf(via)):
      return err(failure(ecNotAuthorised, "not authorised"))
    let x = addr stage.routes[r]
    inc x.renewals
    if x.endCode == CErrorCode(ord(ecNotAuthorised)):
      # [ROUTE-LEASE R10; SPEC RUNTIME l.3094, l.3343] An expired or revoked
      # route is not renewed, by its cause (§7.5).
      return err(failure(ecNotAuthorised, "the route is " & $x.kind))
    if x.endCode != CErrorCode(0) or x.kind != rkReady:
      return err(failure(ecNotReady, "the route is " & $x.kind))
    if stage.script.renewFail != CErrorCode(0):
      return err(
        failure(ErrorCode(stage.script.renewFail), "renew_route failed as the test set")
      )
    # A new decision: its `valid_until`, which need not be later (R10). A route
    # of the same Runtime takes its live handles along (`HandleRec.session`).
    x.expiresAt = ?expiryLocked(x.admission)
    resp.route = recordOf(r)
    replayed.route = resp.route
    if x.remote:
      resp.session = Opt.some(renewSessionLocked(r, resp.route))
      replayed.session = Opt.some(unconfirmedOutcome())
    else:
      applyEventsLocked(r)
    changed()
  let fresh = ?encoded(resp)
  let replay = ?encoded(replayed)
  ok(Answer(fresh: fresh, replay: replay))

proc serve(
    c, via: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] =
  ## [row 8] One Runtime Control method of consumer `c`, through its own
  ## binding (`via` -1) or an acquired one (ROUTE-LEASE R10).
  if bare notin Served or (via >= 0 and bare notin ServedRemotely):
    if isRcMethod(bare):
      refused(
        (if via >= 0: "an acquired Runtime Control's " else: "Runtime Control's ") & bare
      )
    return err(InvocationFailure(code: ecMethodNotFound))
  var admission = -1
  locked:
    inc stage.consumers[c].rcCalls
    admission = admissionOf(via)
    if admission >= 0 and stage.admissions[admission].ended:
      # [SPEC RUNTIME l.2997] Nothing is admitted under it any more.
      return err(failure(ecNotAuthorised, "the admission has ended"))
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
      establish(c, admission, req)
  of "renew_route":
    let req = LogosNSRuntimeControlRenewRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    keyed(c, bare, req.request_key, params):
      renew(c, via, req)
  else: # close_route
    let req = LogosNSRuntimeControlCloseRouteRequest.decode(params).valueOr:
      return err(badRequest(bare))
    var resp: LogosNSRuntimeControlCloseRouteResponse
    locked:
      let r = routeOf(c, req.route)
      if r < 0 or (via >= 0 and stage.routes[r].admission != admission):
        return err(failure(ecNotAuthorised, "not authorised"))
      inc stage.routes[r].closes
      endRouteLocked(r, CErrorCode(ord(ecNotReady)))
      resp = LogosNSRuntimeControlCloseRouteResponse(
        route: req.route, state: recordOf(r).state
      )
    encoded(resp)

proc serveHook(
    c, via: int, bare: string, params: seq[byte]
): Result[seq[byte], InvocationFailure] {.nimcall, gcsafe, raises: [].} =
  serve(c, via, bare, params)

rcServe = serveHook

# The vtable -------------------------------------------------------------------------------

type Entered = tuple[consumer, remote: int]

proc enterRc(binding: ptr LogosRuntimeControlBinding, release = false): Entered =
  ## After the op's own `bindingEnter`. An operation on an acquired binding is
  ## counted on it until `leaveRc`.
  result = bindingOwner(binding)
  locked:
    if result.remote >= 0:
      checkRemote(result.remote, release)
      if not release:
        inc stage.remotes[result.remote].ops
    else:
      checkBinding(result.consumer, release)

proc leaveRc(e: Entered) =
  if e.remote >= 0:
    locked:
      dec stage.remotes[e.remote].ops
      changed()

proc bufferOwner(e: Entered): int =
  ## `BufRec.handle` for a response buffer of this binding.
  if e.remote >= 0:
    -2 - e.remote
  else:
    -1

proc ownOnly(e: Entered, what: string) =
  ## [ROUTE-LEASE R10] An acquired binding here has no events.
  if e.remote >= 0:
    refused("an acquired Runtime Control binding's " & what)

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
  let e = enterRc(binding)
  defer:
    leaveRc(e)
  let c = e.consumer
  if outBuf.isNil or outLen.isNil:
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method`.isNil or (params.isNil and paramsLen != 0):
    return status(ecInvalidParams, "null method or request")
  if not ready(c):
    return status(ecNotReady, "the module is stopping")
  let bytes = (if params.isNil: newSeq[byte]() else: view(params, paramsLen))
  let r = serve(c, e.remote, $`method`, bytes)
  if r.isErr:
    return status(r.error)
  give(c, bufferOwner(e), r.get, outBuf, outLen)

proc rcReleaseResponseOp(
    binding: ptr LogosRuntimeControlBinding,
    response: ptr UncheckedArray[uint8],
    len: csize_t,
) {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let e = enterRc(binding)
  locked:
    takeBuffer(e.consumer, bufferOwner(e), response)
  releaseGiven(response)
  leaveRc(e)

proc rcSubscribeOp(
    binding: ptr LogosRuntimeControlBinding,
    eventName: cstring,
    handler: LogosEventHandler,
    userData: pointer,
    outId: ptr LogosSubscriptionId,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  let e = enterRc(binding)
  ownOnly(e, "subscribe")
  let c = e.consumer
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
  let e = enterRc(binding)
  ownOnly(e, "unsubscribe")
  var s: int
  locked:
    s = subOf(e.consumer, -1, id)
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
  ## `engine.materialize`. With `Script.materializeHold` it waits once it is
  ## allowed, as a dial does, and then looks again (ROUTE-LEASE R10).
  bindingEnter()
  let e = enterRc(binding)
  defer:
    leaveRc(e)
  let c = e.consumer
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
    inc stage.consumers[c].rcCalls
    let r = routeOf(c, id)
    # [SPEC INTERFACE §5.2] "returned through the same Runtime Control binding".
    if r < 0 or stage.routes[r].admission != admissionOf(e.remote):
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
    if x.root != root or rebuilt != root:
      return status(
        ecVersionMismatch, "the expected contract root is not the route's contract"
      )
    if sc.materializeHold:
      # A remote dial is not cut short by its route's end, as core's is not; a
      # local one is, and the consumer's stop ends both.
      inc stage.materializing
      changed()
      while sc.materializeHold and stage.consumers[c].rcValid and
          (x.remote or x.endCode == CErrorCode(0)):
        waitStage()
      dec stage.materializing
      changed()
      if not stage.consumers[c].rcValid:
        return status(ecNotReady, "the module is stopping")
      if x.endCode != CErrorCode(0):
        return status(ErrorCode(x.endCode), "the route is " & $x.kind)
    var session = -1
    if x.remote:
      session = liveSession(r)
      if session < 0:
        if not x.ticket:
          return status(
            ecNotReady, "the remote route has no live session and no unused ticket"
          )
        if stage.nSessions >= MaxSessions:
          fault("its session table is full")
        x.ticket = false
        session = stage.nSessions
        inc stage.nSessions
        stage.sessions[session] = SessionRec(
          used: true, live: true, route: r, endsAt: sessionEndLocked(r), revision: 1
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
    hr.session = session
  outRoute.vtable = addr routeVtable
  outRoute.state = addr stage.handles[h]
  LogosResult()

proc admissionNeeded(a: int): bool =
  ## Under the lock: [SPEC RUNTIME l.2988] a binding or a live route holds
  ## admission `a`.
  for i in 0 ..< stage.nRemotes:
    if stage.remotes[i].admission == a and not stage.remotes[i].released:
      return true
  for r in 0 ..< stage.nRoutes:
    if stage.routes[r].admission == a and stage.routes[r].endCode == CErrorCode(0):
      return true

var stageRcVtable*: LogosRuntimeControlVtable

proc rcConnectRemoteOp(
    binding: ptr LogosRuntimeControlBinding,
    endpoint: ptr UncheckedArray[uint8],
    endpointLen: csize_t,
    expectedRoot: ptr ContractRoot,
    outBinding: ptr LogosRuntimeControlBinding,
    outAdmissionValidUntil: ptr uint64,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [ROUTE-LEASE R10; SPEC INTERFACE l.3914-3950] A binding under an Open
  ## Admission, when the script gives one a validity: the live admission this
  ## consumer already has, with its first deadline, else a new one.
  bindingEnter()
  let e = enterRc(binding)
  defer:
    leaveRc(e)
  if e.remote >= 0:
    # [SPEC INTERFACE l.3918]
    return status(ecInvalidParams, "connect_remote through an acquired binding")
  var served: bool
  locked:
    served = stage.script.admissionValidityMs > 0
  if not served:
    refused("connect_remote")
  if outBinding.isNil or outAdmissionValidUntil.isNil or endpoint.isNil or
      expectedRoot.isNil:
    return status(ecInvalidParams, "a null endpoint, root or output")
  if not outBinding.vtable.isNil or not outBinding.state.isNil or
      outAdmissionValidUntil[] != 0:
    finding("connect_remote's outputs are not cleared by the caller", "l.3942, l.3947")
  if not ready(e.consumer):
    return status(ecNotReady, "the module is stopping")
  if view(endpoint, endpointLen) != remoteEndpoint():
    return status(ecInvalidParams, "not this stand-in's endpoint (remoteEndpoint)")
  if expectedRoot[] != stageRcVtable.schemaRoot:
    return status(ecVersionMismatch, "not this Runtime Control contract")
  locked:
    let c = e.consumer
    inc stage.consumers[c].rcCalls
    var a = -1
    for i in 0 ..< stage.nAdmissions:
      if stage.admissions[i].consumer == c and not stage.admissions[i].ended:
        if admissionNeeded(i):
          a = i
        else:
          # [SPEC RUNTIME l.2989] Its last binding and route went.
          stage.admissions[i].ended = true
    if a < 0:
      if stage.nAdmissions >= MaxAdmissions:
        fault("its admission table is full")
      a = stage.nAdmissions
      inc stage.nAdmissions
      stage.admissions[a] = AdmissionRec(
        used: true,
        consumer: c,
        endsAt: stage.clockMs + stage.script.admissionValidityMs,
      )
    if stage.nRemotes >= MaxRemotes:
      fault("its acquired-binding table is full")
    let i = stage.nRemotes
    inc stage.nRemotes
    stage.remotes[i] = RemoteRec(used: true, consumer: c, admission: a)
    outBinding.vtable = addr stageRcVtable
    outBinding.state = addr stage.remotes[i]
    outAdmissionValidUntil[] = uint64(stage.admissions[a].endsAt)
  LogosResult()

proc rcReleaseOp(
    binding: ptr LogosRuntimeControlBinding
) {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §5.2 l.3864] The init input's binding is borrowed; its
  ## release is ignored, after the witness's W2. An acquired binding's release
  ## closes no route (ROUTE-LEASE R10; SPEC INTERFACE l.3961).
  bindingEnter()
  let e = enterRc(binding, release = true)
  if e.remote >= 0:
    locked:
      stage.remotes[e.remote].released = true
      changed()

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
  let e = enterRc(binding)
  defer:
    leaveRc(e)
  prepare(
    e.consumer, -1, `method`, params, paramsLen, options, callbacks, outCall, e.remote
  )

proc rcObserveSubscriptionEndOp(
    binding: ptr LogosRuntimeControlBinding,
    handler: LogosSubscriptionEndHandler,
    userData: pointer,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  ## [SPEC INTERFACE §2.5 l.1476-1484] The binding's one registration.
  bindingEnter()
  let e = enterRc(binding)
  ownOnly(e, "observe_subscription_end")
  let c = e.consumer
  if handler.isNil:
    return status(ecInvalidParams, "a null subscription-end handler")
  locked:
    let x = addr stage.consumers[c]
    if not x.subEnd.isNil:
      return status(ecInvalidParams, "a second subscription-end registration")
    x.subEnd = handler
    x.subEndUser = userData
  LogosResult()

stageRcVtable = LogosRuntimeControlVtable(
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

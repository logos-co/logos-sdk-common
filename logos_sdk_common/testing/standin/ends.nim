## The stand-in's route ends (SDK-2a, I181; `stepSDK-2a-plan.md` §3 row 7, §5,
## §6) [IMPL].
##
## - Every end, a closure included, deactivates the route's subscriptions with
##   no subscription-end report (l.1474), marks the admitted invocations
##   cancelled and asks a deferred provider to cancel. A revoked or expired
##   route (NOT_AUTHORISED) ends admitted calls TRANSPORT_ERROR and drops their
##   results; a closed or failed one lets them complete, except that the
##   CANCELLED its own cancellation caused becomes TRANSPORT_ERROR (RUNTIME
##   l.1271, `invoke.endedByRoute`).
## - [ROUTE-LEASE R10] The stage clock ends a route at its `expires_at`, a
##   remote route's session at its own end, and an admission whose decision no
##   refresh replaced (`expireDueLocked`). A handle ends with its route, or with its session: it
##   has no end of its own, so a renewal applied to it moves its end
##   [SPEC RUNTIME l.3598].
## - The `observe_end` report goes to the registration installed when the end
##   happens, scheduled by the stage's `Order`:
##   - `runtime` and `inline`: a lifecycle worker, in decision order;
##   - `endFirst`: before what was admitted, which waits until it returned;
##   - `endLast`: once what was admitted has returned, and at a consumer's
##     stop never: destroy runs first and its release suppresses the report
##     (INTERFACE l.1461; the outcome the Runtime's race sometimes gives);
##   - `endWithin`: on the thread of the next operation on the handle, or on a
##     worker past `WithinFallbackMs`.

{.push raises: [], gcsafe.}

import ./[core, decide, events, witness]

func routeEnded*(): InvocationFailure =
  ## [SPEC RUNTIME l.1271-1272] As `invoke.routeEndedResult`.
  failure(ecTransport, "the route ended before the call's result was accepted")

func revoked*(): InvocationFailure =
  ## [SPEC RUNTIME l.1261] As `invoke.revokedResult`.
  failure(ecNotAuthorised, "the route was revoked")

proc kindOf*(code: CErrorCode): RouteKind =
  if code == CErrorCode(ord(ecNotAuthorised)):
    rkRevoked
  elif code == CErrorCode(ord(ecTransport)):
    rkFailed
  else:
    rkClosed

proc scheduleEnd(h: int) =
  ## Under the lock: handle `h`'s end report, by the order.
  let r = addr stage.handles[h]
  if r.endHandler.isNil or r.released:
    return
  r.endState = esScheduled
  case stage.order
  of endFirst:
    postLife(Job(kind: jkRouteEnd, a: h), front = true)
  of endWithin:
    r.within = true
    r.withinSince = getMonoTime()
  else:
    postLife(Job(kind: jkRouteEnd, a: h))

proc endHandleLocked*(h: int, code: CErrorCode) =
  ## Under the lock: handle `h` ends with `code`, its first end.
  let r = addr stage.handles[h]
  if r.endCode != CErrorCode(0) or r.released:
    return
  r.endCode = code
  for s in 0 ..< stage.nSubs:
    if stage.subs[s].handle == h and stage.subs[s].active:
      deactivate(s)
  for k in 0 ..< stage.nCalls:
    let c = addr stage.calls[k]
    if c.handle != h or c.phase != cpSubmitted or not c.admitted:
      continue
    markCancelled(k)
    if code == CErrorCode(ord(ecNotAuthorised)):
      discard decideLocked(k, routeEnded())
  scheduleEnd(h)
  changed()

proc liveSession*(route: int): int =
  ## Under the lock: remote route `route`'s live session, or -1.
  for i in 0 ..< stage.nSessions:
    if stage.sessions[i].route == route and stage.sessions[i].live:
      return i
  -1

proc endSessionLocked*(session: int, code: CErrorCode) =
  ## Under the lock: a session ends, and the invocation path of each handle on
  ## it [SPEC RUNTIME l.744]; its route stays as it is.
  let x = addr stage.sessions[session]
  if not x.live:
    return
  x.live = false
  for h in 0 ..< stage.nHandles:
    if stage.handles[h].session == session:
      endHandleLocked(h, code)
  changed()

proc endRouteLocked*(route: int, code: CErrorCode) =
  ## Under the lock: route `route` ends with `code`, and each of its handles.
  let r = addr stage.routes[route]
  if r.endCode != CErrorCode(0):
    return
  r.endCode = code
  r.kind = kindOf(code)
  r.ticket = false
  let s = liveSession(route)
  if s >= 0:
    stage.sessions[s].live = false
  for h in 0 ..< stage.nHandles:
    if stage.handles[h].route == route:
      endHandleLocked(h, code)
  changed()

proc endAdmissionLocked*(admission: int) =
  ## Under the lock: [SPEC RUNTIME l.3002-3011] an admission ends, and with it
  ## the routes made under it, revoked with their handles.
  let a = addr stage.admissions[admission]
  if a.ended:
    return
  a.ended = true
  for r in 0 ..< stage.nRoutes:
    if stage.routes[r].admission == admission:
      endRouteLocked(r, CErrorCode(ord(ecNotAuthorised)))
  changed()

proc expireDueLocked*() =
  ## Under the lock: [ROUTE-LEASE R10] what the stage clock has reached ends,
  ## as the Runtime's expiry does. A route at its `expires_at` is `revoked`
  ## with NOT_AUTHORISED, and each of its handles with it (RUNTIME l.2966,
  ## l.1261; core `engine.expireRoutes`). A session at its own end, which a
  ## renewal of its route that did not continue it left where it was
  ## (l.3600), ends its handles NOT_AUTHORISED while the route stays ready
  ## (core `engine.sessionExpired`). An admission's decision is replaced before
  ## its end, or ends the admission (`Script.refreshFails`).
  let now = stage.clockMs
  for i in 0 ..< stage.nAdmissions:
    let a = addr stage.admissions[i]
    if a.ended or now < a.endsAt:
      continue
    let validity = stage.script.admissionValidityMs
    if stage.script.refreshFails or validity <= 0:
      endAdmissionLocked(i)
    else:
      # [IMPL] Each fresh decision lasts from the end of the one it replaces.
      let n = (now - a.endsAt) div validity + 1
      a.endsAt += n * validity
      a.refreshes += int(n)
  for r in 0 ..< stage.nRoutes:
    let x = addr stage.routes[r]
    if x.endCode == CErrorCode(0) and x.expiresAt > 0 and now >= x.expiresAt:
      endRouteLocked(r, CErrorCode(ord(ecNotAuthorised)))
  for i in 0 ..< stage.nSessions:
    let x = addr stage.sessions[i]
    if x.live and now >= x.endsAt:
      endSessionLocked(i, CErrorCode(ord(ecNotAuthorised)))

proc admittedRunning(h: int): bool =
  ## Under the lock: a completion or handler of `h` decided or begun.
  for k in 0 ..< stage.nCalls:
    let c = addr stage.calls[k]
    if c.handle == h and c.phase in {cpDecided, cpCompleting}:
      return true
  for s in 0 ..< stage.nSubs:
    if stage.subs[s].handle == h and stage.subs[s].gate != 0:
      return true

proc runEnd*(h: int) =
  ## Handle `h`'s end report on this thread, unless it began or was taken.
  var fn: LogosRouteEndHandler
  var user: pointer
  var code: CErrorCode
  locked:
    let r = addr stage.handles[h]
    if stage.order == endLast:
      while r.endState == esScheduled and admittedRunning(h):
        waitStage()
      if stage.consumers[r.consumer].stopping:
        # [row 13, l.1461] Not begun before destroy: a release in destroy
        # suppresses it.
        return
    if r.endState != esScheduled:
      return
    if r.released:
      late("route end report")
    r.endState = esRunning
    r.within = false
    r.endThread = here()
    fn = r.endHandler
    user = r.endUser
    code = r.endCode
    changed()
  push(fkRouteEnd, h)
  fn(code, user)
  pop()
  locked:
    let r = addr stage.handles[h]
    r.endState = esDone
    r.endThread = 0
    changed()

proc runRouteEnd(j: Job) =
  runEnd(j.a)

runners[jkRouteEnd] = runRouteEnd

proc runEndRoute(j: Job) =
  ## A scripted end, decided on a worker: another thread than the one that saw
  ## its point.
  locked:
    endRouteLocked(j.a, j.code)

runners[jkEndRoute] = runEndRoute

proc takeWithin*(h: int) =
  ## [endWithin] An operation on `h` begins: a pending end report runs here
  ## first (l.1467).
  var run = false
  locked:
    let r = addr stage.handles[h]
    run = r.within and r.endState == esScheduled
  if run:
    runEnd(h)

proc withinTicker() =
  locked:
    let now = getMonoTime()
    let own = stage.script.withinFallbackMs
    let bound = (if own > 0: own else: WithinFallbackMs)
    for h in 0 ..< stage.nHandles:
      let r = addr stage.handles[h]
      if r.within and r.endState == esScheduled and
          (now - r.withinSince).inMilliseconds >= bound:
        r.within = false
        postLife(Job(kind: jkRouteEnd, a: h))

tickers[0] = withinTicker

proc takeScripted*(point: EndPoint, route: int): bool =
  ## Under the lock: whether the script's end is at `point` and still to be
  ## taken; it is then taken, and the route ends.
  if stage.script.endAt != point or route < 0:
    return false
  stage.script.endAt = epNone
  endRouteLocked(route, stage.script.endReason)
  true

proc beforeHandlerHook(s: int) =
  ## [plan §5, §6] A scripted end while a handler of the route runs; under
  ## `endFirst`, what was admitted waits until the end report returned.
  locked:
    let h = stage.subs[s].handle
    if h >= 0:
      discard takeScripted(epWhileHandler, stage.handles[h].route)
      if stage.order == endFirst:
        while stage.handles[h].endState in {esScheduled, esRunning}:
          waitStage()

beforeHandler = beforeHandlerHook

{.pop.}

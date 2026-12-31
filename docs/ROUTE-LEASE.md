# Route leases: the rules for every SDK

A route lease keeps one route usable for as long as a consumer needs it, across the end of its authority. These are
the rules for the lease in every Logos SDK (`logos-sdk-nim`, `logos-sdk-rust`, `logos-sdk-cpp`), written once so the
three do not drift. Each SDK names its own types and records its own choices in its own documents; where one differs
from a rule here, it says so there.

Spec references are to logos-lips `91b1e4cd` (`spec-module-runtime.md` as RUNTIME, `spec-module-interface.md` as
INTERFACE). Labels: `[SPEC X l.n]` mandated, `[Gn]` a recorded decision (core's `DECISIONS.md`), `[IMPL]` our
choice. The reference is logosd's CLI, `logos_daemon/cli/routes.nim` (G348).

| SDK | Lease | Since |
|---|---|---|
| C++ | `RouteLease` (`consumer.hpp`) | `v0.2.0-rc` |
| Nim kit | `RouteLease` (`kit/lease.nim`) | 0.3.0, after `v0.3.0-rc` |
| Rust | `RouteLease` (`lease.rs`) | 0.2.0, after `v0.2.0-rc` |

## Why

A route's authority has a validity end, and `expires_at` reports it [SPEC RUNTIME l.3112-3113]. At that end the
Runtime revokes the route with `authority-expired` [SPEC RUNTIME l.3191]: new operations get `NOT_AUTHORISED`
[SPEC RUNTIME l.1271], and the route cannot be renewed any more [SPEC RUNTIME l.3342, l.3604-3606]. A consumer
that only holds a handle fails after one validity, then opens a new route and retries whatever failed. A retry
after `TRANSPORT_ERROR` can run a call twice. The lease renews before the end, re-opens after one, and retries only
what the spec says never reached the provider.

A renewal normally leaves the handle in place. For a route of the same Runtime the Runtime MUST apply it to the live
handles "without replacing either" the handle or its session [SPEC RUNTIME l.3598], and a remote session can be
continued [SPEC RUNTIME l.3608-3654]. So a lease makes a new handle only when the answer calls for one (R2).

## R1. What a lease holds

- The request that opened the route: contract root, schema response, access, provider selector. Cardinality is
  `single`: a lease is one route [IMPL].
- **One contract.** An interface that a module implements is a contract of its own: a consumer that uses it holds a
  lease for it, beside the one for the module's own contract [SPEC RUNTIME l.418, l.877-879].
- The route identifier, the **end** the lease counts to (R2) and the **validity**: that end minus the time when the
  lease learned it (at the open, the re-open or the renewal).
- The current handle, and the handles it replaced that are not released yet (R5).
- The time before which it does not renew again, after a renewal that gained nothing (R2).
- Two clocks, given as a parameter (R3).

## R2. Renewal ahead of expiry

- **Due** when the lease has an end and less than `max(validity / 10, 5 s)` is left, or less than the caller's
  deadline is left [G348]. A validity of zero or less is always due.
- **No `expires_at`:** never due. The route's authority has no validity end [SPEC RUNTIME l.3112].
- **Lazily:** checked at each use of the lease, and by an explicit `renew_if_due` (R6). Nothing renews from a
  timer alone (R3).
- **How:** `renew_route` with a fresh request key [G339, G348; SPEC RUNTIME l.3318]. What the answer says of the
  session decides about the handle [G1400]:

| Answer | The handle has not ended | The handle has ended |
|---|---|---|
| No `session`: the same Runtime [SPEC RUNTIME l.3598, l.3633] | Keep it. The end moves to the answer's `expires_at` | Make a new one. The end moves |
| `continued` | Keep it. The end moves | Make a new one. The end moves |
| `not-continued` with a descriptor | Make a new one, once (below). The end does **not** move | Make a new one. The end moves |
| `not-continued` without one, or `unconfirmed` | Keep it. The end does not move, and the renewal counts as failed | The use fails with `NOT_READY`: the lease has no handle to give, and sent nothing |
| Refused | A failed renewal (R4) | R4 |

- **A handle that has refused the call counts as ended in this table,** for the use that it refused: that use needs
  another handle (R7).
- **The end moves in three cases only:** a success in the same Runtime, `continued`, or a handle made after the old
  one's end was reported. A handle made beside a live one may be on the old session, which "remains subject to its
  previous decision and expiry" [SPEC RUNTIME l.743, l.3600].
- **`not-continued` with a descriptor, once.** The Runtime gives this answer as long as an earlier exchange on the
  session is pending, and starts no other [SPEC RUNTIME l.3612-3614]. So one new handle is made after the first such
  answer. The same answer again, on the handle made after it, keeps that handle and counts as failed. Otherwise
  every renewal would make another handle, on the same session.
- **The end** is the earliest of the route's `expires_at`; after `continued`, the session's `expires_at` and the
  attempt's start plus `valid_for_ms` [SPEC RUNTIME l.3653]. A session can end long before its route
  [SPEC RUNTIME l.3624-3626]. This is the best the lease can know, not a promise: `materialize_route` returns no end,
  and nobody tells the end of an admission ahead of time (R11). The handle's own end report and a refused call stay
  the last word (R4, R7).
- A `continued` whose `revision` is not newer than the last one for this handle counts as failed
  [SPEC RUNTIME l.3653-3654].
- **One at a time.** A second caller that needs the renewal waits for the running one rather than take a handle
  that may end first [G348]. Then it gets what the caller that ran it gets: the handle, whatever it has left, since
  no better one exists; after a failed renewal, the current handle while it has the caller's deadline left, else the
  failure [IMPL]. In the asynchronous form (R8) it is not blocked.
- **A failed renewal** keeps the current handle, unless the route has ended (R4) [G348].

**The pause [G1402, IMPL].** A renewal that succeeds and moves nothing is ordinary: the authority ends at a fixed
time, or the session was not continued. The lease is then still due, and every use up to the end would renew again. So
after a renewal that failed or did not move the end, the lease waits before the next one: **a quarter of what is left,
at least 100 ms**, on the monotonic clock. A handle that has ended, or has refused the call, is always renewed at
once. Otherwise:

| The last renewal | A use that the handle fits | A use that needs more than the handle has left |
|---|---|---|
| Failed | Waits: it gets the handle | Renews at once: the next renewal may give it the time, and without one it fails anyway |
| Succeeded, and the end did not move | Waits: it gets the handle | Waits too: one more renewal gives the same. In the blocking form it gets the handle, whatever that has left; in the confined form `NOT_READY` (R8) |

- That `NOT_READY` is the **lease's own** answer, not a handle's refusal: no handle was asked. R7's retry does not take
  it for one, or each such use would renew after all.
- The price: when the authority is extended during a pause, a use with a long deadline notices it later, by at most a
  quarter of what was left.

**A renewal on demand: `renew_now` [G1411].** A provider may end an admission that had no traffic for a while (core
G1356), long before a renewal is due. A consumer that only listens to a quiet event asks for a renewal by itself, as
often as it likes; the lease still renews nothing from a timer (R3).

- It is made although none is due, also in a pause.
- The answer means what it always means (the first table). It is a success when the Runtime renewed the route and the
  lease has a handle, also when no end moved, so the caller learns that the link lives. A refusal is its failure.
- It never begins a pause, and is no failed renewal. A moved end ends a pause, as after any renewal; otherwise the pause
  stays as it was.
- While a renewal runs it waits for that one, and takes its answer. With no handle, or one that ended, it is the
  ordinary renewal or re-open (R4). In the replacement hook it renews nothing (R6).

**What is left: `left` [G1411]** answers how long the current handle still lives as far as the lease knows, or that
there is no live one. It asks the Runtime nothing. With it a consumer tells a failed renewal, after which events still
arrive, from a lost handle.

## R3. Time

- `expires_at` is wall clock [SPEC RUNTIME l.3165]. The Runtime ends the route at that time or at its own
  monotonic deadline, whichever comes first (core `engine.nim` `expired`), and clocks are not synchronized
  [SPEC RUNTIME l.3168-3170].
- **Two clocks [G1401].** When an answer arrives the lease reads the wall clock and a monotonic one, and fixes the end
  on both: the wall end, and the monotonic reading plus what the wall clock says is left. What is left at a use is
  the **smaller** of the two. A monotonic clock may stand still while the machine sleeps, and the route's validity
  does not: the wall clock covers that. A wall clock can be set back, and a lease that knows no other would then
  hand out a handle that has ended: the monotonic clock covers that.
- A lease that is given a wall clock and no monotonic one uses that wall clock for both; only a lease that is given
  neither uses the system's two. So a test that moves one clock never depends on real time.
- A limit: a wall clock that is wrong when the answer arrives misleads both ends. Only `continued` brings a validity
  that needs no wall clock [SPEC RUNTIME l.3651].
- Compare **at each use**. Never schedule renewal from a timer alone.
- Both clocks are a parameter of the lease, so a test moves them and never sleeps. The wall clock is the same as the
  stand-in's (R10).
- **A clock that was given is its consumer's code, as the callbacks are (R12) [G1414].** The lease reads it outside its
  lock, on any thread, and no more once it is closed or the module is gone: then it reads the system's. A close waits
  for a reading on another thread. In an SDK whose route set owns the lease, as Nim's does, that is the set's close:
  after a lease's own close a reading that had begun may still run. An SDK whose lease owns the clock with all that it
  uses, as Rust's does, needs none of this. A given clock closes nothing: that close would wait for the reading that it
  is made in.

## R4. Re-open after the route ended

- **A handle's end is not the route's.** The end a handle reports is the loss of its invocation path
  [SPEC INTERFACE l.1445], `TRANSPORT_ERROR` when no cause is known [SPEC INTERFACE l.1458], and the loss of a session
  alone "need not end the logical route" [SPEC RUNTIME l.3594]. So after the current handle's end the next use
  **renews first**, and makes a new handle for the same route: the route identifier stays.
- **A refused renewal is not the route's end while the handle lives [G1408].** A Runtime whose authority cannot be
  asked for a moment refuses a renewal with `NOT_AUTHORISED` too, and "a temporary evaluation failure does not by
  itself withdraw authority" [SPEC RUNTIME l.2850]. Then it is a failed renewal: the handle stays (R2), and no second
  route is opened beside one that is still ready.
- **The lease re-opens** when a renewal was refused with `NOT_AUTHORISED` or `NOT_READY` **and** the handle has ended
  or has refused a call. It has ended when its end was reported, or passed on one of the two clocks. A route that was
  closed, failed, revoked or expired is not renewed [SPEC RUNTIME l.3342, l.3604-3606, l.1271-1272], and its handles
  end with it, so the next use, or the retry of the refused call (R7), re-opens.
- A blocking call that the SDK itself refused, inside a handler of the lease's own route, is no refused call here (R7):
  that handle lives.
- `not-continued` and `unconfirmed` are no sign of the route's end: the renewal "remains successful"
  [SPEC RUNTIME l.3610].
- Then the same use **opens a new route** from the request it holds, as G348's `acquire` does ("established if there
  is none"): at most one renewal and one open per use, and the route identifier changes. Once the lease knows the
  route ended, later uses open without a renewal.
- With a **fresh request key.** The first key would replay the ended route's retained result
  [SPEC RUNTIME l.3320-3330], and replay never revives a route.
- A refused open is the use's failure (`NOT_AUTHORISED` when authority is denied, `NOT_READY` when no provider is
  ready [SPEC RUNTIME l.3307-3309]). The next use tries again.
- A route closed through the lease, or a lease that was closed, is never re-opened. A route set's close closes its
  leases, and a use that waits for one of their renewals returns. The lease knows only of a close made through it: a
  `close_route` made otherwise ends the handle with `NOT_READY` [SPEC RUNTIME l.1272], and the next use renews, is
  refused, and opens a new route as above.

## R5. Old handles

A renewal that keeps the handle leaves nothing behind, so replaced handles are rare: after `not-continued` with a
descriptor, a handle's own end, or a refused call.

- A replaced handle stays valid for whoever still holds it, until its own end [SPEC RUNTIME l.744, l.3600].
- The lease releases it once its end was reported and no prepared call is open on it, or when the lease is closed.
  It keeps **at most four** that have not ended [IMPL]: past that it releases the oldest one without an open call. A
  release never cancels a call in flight [IMPL].
- A call on a handle the lease already released is refused before dispatch with `NOT_READY`, which R7 retries.

## R6. Subscriptions across a replacement

- A renewal that keeps the handle leaves its subscriptions alone: it "MUST NOT interrupt an active subscription on
  that handle or change its identifier" [SPEC RUNTIME l.3599]. Nothing is subscribed again, and no hook runs.
- A subscription lives on the handle it was made on. A new handle inherits none [SPEC INTERFACE l.1478].
- **Subscriptions made through the lease.** An SDK's typed client made from a lease subscribes through the lease,
  and the lease carries each such subscription itself, so a consumer does not write the hook for it. At each
  replacement, before the hook, it subscribes on the new handle, then ends the subscription on the old one. The
  consumer holds one subscription object throughout; ending it ends the carrying. What a refused resubscription does is
  below. A closed lease ends them without their end callbacks.
- **A resubscription refused with `NOT_AUTHORISED`, `NOT_READY` or `TRANSPORT_ERROR` is tried again [G1417].** The old
  subscription delivers until its handle ends. A renewal makes no replacement, so the lease tries again not only at the
  next one, but also at a use (`renew_if_due` is one) once a pause is over [IMPL]:
  - **One try is for all that wait, and the pause is the lease's**, on the monotonic clock: 1 s, doubled once for each
    try that left one refused, at most 30 s, and 1 s again when none waits. A refused open makes no handle, so no try,
    and counts nothing.
  - **Where it runs.** A try may wait. So in the form that does not block (R8) it is never made inside the use: it is a
    task of its own on the module's thread, or runs on a thread of the SDK's. A refusal that the SDK itself makes,
    because of the thread the try is on (R7), counts neither for the pause nor for the end.
  - **When it ends.** Each subscription counts its own refusals in a row. Once the old one can deliver no more, because
    its handle's end was reported or it was released (the clocks of R4 do not say so), the first refusal that is the
    fifth or a later one in a row, and comes 15 s or more after the first of that row, ends the subscription with that
    refusal's code.

  So none stays silent for good while its consumer uses the lease. How soon it is told depends on how often: with a use
  each second, after about 15 s.
- **A subscription's own end** goes to the consumer, once, and ends the carrying. The Runtime ends one, and leaves its
  handle, when the consumer may no longer receive that event [SPEC RUNTIME l.961], and reports that as the
  subscription's end with `NOT_AUTHORISED` [SPEC INTERFACE l.1482-1483]; an SDK's delivery bound, and a
  resubscription refused with a contract error or for good as above, are such ends too, so a consumer may also see
  `NOT_READY` and `TRANSPORT_ERROR`. Of two that meet during a move, the consumer hears the first one's code. A
  **handle's** end is never one [SPEC INTERFACE l.1477], and is carried past.
- **No event is lost inside the SDK [G1412].** An SDK that queues events before it calls the handler delivers what the
  old subscription had already received, after it ended that one at the Runtime. It does not hold up the replacement
  for it. What waits has one limit over all the handles it came from, also while one handler call lasts through many
  replacements: past it the subscription ends as at the delivery bound.
- **The replacement hook.** The lease calls it once for every new handle, after a renewal or a re-open, with the old
  handle and the new one. In it the consumer moves the subscriptions it made on a handle: it subscribes on the new
  handle, then ends the old subscription. Hooks
  run one at a time, in the order of the replacements. A use of the lease from inside the hook gets the new handle and
  renews nothing. R12 has the rest.
- **`renew_if_due`.** A consumer that only listens never makes a call, so a lazy renewal never runs for it. It calls
  `renew_if_due` from its loop or a timer, at most half of `max(validity / 10, 5 s)` apart; once a second is a good
  default. R3 still compares with the clocks when it runs. The handle's end report is the last resort: the next use
  renews, or re-opens (R4).
- **Act on what `renew_if_due` answers.** A consumer that only listens has no other sign that the lease has nothing for
  it: a handle's end is not its subscriptions' [SPEC INTERFACE l.1477]. A helper that calls it in a loop gives each
  failure to a callback, with the code, and goes on: a lost local route heals.
- **What the consumer may see.** A duplicate, when both subscriptions deliver during the overlap. A gap, when the old
  session ended before the new subscription was made. Nothing is replayed: a subscription hears only what is
  published once its `subscribe` succeeded [SPEC INTERFACE l.1395]. A consumer that needs exactness reads the state
  again after it resubscribes.

## R7. Retry: `retry_is_safe`

- **Safe only for `NOT_AUTHORISED` and `NOT_READY`.** Provider code may complete only with `OK`,
  `METHOD_NOT_FOUND`, `INVALID_PARAMS`, `MODULE` or (for its own known cancellation) `CANCELLED`, and any other
  status from it is turned into `MODULE` [SPEC INTERFACE l.3331-3334]. `NOT_AUTHORISED` and `NOT_READY` come from
  "the boundary deciding whether to admit a new operation" [SPEC RUNTIME l.1271-1272, l.1279]: the call was not
  admitted, so it never reached the provider. The same codes from a failed preparation are safe by the same rule
  [G348].
- **Never safe:** `TRANSPORT_ERROR` ("does not prove that the provider did not execute the call"
  [SPEC RUNTIME l.1281-1282]), `TIMEOUT`, `CANCELLED`, `MODULE`, and every contract error.
- **One retry,** on a handle obtained after a renewal or a re-open, never on the handle that refused [G348]. If no new
  handle can be had, the first failure stands.
- **The lease's own `NOT_READY`** (R2, R8) is not retried: no handle refused anything.
- **An SDK's own refusal** answers `NOT_READY` before the binding is asked. It does not come from the boundary above
  and says nothing of the route, so the lease goes by its cause, not by its code:
  - **The calling thread may not block**, as a confined module's thread. Every handle refuses there, so the call is not
    retried, and the first failure stands. It starts nothing: no renewal, one that is due included, no handle, no hook.
    An SDK tests the thread before the lease looks at its end. On such a thread use the forms it allows. A form that
    takes the consumer's own function cannot know whether that function blocks: it asks for a handle first, so a
    renewal that is due may begin.
  - **The call is made inside a handler of the lease's own route.** Another handle for the same route may take it, so
    it is retried after a renewal. It never re-opens the route: when that renewal is refused, the first failure stands,
    or a second route would open beside one that is still ready. The price: each event whose handler calls this way
    costs a renewal, a handle and a move of the subscriptions. Better leave the handler first, and make the call
    then, with the asynchronous form where there is one.
- **Idempotency values.** Where the contract has its own, such as a spend's request id, the retry reuses it: build
  the request once, outside the retried call. Then even a wrong retry cannot act twice.

## R8. The asynchronous (confined) form

- Where a blocking Runtime Control call is refused (a confined module's own thread), renewal and re-open run as
  prepared Runtime Control calls. Until the answer arrives calls use the current handle.
- **A new handle is made on a thread of the lease's own [G1404].** `materialize_route` has no asynchronous form, and
  for a transported route it completes the connection and the Hello before it returns [SPEC RUNTIME l.741], which can
  take many seconds. Operations on one Runtime Control binding may start from several module threads
  [SPEC INTERFACE l.1922]. So the lease calls it there for every route, one call at a time, and the result comes
  back to the module's thread as a posted task. If no thread can be started the use answers `NOT_READY`; it never
  falls back to the module's thread.
- **Nothing on the module's thread waits for that thread.** Closing the lease or its set returns at once, and so does
  dropping the last copy of a lease; only a reading of a given clock that is under way on another thread is waited for
  (R3). The thread later finds the lease closed, releases the handle it made and calls nothing back. An asynchronous
  close ends when the thread is done and `close_route` was answered.
- **Only the module's stop waits for it,** once the module's own thread has ended and before `_MODULE_destroy`
  returns, because the binding and the code are gone afterwards. That holds also when nobody closed the lease or its
  set: the thread is known to the module's instance, not only to its set. The wait is short, since the stop
  ends what is still connecting.
- **A deadline is never straddled.** A call admitted on a handle that outlives the handle's session completes with
  `TRANSPORT_ERROR` and is never retried [SPEC RUNTIME l.1281-1282]. So the plain form never hands out a handle with
  less than the caller's deadline left: while the renewal runs it refuses with `NOT_READY` (retry-safe, nothing
  dispatched). The asynchronous form calls back with a handle once one has the deadline left, or with the renewal's
  or re-open's failure. That a kept handle has the renewed time is the Runtime's duty [SPEC RUNTIME l.3598].
- **A deadline longer than the route's validity can never be met.** Every use with it is due (R2). The plain form
  then refuses it every time, and the asynchronous form answers `NOT_READY` after each renewal; the blocking form
  renews at each such use. Keep a call's deadline below the validity.
- **A call without a deadline has no protection.** The lease then asks only that some time is left on the handle,
  and a call that outlives the handle's session ends with `TRANSPORT_ERROR`. On a confined thread, give a deadline.
- **The first use opens in the background.** With no route yet, the plain form answers `NOT_READY` and the open runs
  meanwhile. Start with the asynchronous form on a confined thread.
- **Closing the lease closes its route by name** here too (R11).
- One lease may be used both from the module's thread and from another. A callback that waits for a renewal or open
  that blocks on the other thread is answered when it ends, on the module's thread.
- The replacement hook and the lease's end run on the module's thread too (R12).

## R9. Typed clients keep the lease

A generated typed client built from a lease asks the lease for the handle at each call and applies R7, and its
subscriptions are the lease's to carry (R6). A client built from one handle per call is correct too, but a cached one
keeps an old handle until it fails.

## R10. Testing against the stand-in

`logos_sdk_common/testing/standin` expires routes as the Runtime does when a test asks
(`Script.routeValidityMs`, `setClock` and `advanceClock`; `routeKind` and `handleEnds` read what ended):

- `establish_route` and `renew_route` return `expires_at` (the stage clock plus the validity);
- the route ends at that time: `revoked`, `NOT_AUTHORISED` on its handles, its subscriptions ended;
- a renewal after it is refused with `NOT_AUTHORISED`;
- **a renewal of a route of the same Runtime is applied in place** [SPEC RUNTIME l.3598]: the route's live handles go
  on to the new end;
- the clock is the stage's, Unix milliseconds, moved by the test; an SDK's lease test gives its lease the same
  time;
- with `Script.authorityUntilMs`, no `expires_at` passes the authority's end, as the Runtime's is its decision's
  `valid_until` (core `engine.setValidity`): a renewal close to it does not extend, and at it both operations are
  refused with `NOT_AUTHORISED`;
- request keys [SPEC RUNTIME l.3320-3330]: a successful result is retained for its key, and the key reused with the
  same request answers it again without making, renewing or reviving a route, and without `invocation`; with another
  request it is `INVALID_PARAMS`. A lease that re-opened with its first key would get the ended route back;
- `endHandles` ends a route's handles while the route stays `ready`, as a lost invocation path does
  [SPEC INTERFACE l.1445; RUNTIME l.3594], and `endsReported` says when the consumer has heard.

**Remote routes** (`Script.remoteRoutes`) are what a consumer sees of a provider in another Runtime. No Transport is
involved. A route's handles share one live session [SPEC RUNTIME l.742-744], which a descriptor opens, once, and which
has an end of its own (`Script.sessionValidityMs`). `Script.renewSession` says what a renewal answers: `continued`,
`not-continued` with or without a descriptor, or `unconfirmed`. Only `continued` moves the session's end.

**Refusals and waits:** `renewFail` refuses renewals while the route goes on, `refuseCalls` refuses the next calls while
their handle lives, `renewLosesEvent` takes an event away with a renewal, and `holdMaterialize` makes
`materialize_route` wait as a dial does, until the test or the consumer's stop ends it.

**Open Admission** (`Script.admissionValidityMs`): a small `connect_remote`. Its binding has `establish_route`,
`renew_route`, `close_route`, `materialize_route` and its release, and nothing else. The admission is shared while a
binding or a live route needs it [SPEC RUNTIME l.2994, l.2997]. Each decision on it lasts `admissionValidityMs`, and the
stand-in replaces it in time by itself, as the target Runtime does [SPEC CAPABILITY AUTHORITY l.1026]: only
`admissionRefreshes` shows it. The admission ends by `endAdmissions`, as when policy denies it, or with its decision
while `refreshFails` is set.

A lease test against a stand-in that only returned `expires_at` would pass where the Runtime fails.

**The rows.** `lcn-conform consumer` runs these on a consumer that implements the `watch` probe's lease operations
(`logos_sdk_common/testing/conform/runner.nim`). They count at the stage: the handles, renewals, routes and
subscriptions it saw, not what the probe says of its lease.

| Option | Row | Holds |
|---|---|---|
| `--lease` | `renew` | One handle lives past its first end (R2) |
| | `subscription` | One subscription goes on across a renewal, and no end is reported (R6) |
| | `continued` | The same for a remote session; the next renewal is due by the session's end (R2) |
| | `not_continued` | One new handle for a descriptor, and the end moves only if the old session was gone (R2) |
| | `unconfirmed` | The handle stays, and nothing is re-opened (R2, R4) |
| | `refused_alive` | A renewal refused while the handle lives opens no second route (R4) |
| | `event_lost` | A subscription's own end is reported once, and is not carried (R6) |
| | `clock_back` | Either clock alone shows what is left (R3) |
| | `reopen`, `late_renewal` | A new route after the route's end (R4) |
| | `retry` | One retry, and only where it is safe (R7) |
| | `no_extension` | A renewal that gains nothing is not made for every use (R2) |
| | `transport_end` | After a handle's own end the route is renewed, not re-opened (R4) |
| | `old_handles` | At most four replaced handles (R5) |
| | `listen_failed` | `renew_if_due` answers its failure (R6) |
| | `renew_now` | On demand: made when none is due, a success without a gain, and no pause (R2) |
| | `handler_call` | A blocking call in a handler gets another handle, never another route (R7) |
| `--lease-confined` | `confined` | Renewal and re-open in the background, a deadline never straddled (R8) |
| | `confined_subscription` | A subscription across a renewal and a re-open, on the module's thread (R6, R8) |
| | `confined_open` | A slow `materialize_route` holds neither the module's thread nor a close (R8) |
| | `confined_unclosed` | The stop ends in time when nobody closed the lease or its set (R8) |
| | `confined_no_gain` | A deadline that cannot be met does not renew for every use (R2, R7) |
| | `confined_renew_now` | On demand, with the answer, on the module's thread (R2) |
| | `confined_blocking` | A blocking call on the module's thread fails and starts nothing (R7) |
| `--lease-remote` | `admission_end` | The lease ends with its admission, in order, once (R11) |
| | `admission_refused` | Two refusals while the handle lives do not end it (R11) |
| | `admission_refreshed` | The lease outlives the decisions on its admission, on one handle and one subscription, and a renewal on demand is made (R2, R11) |
| | `admission_release` | The consumer's release closes the route by name, and is an end that it hears (R11) |

`--lease-confined` needs a consumer whose probe runs on its confined module thread. The meter contract of these rows has
one event, so that another subscription goes on after `event_lost` is for each SDK's own tests. So is what an SDK does
with events it had queued (R6), the asynchronous release (R11), and closing in callbacks (R12).

## R11. A lease over `connect_remote`

A lease can be made over a Runtime Control binding that `connect_remote` gave. While its admission lives it is like any
other, R4 included: a provider that restarts is opened again on the same binding.

- **It ends with its admission, and gets no new one [G1403].** The routes of one consumer to that provider share the
  admission [SPEC RUNTIME l.2994], so one lease cannot replace it for the others, and "a fresh admission does not
  restore prior routes, handles or subscriptions" [SPEC RUNTIME l.3011]. The gap is the consumer's to see: it connects
  again, makes a new lease, subscribes, and reads its state again.
- **It has ended** when the binding was released; or, under Open Admission, when a renewal and the open after it were
  both refused with `NOT_AUTHORISED` **and** the handle has reported its end. The two refusals alone prove nothing: a
  Runtime refuses both while its authority is away for a moment. An admission that ends closes its sessions
  [SPEC RUNTIME l.3009], so the handle reports it.
- **Under Open Admission or not** a lease knows from the endpoint that its consumer gave to `connect_remote`: its
  `admission` is absent for Mutual Runtime Enrollment and present for Open Admission [SPEC RUNTIME l.2818]. The
  Runtime's answer does not say it [IMPL].
- **What it cannot tell apart.** The consumer's own Runtime needs an authority for the remote use too, and refuses both
  requests while it has none. The handle can end meanwhile in two ways: that Runtime ends the sessions, because the
  authority ended without a replacement [SPEC RUNTIME l.2851]; or the route runs out while the authority waits for a
  fresh decision [SPEC RUNTIME l.2849]. A lease under Open Admission ends then as well, although the admission may live
  on. Its consumer connects again, and shares that admission if it does [SPEC RUNTIME l.2994]. Under Mutual Runtime
  Enrollment the same moment is a failed renewal, and a later use opens the route again [IMPL].
- **Then, in this order:** each carried subscription gets its end callback, with `NOT_AUTHORISED` (`NOT_READY` for a
  released binding); the lease's own end callback runs, once; and every later use answers that code without a Runtime
  Control call. A lease that its consumer closed calls nothing.
- `TRANSPORT_ERROR` is not an end. The use fails with it, and the next one shows which it was.
- **No deadline.** The Runtimes refresh their decisions on an admission by themselves, and the consumer does nothing for
  it [SPEC INTERFACE l.3947]. Nor does anyone tell it an end ahead of time. So an admission has no part in when a
  renewal is due (R2), and a renewal does not keep it alive [SPEC RUNTIME l.3004].
- **The route is closed by name before the binding is released.** A route keeps its admission alive
  [SPEC RUNTIME l.2997], and the next `connect_remote` would then share the old one. So closing a lease closes its
  route. This holds for every lease that was made over the binding: also for one that
  another thread is closing at that moment, alone or with its set, and for one whose set is closed while its
  `close_route` or its open is not answered yet. The release closes what is still open and waits for the answers.
- **Releasing the binding does it all, in order [G1409].** The SDK's `release` refuses new operations, closes the
  route of each lease over the binding by name and releases its handles, runs the callbacks of the lease's end as
  above, closes the route sets over the binding, waits for what still runs [SPEC INTERFACE l.3953], and then does the
  Runtime's release: never inside a callback of that binding [SPEC INTERFACE l.3954], and always before
  `_MODULE_destroy` returns [SPEC INTERFACE l.3951]. All of it has happened when it returns. Its asynchronous form
  does the same without holding the thread, and answers at the end.
- **On a confined module's thread, release in the asynchronous form.** The plain form cannot wait there, nor inside a
  callback. An SDK whose release can answer refuses it with `NOT_READY` and changes nothing; one whose release cannot
  goes on in the background, and calls no handler and no callback of the consumer from then on. Either writes one
  diagnostic line.
- **Dropping the binding** (a destructor) does the same work and calls no callback: its owner may be half destroyed.
- **A module's stop that finds a release unfinished** does the rest itself, before `_MODULE_destroy` returns, and calls
  no callback of the consumer: the leases end without theirs, as for a drop, since none begins once the module's own
  destroy has run (R12). The asynchronous form's answer is not owed then. An SDK may still give it where that runs
  nothing of the module. So whatever the consumer's end callbacks free, its destroy must free too.
- `connect_remote` waits for a release of the same instance that is still finishing, where it can.
- **Under Mutual Runtime Enrollment** there is no admission, and such a lease does not end by itself: once the binding's
  connection is lost each use fails, with `TRANSPORT_ERROR` in core.

## R12. Callbacks

These are the replacement hook (R6), the lease's end (R11) and a carried subscription's end.

- They run after the lease has finished its own work, and never under its lock [G348]. The lease never calls its hook or
  its end from inside a native callback: a handle's end report comes in one, and is only noted there
  [SPEC INTERFACE l.1470]; the next use or `renew_if_due` acts on it.
- **Where they run.** In a confined module the replacement hook and the lease's end run on the module's thread, as a
  task of their own, queued before the uses that waited are answered. A use in between may see the new handle, or the
  lease's end, first. In a plain module they run on the thread of the use that found the end or, when that use is made
  inside a handler or a completion, on a thread of the SDK's. A carried subscription's end runs where that SDK runs the
  subscription's other handlers. In a confined module that is the module's thread in C++ and Nim, and the
  subscription's own thread in Rust.
- **The lease's end comes last [G1410].** It is queued, or called, only after each subscription's end handler has
  returned, also one that the subscription's own end had begun. So where that handler has a thread of its own, what it
  passes on to the module's thread is there before the lease's end.
- **In any of them, close the lease if you like [G1410].** Inside a handler of the handle it returns at once. In the
  hook and in the lease's end it may wait, as said below of a lease's own close: they run on the thread of a use, so a
  lock held around that use counts too. The hook and the lease's end may also close the route set. A subscription's
  end callback should not: close the set later, or in your destroy. What an SDK does otherwise there it does for every
  end, the Runtime's and the lease's alike.
- **Exactly once.** When a subscription's own end and the lease's meet, the consumer hears one of them, and no handler
  of that subscription starts after it.
- **The route set's close waits for them [G1415].** It returns only when no hook and no end of one of its leases runs on
  another thread, also of a lease that was closed before: whoever closes the set may then free what they use, unless
  that close was made in one of them. Made there it waits for none that may be waiting for it, and neither does a second
  close made there, as the first may be waiting for that one.
- **A lease's own close waits for no hook and no lease's end.** But it releases the lease's handles, and releasing a
  handle waits for what the Runtime runs in its callbacks [SPEC INTERFACE l.1436, l.1472; G225]. A kit may run a
  subscription's handlers in there, its end handler too, as those of C++ and Nim do in a plain module. The close then
  waits for one that runs on another thread. Where a subscription has a thread of its own for them, it need not.
  **Do not close a lease while you hold a lock that such a handler takes.**
- **The lease calls none of them once the module's own destroy has run [G1409],** over a remote binding or over the
  module's own. In a confined module that holds for what is queued behind the destroy on the module's thread too. One
  that has begun by then goes on, and only the set's close waits for it: so a module whose destroy frees what they use
  closes the set there first. A given clock is read no more either (R3). A subscription's handlers are its route's and
  not the lease's: they, and its end when its own route reports it, may begin until the set is closed.
- A close in the middle of an end stops the rest: the other subscriptions end without theirs, and the lease's end is not
  called.
- **A close takes the hook and the end callback out,** with what they captured, on the thread that closes. The last user
  of the lease's memory may be another thread, and frees only the SDK's own.

# Route leases: the rules for every SDK

A route lease keeps one route usable for as long as a consumer needs it, across the end of its authority. These are
the rules for the lease in every Logos SDK (`logos-sdk-nim`, `logos-sdk-rust`, `logos-sdk-cpp`), written once so the
three do not drift. Each SDK names its own types and records its own choices in its own documents; where one differs
from a rule here, it says so there.

Spec references are to logos-lips `6cac8335` (`spec-module-runtime.md` as RUNTIME, `spec-module-interface.md` as
INTERFACE). Labels: `[SPEC X l.n]` mandated, `[Gn]` a recorded decision (core's `DECISIONS.md`), `[IMPL]` our
choice. The reference is logosd's CLI, `logos_daemon/cli/routes.nim` (G348).

| SDK | Lease | Since |
|---|---|---|
| C++ | `RouteLease` (`consumer.hpp`) | Basecamp Step 12 |
| Nim kit | none yet: follows under these rules | |
| Rust | none yet: follows under these rules | |

## Why

A route's authority has a validity end, and `expires_at` reports it [SPEC RUNTIME l.2893-2894]. At that end the
Runtime revokes the route with `authority-expired` [SPEC RUNTIME l.2966]: new operations get `NOT_AUTHORISED`
[SPEC RUNTIME l.1261], and the route cannot be renewed any more [SPEC RUNTIME l.3094, l.3342-3344]. A consumer
that only holds a handle fails after one validity, then opens a new route and retries whatever failed. A retry
after `TRANSPORT_ERROR` can run a call twice. The lease renews before the end, re-opens after one, and retries only
what the spec says never reached the provider.

## R1. What a lease holds

- The request that opened the route: contract root, schema response, access, provider selector. Cardinality is
  `single`: a lease is one route [IMPL].
- The route identifier, its `expires_at` (whole milliseconds since 1970-01-01T00:00:00Z, wall clock
  [SPEC RUNTIME l.2940]) and its **validity**: `expires_at` minus the wall clock when the lease learned it (at the
  open, the re-open or the renewal).
- The current handle, and the handles it replaced that are not released yet (R5).
- A wall clock, given as a parameter (R3).

## R2. Renewal ahead of expiry

- **Due** when `expires_at` is present and less than `max(validity / 10, 5 s)` is left, or less than the
  caller's deadline is left [G348]. A validity of zero or less is always due.
- **No `expires_at`:** never due. The route's authority has no validity end [SPEC RUNTIME l.2893].
- **Lazily:** checked at each use of the lease, and by an explicit `renew_if_due` (R6). Nothing renews from a
  timer alone (R3).
- **How:** `renew_route` with a fresh request key [G339, G348; SPEC RUNTIME l.3072], then a new handle from the
  route (materialize). Renewal does not extend the session an existing handle is bound to: "That session remains
  subject to its previous decision and expiry" [SPEC RUNTIME l.3337-3338]. So the renewed authority is used only
  through the new handle, and the old one keeps its old end.
- **One at a time.** A second caller that needs the renewal waits for the running one rather than take a handle
  that may end first [G348]. Then it gets what the caller that ran it gets: the new handle, whatever it has left,
  since no better handle exists; after a failed renewal, the current handle while it has the caller's deadline left,
  else the failure [IMPL]. In the asynchronous form (R8) it is not blocked.
- **A failed renewal** keeps the current handle, unless the route has ended (R4) [G348].

## R3. Time

- `expires_at` is wall clock [SPEC RUNTIME l.2940]. The Runtime ends the route at that time or at its own
  monotonic deadline, whichever comes first (core `engine.nim` `expired`), and clocks are not synchronized
  [SPEC RUNTIME l.2943-2945].
- Compare with the wall clock **at each use**. Never schedule renewal from a monotonic timer alone: it stops while
  the machine sleeps, and the route's validity does not.
- The clock is a parameter of the lease, so a test moves it and never sleeps. It is the same clock as the
  stand-in's (R10).

## R4. Re-open after the route ended

- **A handle's end is not the route's.** The end a handle reports is the loss of its invocation path
  [SPEC INTERFACE l.1443], `TRANSPORT_ERROR` when no cause is known [SPEC INTERFACE l.1456], and connection loss
  alone need not make the route terminal [SPEC RUNTIME l.3335]. So after the current handle's end the next use
  **renews first**: a renewal makes a replacement handle for the same route [SPEC RUNTIME l.3338], and the route
  identifier stays.
- The lease learns that the route ended from a renewal refused with `NOT_AUTHORISED`, or with `NOT_READY` once the
  current handle's end was reported. A closed, failed, revoked or expired route is not renewed, and the refusal is
  classified by its cause [SPEC RUNTIME l.3094, l.3342-3344, l.1261-1262]. A `NOT_READY` renewal while the handle
  has not ended is the provider's readiness, not the route's end: the handle stays (R2).
- Then the same use **opens a new route** from the request it holds, as G348's `acquire` does ("established if there
  is none"): at most one renewal and one open per use, and the route identifier changes. Once the lease knows the
  route ended, later uses open without a renewal.
- With a **fresh request key.** The first key would replay the ended route's retained result
  [SPEC RUNTIME l.3074-3082], and replay never revives a route.
- A refused open is the use's failure (`NOT_AUTHORISED` when authority is denied, `NOT_READY` when no provider is
  ready [SPEC RUNTIME l.3061-3063]). The next use tries again.
- A route closed through the lease, or a lease that was closed, is never re-opened. A route set's close closes its
  leases, and a use that waits for one of their renewals returns. The lease knows only of a close made through it: a
  `close_route` made otherwise ends the handle with `NOT_READY` [SPEC RUNTIME l.1262], and the next use renews, is
  refused, and opens a new route as above.

## R5. Old handles

- A replaced handle stays valid for whoever still holds it, until its own end [SPEC RUNTIME l.3338].
- The lease releases it once its end was reported and no prepared call is open on it, or when the lease is closed.
  Past a few replaced handles that have not ended (each SDK says how many), it releases the oldest one without an
  open call. A release never cancels a call in flight [IMPL].
- A call on a handle the lease already released is refused before dispatch with `NOT_READY`, which R7 retries.

## R6. Subscriptions across a replacement

- A subscription lives on the handle it was made on, and that handle's session ends at its old expiry whatever the
  renewal did [SPEC RUNTIME l.3337-3338; INTERFACE l.1396].
- **Subscriptions made through the lease.** An SDK's typed client made from a lease subscribes through the lease,
  and the lease carries each such subscription itself, so a consumer does not write the hook for it. At each
  replacement, before the hook, it subscribes on the new handle, then ends the subscription on the old one. The
  consumer holds one subscription object throughout; ending it ends the carrying. Its end callback hears only the
  subscription's own end: the SDK's (such as its delivery bound), or a resubscription refused with a contract error.
  A handle's end is carried past [IMPL]. A resubscription refused with `NOT_AUTHORISED`, `NOT_READY` or
  `TRANSPORT_ERROR` is tried again at the next replacement, and the old subscription delivers until its handle ends.
  A closed lease ends them without their end callbacks.
- **The replacement hook.** The lease calls it once for every new handle, after a renewal or a re-open, with the old
  handle and the new one. In it the consumer moves the subscriptions it made on a handle: it subscribes on the new
  handle, then ends the old subscription. Hooks
  run one at a time, in the order of the replacements, and never under the lease's own lock [G348: no callback
  takes a handle lock]. A use of the lease from inside the hook gets the new handle and renews nothing.
- **`renew_if_due`.** A consumer that only listens never makes a call, so a lazy renewal never runs for it. It calls
  `renew_if_due` from its loop or a timer, at least once per `max(validity / 10, 5 s)`; R3 still compares with the
  wall clock when it runs. The handle's end report is the last resort: the next use renews, or re-opens (R4).
- **What the consumer may see.** A duplicate, when both subscriptions deliver during the overlap. A gap, when the old
  session ended before the new subscription was made. Nothing is replayed: a subscription hears only what is
  published once its `subscribe` succeeded [SPEC INTERFACE l.1394]. A consumer that needs exactness reads the state
  again after it resubscribes.

## R7. Retry: `retry_is_safe`

- **Safe only for `NOT_AUTHORISED` and `NOT_READY`.** Provider code may complete only with `OK`,
  `METHOD_NOT_FOUND`, `INVALID_PARAMS`, `MODULE` or (for its own known cancellation) `CANCELLED`, and any other
  status from it is turned into `MODULE` [SPEC INTERFACE l.3308-3311]. `NOT_AUTHORISED` and `NOT_READY` come from
  "the boundary deciding whether to admit a new operation" [SPEC RUNTIME l.1261-1262, l.1269]: the call was not
  admitted, so it never reached the provider. The same codes from a failed preparation are safe by the same rule
  [G348].
- **Never safe:** `TRANSPORT_ERROR` ("does not prove that the provider did not execute the call"
  [SPEC RUNTIME l.1271-1272]), `TIMEOUT`, `CANCELLED`, `MODULE`, and every contract error.
- **One retry,** on a handle obtained after a renewal or a re-open, never on the handle that refused [G348]. If no new
  handle can be had, the first failure stands.
- **An SDK's own refusal.** An SDK that refuses a call before the binding is asked, such as a blocking call on a
  confined module's thread, answers `NOT_READY` too, and is retried as the Runtime's is: the retry asks for another
  handle, and so starts a renewal each time. Harmless, and wasteful: on such a thread use the forms it allows.
- **Idempotency values.** Where the contract has its own, such as a spend's request id, the retry reuses it: build
  the request once, outside the retried call. Then even a wrong retry cannot act twice.

## R8. The asynchronous (confined) form

- Where a blocking Runtime Control call is refused (a confined module's own thread), renewal and re-open run as
  prepared Runtime Control calls, and the new handle is made on the module's thread when the answer arrives. Until
  then calls use the current handle.
- **A deadline is never straddled.** A call admitted on the old handle that outlives the old session completes with
  `TRANSPORT_ERROR` and is never retried [SPEC RUNTIME l.1271-1272]. So the plain form never hands out a handle with
  less than the caller's deadline left: while the renewal runs it refuses with `NOT_READY` (retry-safe, nothing
  dispatched). The asynchronous form calls back with a handle once one has the deadline left, or with the renewal's
  or re-open's failure.
- **A deadline longer than the route's validity can never be met.** Every use with it is due (R2). The plain form
  then refuses it every time, and the asynchronous form answers `NOT_READY` after each renewal; the blocking form
  renews at each such use. Keep a call's deadline below the validity.
- **A call without a deadline has no protection.** The lease then asks only that some time is left on the handle,
  and a call that outlives the handle's session ends with `TRANSPORT_ERROR`. On a confined thread, give a deadline.
- **The first use opens in the background.** With no route yet, the plain form answers `NOT_READY` and the open runs
  meanwhile. Start with the asynchronous form on a confined thread.
- One lease may be used both from the module's thread and from another. A callback that waits for a renewal or open
  that blocks on the other thread is answered when it ends, on the module's thread.
- Replacement hooks (R6) run on the module's thread too.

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
- a handle keeps the end it was made with after a renewal of its route [SPEC RUNTIME l.3338], as a session does in
  core (`engine.nim` `sessionExpired`): at that end it reports `NOT_AUTHORISED` while the route stays `ready`;
- the clock is the stage's, Unix milliseconds, moved by the test; an SDK's lease test gives its lease the same
  time;
- with `Script.authorityUntilMs`, no `expires_at` passes the authority's end, as the Runtime's is its decision's
  `valid_until` (core `engine.setValidity`): a renewal close to it does not extend, and at it both operations are
  refused with `NOT_AUTHORISED`;
- request keys [SPEC RUNTIME l.3074-3082]: a successful result is retained for its key, and the key reused with the
  same request answers it again without making, renewing or reviving a route; with another request it is
  `INVALID_PARAMS`. A lease that re-opened with its first key would get the ended route back;
- `endHandles` ends a route's handles while the route stays `ready`, as a lost invocation path does
  [SPEC INTERFACE l.1443; RUNTIME l.3335], and `endsReported` says when the consumer has heard.

A lease test against a stand-in that only returned `expires_at` would pass where the Runtime fails.
`lcn-conform consumer --lease` runs the lease cases on a consumer that implements the `watch` probe's lease
operations: `renew`, `subscription`, `reopen`, `late_renewal` and `retry`; `no_extension` (a renewal that does not
extend is made once per use, never in a loop); `transport_end` (after a handle's own end the route is renewed, not
re-opened). `lcn-conform consumer --lease-confined` runs `confined` (R8) on a consumer whose probe runs on its
confined module thread: the renewal and the re-open in the background, a deadline never straddled.

## Known follow-ups

From Fable's close of the lease review (2026-12-10). None affects a lease row as they stand:

- No row carries a subscription on a confined module's thread. `subscription` runs off it, and `confined` subscribes
  to nothing. Add that row when the first confined app subscribes through a lease.
- The stand-in's replay of a request key returns the retained result whole, `invocation` included. The Runtime's
  replayed route record leaves `invocation` out, and a consumer gets one through `renew_route` [SPEC RUNTIME
  l.3080-3081]. This matters only for a row about replay itself.

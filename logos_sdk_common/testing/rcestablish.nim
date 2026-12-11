## The Runtime's answers to an `establish_route` it cannot serve, shared by the
## two Runtime Control stand-ins: lcn-conform's route-refusing binding
## (`routerefusal`) and the consumer stand-in's (`standin/rc`) [IMPL; Fable's
## conform-route-refusal decision, B3 and B7].
##
## - `establishRequest` reads a request as the Runtime does before it looks
##   for a provider (core `engine.nim`, the `establish_route` handler): it
##   decodes with the mirrored contract type, then refuses INVALID_PARAMS, in
##   the Runtime's order, an access list that is not strictly ascending
##   [SPEC RUNTIME l.2932-2933], a provider selector with `all-runtime-visible`,
##   and a contract root that is not 32 bytes.
## - `noProviderReady` is the Runtime's answer when no provider of the contract
##   is ready: NOT_READY [SPEC RUNTIME l.3063], with the Runtime's message.
## - `notAuthorised` is its answer to a consumer without discovery authority,
##   which must not tell an unknown provider from a denied one
##   [SPEC RUNTIME l.3060-3061].

{.push raises: [], gcsafe.}

import results
import ../abi/cstatus
import ../cbor
import ../contracts/rc_types

export rc_types

func noProviderReady*(): InvocationFailure =
  ## [SPEC RUNTIME l.3063] No selected provider is ready (core `engine.nim`).
  failure(ecNotReady, "no selected provider is ready")

func notAuthorised*(): InvocationFailure =
  ## [SPEC RUNTIME l.3060-3061] As core answers a consumer that may not
  ## discover the provider.
  failure(ecNotAuthorised, "not authorised")

func before(a, b: openArray[byte]): bool =
  ## `a` sorts strictly before `b`, byte by byte, a prefix first.
  for i in 0 ..< min(a.len, b.len):
    if a[i] != b[i]:
      return a[i] < b[i]
  a.len < b.len

func ascending(list: seq[seq[byte]]): bool =
  ## Strictly ascending by each item's deterministic-CBOR bytes, as core's
  ## `routes.checkAccessOrder`.
  for i in 1 ..< list.len:
    if not before(encodeCbor(cbor(list[i - 1])), encodeCbor(cbor(list[i]))):
      return false
  true

func checkEstablish*(
    req: LogosNSRuntimeControlEstablishRouteRequest
): Result[void, InvocationFailure] =
  ## The Runtime's INVALID_PARAMS refusals of a decoded request, in its order
  ## and with its messages.
  for (name, list) in [
    ("methods", req.access.methods),
    ("publish_events", req.access.publish_events),
    ("subscribe_events", req.access.subscribe_events),
  ]:
    if list.isSome and not ascending(list.get):
      return err(
        failure(ecInvalidParams, "route_access." & name & " is not strictly ascending")
      )
  let all =
    req.cardinality.kind ==
    LogosNSRuntimeControlProviderRequirementCardinalityKind.All_runtime_visible
  if all and req.provider.isSome:
    return
      err(failure(ecInvalidParams, "a provider selector requires single cardinality"))
  if req.contract.schema_root.len != 32:
    return err(failure(ecInvalidParams, "the contract root is not 32 bytes"))
  ok()

proc establishRequest*(
    params: openArray[byte]
): Result[LogosNSRuntimeControlEstablishRouteRequest, InvocationFailure] =
  ## `params` read as the Runtime reads an `establish_route` request: one that
  ## does not decode is INVALID_PARAMS without detail [IMPL], then
  ## `checkEstablish`.
  let req = LogosNSRuntimeControlEstablishRouteRequest.decode(params).valueOr:
    return err(failure(ecInvalidParams, "the establish_route request does not decode"))
  ?checkEstablish(req)
  ok(req)

{.pop.}

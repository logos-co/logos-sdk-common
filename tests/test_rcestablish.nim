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
  import logos_sdk_common/iface/[accept, surface]
  import logos_sdk_common/testing/standin/contracts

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
      const alert =
        "_interface = \"alert\"\n\nalert.clear_request = {}\nalert.clear_response = {}\n\n" &
        "alert.raised_event = {}\n"
      let
        iface = acceptContractSet(alert).tryGet.primary.root
        set = acceptContractSet(
          "_module = \"siren\"\n_implements = [h'" & toHex(iface) & "']\n\n" &
            "siren.test_request = {}\nsiren.test_response = {}\n\nsiren.rang_event = {}\n",
          [alert],
        ).tryGet
        own = set.primary.root
        empty = encodeCbor(cborMap())
      for (root, methodName, event, other, otherEvent) in [
        (own, "test", "siren.rang_event", "clear", "alert.raised_event"),
        (iface, "clear", "alert.raised_event", "test", "siren.rang_event"),
      ]:
        checkpoint methodName
        var v =
          routeValidator(encodeCbor(schemaResponse(set, root).tryGet), root).tryGet
        check knowsMethod(addr v, methodName)
        check requestFailure(addr v, methodName, empty).isNone
        check knowsEvent(addr v, event)
        check eventFailure(addr v, event, empty).isNone
        check not knowsMethod(addr v, other)
        check requestFailure(addr v, other, empty).get.code == ecMethodNotFound
        check not knowsEvent(addr v, otherEvent)
        check eventFailure(addr v, otherEvent, empty).isSome

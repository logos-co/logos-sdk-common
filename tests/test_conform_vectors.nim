## Tests for `lcn-conform vectors` (SDK-2b; stepSDK-plan §6.3) [IMPL].

import std/[json, sets]
import unittest2
import logos_sdk_common/cbor
import logos_sdk_common/iface/outcome
import logos_sdk_common/testing/conform/vectors

suite "lcn-conform: shared validation vectors (§6.3)":
  test "all categories, contracts, UTF-8 path, NUL tstr, and depth 1024/1025 verdicts hold":
    let vecs = buildContractVectors().get
    check vecs.len >= 60

    var cats: HashSet[VectorCategory]
    var contracts: HashSet[string]
    var sawExactDepth = false
    var sawOverDepth = false
    var sawUtf8WithPath = false
    var sawNulWithPath = false

    for v in vecs:
      cats.incl(v.category)
      contracts.incl(v.contract)
      if v.category == vcValid:
        checkpoint v.contract & "." & v.meth & ":" & v.name
        check v.expectedCode == ecOk
        check v.expectedDetail.len == 0
      if v.name == "exact_max_depth_1024":
        sawExactDepth = true
        check v.expectedCode == ecOk
        check v.expectedDetail.len == 0
      elif v.name == "over_max_depth_1025":
        sawOverDepth = true
        check v.expectedCode == ecInvalidParams
        check v.expectedDetail.len == 0 # INTERFACE §4.5.1: no detail on depth overflow
      elif v.category == vcUtf8Path:
        check v.expectedCode == ecInvalidParams
        check v.expectedDetail.len > 0
        let d = decodeCbor(v.expectedDetail).get
        check d.lookup("reason").get.text == "schema-mismatch"
        check d.lookup("path").isSome and d.lookup("path").get.items.len >= 1
        sawUtf8WithPath = true
      elif v.category == vcNulTstr:
        check v.expectedCode == ecInvalidParams
        check v.expectedDetail.len > 0
        let d = decodeCbor(v.expectedDetail).get
        check d.lookup("reason").get.text == "schema-mismatch"
        check d.lookup("path").isSome and d.lookup("path").get.items.len >= 1
        sawNulWithPath = true
      elif v.category == vcNonDeterministic:
        check v.expectedCode == ecInvalidParams
        let d = decodeCbor(v.expectedDetail).get
        check d.lookup("reason").get.text == "non-deterministic-cbor"
        check d.lookup("path").isNone
      elif v.category == vcMalformed:
        check v.expectedCode == ecInvalidParams
        let d = decodeCbor(v.expectedDetail).get
        check d.lookup("reason").get.text == "malformed-cbor"
        check d.lookup("path").isNone

    for c in VectorCategory:
      checkpoint $c
      check c in cats
    for name in [
      "meter_module", "sensor_module", "shapes_module", "coverage_module",
      "ledger_module", "conform_probe_module",
    ]:
      check name in contracts
    check sawExactDepth
    check sawOverDepth
    check sawUtf8WithPath
    check sawNulWithPath

  test "JSON and canonical CBOR vector serialization round-trips cleanly":
    let vecs = buildContractVectors("meter_module").get
    check vecs.len > 10
    let j = parseJson(vectorsToJson(vecs))
    check j.kind == JArray and j.len == vecs.len
    let cborBytes = vectorsToCbor(vecs)
    let c = decodeCbor(cborBytes).get
    check c.kind == ckArray and c.items.len == vecs.len

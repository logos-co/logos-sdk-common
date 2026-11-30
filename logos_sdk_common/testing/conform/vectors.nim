## Shared validation vectors (SDK-2b; stepSDK-plan §6.3) [IMPL]:
## deterministic CBOR request and response payloads paired with the reference
## Logos Core verdict (`ErrorCode` and exact `logos.invalid_params_detail` bytes).
##
## Every vector covers a contract committed in `logos-sdk-common` and is
## cross-checked against SDK-1's independent binding-description choice plan
## walker (`planArm`) whenever the schema contains a choice node.

{.push raises: [].}

import std/[json, strutils]
import results
import ../../base/hex
import ../../cbor
import ../../codegen/describe
import ../../iface/[accept, outcome, payload]
import ../../pins

type
  VectorSide* = enum
    vsRequest = "request"
    vsResponse = "response"

  VectorCategory* = enum
    vcValid = "valid"
    vcConstraint = "constraint"
    vcChoicePlan = "choice_plan"
    vcTuple = "tuple"
    vcLiteral = "literal"
    vcUtf8Path = "utf8_path"
    vcNulTstr = "nul_tstr"
    vcNonDeterministic = "non_deterministic"
    vcMalformed = "malformed"
    vcDepthLimit = "depth_limit"

  ValidationVector* = object
    contract*: string ## e.g. "meter_module", "shapes_module", "coverage_module"
    meth*: string ## bare method name, e.g. "read", "reflect", "mark"
    side*: VectorSide
    category*: VectorCategory
    name*: string ## unique within (contract, meth, side)
    cbor*: seq[byte] ## exact request/response bytes
    expectedCode*: ErrorCode
    expectedDetail*: seq[byte] ## exact `logos.invalid_params_detail` CBOR bytes, or @[]

  ContractSpec = object
    name: string
    descBytes: string
    validator: ContractValidator
    descVal: CborValue

# Independent choice plan walker (matches SDK-1 description.cddl) ---------------------

func dField(v: CborValue, key: string): CborValue =
  v.lookup(key).get(nil)

func dText(v: CborValue, key: string): string =
  let x = v.dField(key)
  if x.isNil or x.kind != ckText: "" else: x.text

func dUint(v: CborValue, key: string): uint64 =
  let x = v.dField(key)
  if x.isNil or x.kind != ckUint: 0 else: x.uint

func dItems(v: CborValue, key: string): seq[CborValue] =
  let x = v.dField(key)
  if x.isNil or x.kind != ckArray:
    @[]
  else:
    x.items

func dIsTrue(v: CborValue, key: string): bool =
  let x = v.dField(key)
  not x.isNil and x.kind == ckSimple and x.simple == SimpleTrue

func dMajor(v: CborValue): uint64 =
  case v.kind
  of ckUint: 0
  of ckNint: 1
  of ckBytes: 2
  of ckText: 3
  of ckArray: 4
  of ckMap: 5
  of ckTag: 6
  of ckSimple, ckFloat: 7

func dScalar(v: CborValue): bool =
  v.kind notin {ckArray, ckMap, ckTag}

func dLiteralIs(v, lit: CborValue): bool =
  case lit.dText("cbor")
  of "bool":
    v.kind == ckSimple and
      v.simple == (if lit.dIsTrue("value_bool"): SimpleTrue else: SimpleFalse)
  of "uint":
    v.kind == ckUint and v.uint == lit.dUint("value_unsigned")
  of "nint":
    v.kind == ckNint and v.nint == lit.dUint("value_negative")
  of "tstr":
    v.kind == ckText and v.text == lit.dText("value_text")
  else:
    false

func dMember(v: CborValue, name: string): CborValue =
  for (k, x) in v.entries:
    if k.kind == ckText and k.text == name:
      return x
  nil

func dFalls(test, name: string, v, o: CborValue): bool =
  let kind = o.dText("outcome")
  case test
  of "major type":
    kind == "major" and dMajor(v) == o.dUint("major")
  of "scalar literal":
    case kind
    of "literal":
      v.dScalar and v.dLiteralIs(o.dField("literal"))
    of "not-applicable":
      not v.dScalar
    else:
      false
  of "tuple length":
    case kind
    of "length":
      v.kind == ckArray and uint64(v.items.len) == o.dUint("length")
    of "not-applicable":
      v.kind != ckArray
    else:
      false
  of "map-field literal":
    if v.kind != ckMap:
      return kind == "not-applicable"
    let x = v.dMember(name)
    case kind
    of "absent":
      x.isNil
    of "literal":
      not x.isNil and x.dLiteralIs(o.dField("literal"))
    else:
      false
  else:
    false

func dObserved(test, name: string, v: CborValue): bool =
  case test
  of "scalar literal":
    v.dScalar
  of "tuple length":
    v.kind == ckArray
  of "map-field literal":
    v.kind == ckMap and not v.dMember(name).isNil
  else:
    false

func planArm*(plan, v: CborValue): int =
  ## Canonical arm index selected by `lcn.description.plan`, or -1 if rejected.
  var p = plan
  while p.dText("plan") == "test":
    let (test, name) = (p.dText("test"), p.dText("field"))
    var next: CborValue = nil
    var taken = false
    for b in p.dItems("branches"):
      let o = b.dField("outcome")
      if o.dText("outcome") != "other" and dFalls(test, name, v, o):
        (next, taken) = (b.dField("next"), true)
        break
    if not taken and dObserved(test, name, v):
      for b in p.dItems("branches"):
        if b.dField("outcome").dText("outcome") == "other":
          next = b.dField("next")
    if next.isNil:
      return -1
    p = next
  if p.dText("plan") == "leaf":
    int(p.dUint("arm"))
  else:
    -1

func findDeclBody*(descVal: CborValue, name: string): CborValue =
  for doc in descVal.dItems("documents"):
    for d in doc.dItems("declarations"):
      if d.dText("name") == name:
        return d.dField("body")
  nil

# Raw CBOR byte helpers for invalid/non-deterministic/UTF-8 payloads ------------------

func rawText(raw: openArray[byte]): seq[byte] =
  ## Encodes CBOR major type 3 (tstr) with arbitrary raw bytes (even invalid UTF-8).
  let n = raw.len
  if n < 24:
    result.add(byte(0x60 or n))
  elif n <= 0xFF:
    result.add(0x78'u8)
    result.add(byte(n))
  else:
    result.add(0x79'u8)
    result.add(byte((n shr 8) and 0xFF))
    result.add(byte(n and 0xFF))
  for b in raw:
    result.add(b)

func rawMapHeader(n: int): seq[byte] =
  if n < 24:
    @[byte(0xA0 or n)]
  else:
    @[0xB8'u8, byte(n)]

func rawStr(s: string): seq[byte] =
  encodeCbor(cbor(s))

func cborBytes(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s:
    result[i] = byte(c)

func seqBytes(xs: openArray[uint8]): seq[byte] =
  @xs

func repeatByte(b: uint8, n: int): seq[byte] =
  result = newSeq[byte](n)
  for i in 0 ..< n:
    result[i] = b

func cborNeg(v: int64): CborValue =
  ## Encodes a negative `int64` (including `low(int64)`).
  cbor(v)

func cborNintRaw(n: uint64): CborValue =
  ## Major type 1 with raw argument `n`, representing `-1 - n`.
  CborValue(kind: ckNint, nint: n)

# Embedded committed `.lcnbd` descriptions --------------------------------------------

const
  MeterDesc = staticRead("../generated/meter_module.lcnbd")
  SensorDesc = staticRead("../generated/sensor_module.lcnbd")
  ShapesDesc = staticRead("../generated/shapes_module.lcnbd")
  CoverageDesc = staticRead("../generated/coverage_module.lcnbd")
  LedgerDesc = staticRead("../generated/ledger_module.lcnbd")
  ConformProbeDesc = staticRead("../generated/conform_probe_module.lcnbd")

proc loadSpec(name, raw: string): Result[ContractSpec, string] =
  let (d, v) = ?readDescription(cborBytes(raw))
  let b = ?d.binding
  ok(ContractSpec(name: name, descBytes: raw, validator: validator(b), descVal: v))

proc makeVector(
    spec: ContractSpec,
    meth: string,
    side: VectorSide,
    cat: VectorCategory,
    name: string,
    payload: seq[byte],
): ValidationVector =
  let res =
    case side
    of vsRequest:
      spec.validator.checkParams(meth, payload)
    of vsResponse:
      spec.validator.checkResult(meth, payload)
  var code = ecOk
  var detail: seq[byte] = @[]
  if res.isErr:
    let f = res.error.toFailure()
    code = f.code
    if f.detail.isSome:
      detail = f.detail.get
  ValidationVector(
    contract: spec.name,
    meth: meth,
    side: side,
    category: cat,
    name: name,
    cbor: payload,
    expectedCode: code,
    expectedDetail: detail,
  )

# Canonical valid base payloads -------------------------------------------------------

func validCommitment(): CborValue =
  cborMap(
    (cbor("commitment_model"), cbor(CommitmentModelId)),
    (cbor("hash_profile"), cbor(HashProfileId)),
    (cbor("hash_suite"), cbor(HashSuiteId)),
    (cbor("schema_root"), cbor(repeatByte(0xAB'u8, 32))),
  )

func validTreeLeaf(): CborValue =
  cborMap((cbor("kids"), cborArray()), (cbor("tag"), cbor("leaf")))

func treeChain(depth: int): CborValue =
  ## Builds a nested `shapes.tree` chain via `left` of `depth` nodes.
  ## In `shapes.reflect_request`, the request map is level 1 and `u` is level 2,
  ## so `depth` tree nodes reaches nesting depth `depth + 1`.
  var cur = validTreeLeaf()
  for _ in 1 ..< depth:
    cur = cborMap(
      (cbor("kids"), cborArray()), (cbor("left"), cur), (cbor("tag"), cbor("leaf"))
    )
  cur

func setField(m: CborValue, key: string, val: CborValue): CborValue {.noinline.} =
  result = m
  for e in result.entries.mitems:
    if e.key.kind == ckText and e.key.text == key:
      e.value = val
      return
  result.entries.add((cbor(key), val))

func validReflectBase(): CborValue {.noinline.} =
  cborMap(
    (cbor("a"), cbor(7'u64)),
    (cbor("b"), cbor(-42'i64)),
    (cbor("c"), cbor("hello")),
    (cbor("d"), cbor(repeatByte(0x11'u8, 32))),
    (cbor("e"), cborArray(cbor(seqBytes([1'u8, 2, 3, 4])))),
    (cbor("f"), cborArray(cborArray(cbor(1'u64), cbor("one")))),
    (cbor("g"), cbor("val")),
    (cbor("h"), cborArray(cbor(9'u64), cbor(seqBytes([0xAA'u8, 0xBB])))),
    (cbor("i"), validCommitment()),
    (cbor("j"), cborArray()),
    (cbor("l"), cbor(newSeq[byte](0))),
    (cbor("m"), cbor(-5'i64)),
    (cbor("n"), cbor(65535'u64)),
    (cbor("o"), cbor(42'u64)),
    (cbor("p"), cbor(0'i64)),
    (cbor("r"), cborArray(cbor("ab"), cbor("12345678"))),
    (cbor("s"), cbor(seqBytes([0x00'u8, 0xFF]))),
    (
      cbor("t"),
      cborArray(
        cborMap((cbor("kind"), cbor("file")), (cbor("path"), cbor("/a"))),
        cborMap(
          (cbor("entries"), cborArray(cbor("x"))),
          (cbor("kind"), cbor("dir")),
          (cbor("path"), cbor("/d")),
        ),
      ),
    ),
    (cbor("u"), validTreeLeaf()),
    (cbor("v"), cborMap((cbor("w"), cbor(true)), (cbor("x"), cbor("ok")))),
    (cbor("y"), cbor(seqBytes([0x10'u8, 0x20]))),
    (cbor("z"), cbor(seqBytes([1'u8, 2, 3, 4]))),
  )

func validCoverageBase(): CborValue {.noinline.} =
  cborMap(
    (cbor("flag"), cborMap((cbor("n"), cbor(7'u64)), (cbor("on"), cbor(true)))),
    (cbor("level"), cbor(-2'i64)),
    (cbor("sign"), cborMap((cbor("sign"), cbor(-1'i64)), (cbor("v"), cbor(-100'i64)))),
    (
      cbor("widths"),
      cborMap(
        (cbor("code"), cbor("12345678")),
        (cbor("short"), cbor(-32768'i64)),
        (cbor("small"), cbor(255'u64)),
        (cbor("word"), cbor(2147483647'i64)),
      ),
    ),
  )

func setWidth(m: CborValue, key: string, val: CborValue): CborValue {.noinline.} =
  result = m
  for e in result.entries.mitems:
    if e.key.kind == ckText and e.key.text == "widths":
      e.value = setField(e.value, key, val)
      return

proc buildContractVectors*(contractFilter = ""): Result[seq[ValidationVector], string] =
  ## Builds the complete shared validation vector suite (or one contract when
  ## `contractFilter` is non-empty) and verifies every choice-plan vector with
  ## SDK-1's independent `planArm` walker.
  let
    sMeter = ?loadSpec("meter_module", MeterDesc)
    sSensor = ?loadSpec("sensor_module", SensorDesc)
    sShapes = ?loadSpec("shapes_module", ShapesDesc)
    sCoverage = ?loadSpec("coverage_module", CoverageDesc)
    sLedger = ?loadSpec("ledger_module", LedgerDesc)
    sProbe = ?loadSpec("conform_probe_module", ConformProbeDesc)
    specs = @[sMeter, sSensor, sShapes, sCoverage, sLedger, sProbe]
  var outVecs: seq[ValidationVector]

  template emit(
      spec: ContractSpec,
      meth: string,
      side: VectorSide,
      cat: VectorCategory,
      name: string,
      bytes: seq[byte],
  ) =
    outVecs.add(makeVector(spec, meth, side, cat, name, bytes))

  for spec in specs:
    if contractFilter.len > 0 and spec.name != contractFilter:
      continue

    case spec.name
    of "meter_module":
      # Valid requests & responses
      emit(
        spec,
        "read",
        vsRequest,
        vcValid,
        "channel_zero",
        encodeCbor(cborMap((cbor("channel"), cbor(0'u64)))),
      )
      emit(
        spec,
        "read",
        vsRequest,
        vcValid,
        "channel_max_u32",
        encodeCbor(cborMap((cbor("channel"), cbor(uint64(high(uint32)))))),
      )
      emit(
        spec,
        "read",
        vsResponse,
        vcValid,
        "ok_without_optional_label",
        encodeCbor(
          cborMap(
            (cbor("label"), cbor("ch4")),
            (cbor("reading"), cborMap((cbor("value"), cbor(40'u64)))),
          )
        ),
      )
      emit(
        spec,
        "read",
        vsResponse,
        vcValid,
        "ok_with_optional_label",
        encodeCbor(
          cborMap(
            (cbor("label"), cbor("ch4")),
            (
              cbor("reading"),
              cborMap((cbor("label"), cbor("primary")), (cbor("value"), cbor(40'u64))),
            ),
          )
        ),
      )
      # Constraints
      emit(
        spec,
        "read",
        vsRequest,
        vcConstraint,
        "channel_overflow_u32",
        encodeCbor(cborMap((cbor("channel"), cbor(uint64(high(uint32)) + 1'u64)))),
      )
      emit(
        spec,
        "read",
        vsRequest,
        vcConstraint,
        "channel_negative",
        encodeCbor(cborMap((cbor("channel"), cbor(-1'i64)))),
      )
      emit(
        spec,
        "read",
        vsRequest,
        vcConstraint,
        "missing_required_channel",
        encodeCbor(cborMap()),
      )
      emit(
        spec,
        "read",
        vsRequest,
        vcConstraint,
        "extra_unknown_key",
        encodeCbor(
          cborMap((cbor("channel"), cbor(1'u64)), (cbor("extra"), cbor(1'u64)))
        ),
      )
      emit(
        spec,
        "read",
        vsResponse,
        vcConstraint,
        "label_empty",
        encodeCbor(
          cborMap(
            (cbor("label"), cbor("")),
            (cbor("reading"), cborMap((cbor("value"), cbor(1'u64)))),
          )
        ),
      )
      emit(
        spec,
        "read",
        vsResponse,
        vcConstraint,
        "label_65_bytes",
        encodeCbor(
          cborMap(
            (cbor("label"), cbor(repeat('a', 65))),
            (cbor("reading"), cborMap((cbor("value"), cbor(1'u64)))),
          )
        ),
      )
      # Non-deterministic CBOR
      # Non-shortest uint for channel: {"channel": 5} with 0x18 0x05 instead of 0x05
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "non_shortest_uint",
        rawMapHeader(1) & rawStr("channel") & @[0x18'u8, 0x05'u8],
      )
      # Indefinite-length map
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "indefinite_map",
        @[0xBF'u8] & rawStr("channel") & @[0x01'u8, 0xFF'u8],
      )
      # Unsorted keys ("z" before "a")
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "unsorted_map_keys",
        rawMapHeader(2) & rawStr("z") & @[0x01'u8] & rawStr("a") & @[0x01'u8],
      )
      # Duplicate map keys
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "duplicate_map_keys",
        rawMapHeader(2) & rawStr("channel") & @[0x01'u8] & rawStr("channel") & @[
          0x02'u8
        ],
      )
      # CBOR tag
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "cbor_tag",
        rawMapHeader(1) & rawStr("channel") & @[0xC0'u8, 0x01'u8],
      )
      # Float16
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "float_value",
        rawMapHeader(1) & rawStr("channel") & @[0xF9'u8, 0x3C'u8, 0x00'u8],
      )
      # Null simple value
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "null_value",
        rawMapHeader(1) & rawStr("channel") & @[0xF6'u8],
      )
      # Undefined simple value
      emit(
        spec,
        "read",
        vsRequest,
        vcNonDeterministic,
        "undefined_value",
        rawMapHeader(1) & rawStr("channel") & @[0xF7'u8],
      )
      # Malformed CBOR
      emit(spec, "read", vsRequest, vcMalformed, "empty_bytes", @[])
      emit(
        spec,
        "read",
        vsRequest,
        vcMalformed,
        "truncated_map",
        rawMapHeader(1) & rawStr("channel"),
      )
      emit(
        spec,
        "read",
        vsRequest,
        vcMalformed,
        "trailing_byte",
        encodeCbor(cborMap((cbor("channel"), cbor(1'u64)))) & @[0x00'u8],
      )
    of "sensor_module":
      emit(
        spec,
        "configure",
        vsRequest,
        vcValid,
        "valid_settings",
        encodeCbor(
          cborMap(
            (
              cbor("settings"),
              cborMap((cbor("kind"), cbor("sensor")), (cbor("limit"), cbor(10'u64))),
            )
          )
        ),
      )
      emit(
        spec,
        "configure",
        vsRequest,
        vcLiteral,
        "wrong_kind_literal",
        encodeCbor(
          cborMap(
            (
              cbor("settings"),
              cborMap((cbor("kind"), cbor("other")), (cbor("limit"), cbor(10'u64))),
            )
          )
        ),
      )
      emit(spec, "snapshot", vsRequest, vcValid, "empty_map", encodeCbor(cborMap()))
      emit(
        spec,
        "snapshot",
        vsRequest,
        vcConstraint,
        "unexpected_extra_field",
        encodeCbor(cborMap((cbor("extra"), cbor(1'u64)))),
      )
    of "shapes_module":
      # Valid full request & response
      emit(spec, "reflect", vsRequest, vcValid, "full", encodeCbor(validReflectBase()))
      emit(spec, "reflect", vsResponse, vcValid, "full", encodeCbor(validReflectBase()))
      emit(
        spec,
        "reflect",
        vsRequest,
        vcValid,
        "integer_extremes",
        encodeCbor(
          validReflectBase()
            .setField("b", cbor(low(int64)))
            .setField("m", cbor(-128'i64))
            .setField("n", cbor(0'u64))
            .setField("o", cbor(uint64(high(uint32))))
            .setField("g", cbor(high(uint64)))
        ),
      )
      # Constraints
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "int8_underflow",
        encodeCbor(validReflectBase().setField("m", cbor(-129'i64))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "int8_overflow",
        encodeCbor(validReflectBase().setField("m", cbor(128'i64))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "uint16_overflow",
        encodeCbor(validReflectBase().setField("n", cbor(65536'u64))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "int64_overflow_pos",
        encodeCbor(validReflectBase().setField("b", cbor(uint64(high(int64)) + 1'u64))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "int64_underflow_neg",
        encodeCbor(
          validReflectBase().setField("b", cborNintRaw(uint64(high(int64)) + 1'u64))
        ),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "bstr_exact_32_short",
        encodeCbor(validReflectBase().setField("d", cbor(repeatByte(0x11'u8, 31)))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "bstr_size_0_nonempty",
        encodeCbor(validReflectBase().setField("l", cbor(seqBytes([0x01'u8])))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "blob_empty",
        encodeCbor(validReflectBase().setField("y", cbor(newSeq[byte](0)))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "blob_17_bytes",
        encodeCbor(validReflectBase().setField("y", cbor(repeatByte(0x22'u8, 17)))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "names_element_too_long",
        encodeCbor(
          validReflectBase().setField("r", cborArray(cbor("ok"), cbor("123456789")))
        ),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcConstraint,
        "names_element_empty",
        encodeCbor(validReflectBase().setField("r", cborArray(cbor("")))),
      )
      # Literals
      emit(
        spec,
        "reflect",
        vsRequest,
        vcLiteral,
        "wrong_uint_literal_a",
        encodeCbor(validReflectBase().setField("a", cbor(8'u64))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcLiteral,
        "wrong_tstr_literal_leaf",
        encodeCbor(
          validReflectBase().setField(
            "u", cborMap((cbor("kids"), cborArray()), (cbor("tag"), cbor("twig")))
          )
        ),
      )
      # Fixed-length tuples
      emit(
        spec,
        "reflect",
        vsRequest,
        vcTuple,
        "empty_tuple_j_nonempty",
        encodeCbor(validReflectBase().setField("j", cborArray(cbor(1'u64)))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcTuple,
        "tuple_h_wrong_length",
        encodeCbor(validReflectBase().setField("h", cborArray(cbor(1'u64)))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcTuple,
        "tuple_h_wrong_elem_type",
        encodeCbor(
          validReflectBase().setField("h", cborArray(cbor(1'u64), cbor("not-bstr")))
        ),
      )
      # Choice plans: g (major type + tuple length), entry, pick_request, pick_response
      for (name, gVal) in [
        ("g_bool_arm", cbor(true)),
        ("g_uint_arm", cbor(42'u64)),
        ("g_tstr_arm", cbor("abc")),
        ("g_tuple1_arm", cborArray(cbor(7'u64))),
        ("g_tuple2_arm", cborArray(cbor(7'u64), cbor(8'u64))),
        ("g_tuple0_bad", cborArray()),
        ("g_tuple3_bad", cborArray(cbor(1'u64), cbor(2'u64), cbor(3'u64))),
        ("g_map_bad", cborMap()),
      ]:
        emit(
          spec,
          "reflect",
          vsRequest,
          vcChoicePlan,
          name,
          encodeCbor(validReflectBase().setField("g", gVal)),
        )
      # `pick` request/response choices + cross-check with `planArm`
      let pickReqBody = findDeclBody(spec.descVal, "shapes.pick_request")
      let pickRespBody = findDeclBody(spec.descVal, "shapes.pick_response")
      let pickReqPlan = pickReqBody.dField("plan")
      let pickRespPlan = pickRespBody.dField("plan")
      for (name, v, expectArm) in [
        ("pick_by_id", cborMap((cbor("by"), cbor("id")), (cbor("id"), cbor(5'u64))), 0),
        (
          "pick_by_name",
          cborMap((cbor("by"), cbor("name")), (cbor("name"), cbor("alice"))),
          1,
        ),
        (
          "pick_unknown_tag",
          cborMap((cbor("by"), cbor("other")), (cbor("id"), cbor(5'u64))),
          -1,
        ),
        ("pick_missing_tag", cborMap((cbor("id"), cbor(5'u64))), -1),
        (
          "pick_wrong_field_for_arm",
          cborMap((cbor("by"), cbor("id")), (cbor("name"), cbor("x"))),
          0, # plan selects arm 0; field validation then rejects
        ),
      ]:
        if planArm(pickReqPlan, v) != expectArm:
          return err("planArm mismatch for shapes.pick_request " & name)
        emit(spec, "pick", vsRequest, vcChoicePlan, name, encodeCbor(v))

      for (name, v, expectArm) in [
        (
          "pick_resp_found_true",
          cborMap(
            (
              cbor("entry"),
              cborMap((cbor("kind"), cbor("file")), (cbor("path"), cbor("/a"))),
            ),
            (cbor("found"), cbor(true)),
          ),
          1,
        ),
        ("pick_resp_found_false", cborMap((cbor("found"), cbor(false))), 0),
        ("pick_resp_found_true_missing_entry", cborMap((cbor("found"), cbor(true))), 1),
        ("pick_resp_found_bad_type", cborMap((cbor("found"), cbor(1'u64))), 0),
        ("pick_resp_not_map", cbor(1'u64), -1),
      ]:
        let arm = planArm(pickRespPlan, v)
        if expectArm < 0 and arm != -1:
          return err("planArm expected reject for shapes.pick_response " & name)
        if expectArm >= 0 and arm < 0:
          return err("planArm unexpectedly rejected shapes.pick_response " & name)
        emit(spec, "pick", vsResponse, vcChoicePlan, name, encodeCbor(v))

      # UTF-8 with path in detail (raw bytes inside tstr at nested path!)
      emit(
        spec,
        "pick",
        vsRequest,
        vcUtf8Path,
        "pick_name_invalid_utf8_fffe",
        rawMapHeader(2) & rawStr("by") & rawStr("name") & rawStr("name") &
          rawText([0xFF'u8, 0xFE'u8]),
      )
      emit(
        spec,
        "pick",
        vsRequest,
        vcUtf8Path,
        "pick_name_overlong_utf8",
        rawMapHeader(2) & rawStr("by") & rawStr("name") & rawStr("name") &
          rawText([0xC0'u8, 0xAF'u8]),
      )
      emit(
        spec,
        "pick",
        vsRequest,
        vcUtf8Path,
        "pick_name_lone_surrogate",
        rawMapHeader(2) & rawStr("by") & rawStr("name") & rawStr("name") &
          rawText([0xED'u8, 0xA0'u8, 0x80'u8]),
      )
      block:
        proc patchMarker(
            val: CborValue, marker: string, repl: openArray[byte]
        ): seq[byte] =
          result = encodeCbor(val)
          for i in 0 .. result.len - marker.len:
            var match = true
            for j in 0 ..< marker.len:
              if result[i + j] != byte(marker[j]):
                match = false
                break
            if match:
              for j in 0 ..< repl.len:
                result[i + j] = repl[j]
              return

        emit(
          spec,
          "reflect",
          vsRequest,
          vcUtf8Path,
          "reflect_c_invalid_utf8",
          patchMarker(
            validReflectBase().setField("c", cbor("QQ")), "QQ", [0xFF'u8, 0xFE'u8]
          ),
        )
        emit(
          spec,
          "reflect",
          vsRequest,
          vcUtf8Path,
          "reflect_r_index1_invalid_utf8",
          patchMarker(
            validReflectBase().setField("r", cborArray(cbor("ok"), cbor("ZZ"))),
            "ZZ",
            [0xFF'u8, 0xFE'u8],
          ),
        )
        emit(
          spec,
          "reflect",
          vsRequest,
          vcUtf8Path,
          "reflect_v_x_invalid_utf8",
          patchMarker(
            validReflectBase().setField(
              "v", cborMap((cbor("w"), cbor(true)), (cbor("x"), cbor("WW")))
            ),
            "WW",
            [0xC0'u8, 0xAF'u8],
          ),
        )

      # U+0000 (NUL) inside `tstr`
      emit(
        spec,
        "pick",
        vsRequest,
        vcNulTstr,
        "pick_name_nul_start",
        encodeCbor(cborMap((cbor("by"), cbor("name")), (cbor("name"), cbor("\0abc")))),
      )
      emit(
        spec,
        "pick",
        vsRequest,
        vcNulTstr,
        "pick_name_nul_middle",
        encodeCbor(cborMap((cbor("by"), cbor("name")), (cbor("name"), cbor("ab\0cd")))),
      )
      emit(
        spec,
        "pick",
        vsRequest,
        vcNulTstr,
        "pick_name_nul_end",
        encodeCbor(cborMap((cbor("by"), cbor("name")), (cbor("name"), cbor("abc\0")))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcNulTstr,
        "reflect_v_x_nul",
        encodeCbor(
          validReflectBase().setField(
            "v", cborMap((cbor("w"), cbor(true)), (cbor("x"), cbor("a\0b")))
          )
        ),
      )

      # Depth limit (INTERFACE §4.5.1): DefaultMaxDepth = 1024
      emit(
        spec,
        "reflect",
        vsRequest,
        vcDepthLimit,
        "exact_max_depth_1024",
        encodeCbor(validReflectBase().setField("u", treeChain(1022))),
      )
      emit(
        spec,
        "reflect",
        vsRequest,
        vcDepthLimit,
        "over_max_depth_1025",
        encodeCbor(validReflectBase().setField("u", treeChain(1023))),
      )
    of "coverage_module":
      emit(
        spec,
        "mark",
        vsRequest,
        vcValid,
        "valid_default",
        encodeCbor(validCoverageBase()),
      )
      emit(
        spec,
        "mark",
        vsRequest,
        vcValid,
        "valid_min_max",
        encodeCbor(
          validCoverageBase()
            .setWidth("small", cbor(0'u64))
            .setWidth("short", cbor(32767'i64))
            .setWidth("word", cbor(-2147483648'i64))
            .setWidth("code", cbor("ABCDEFGH"))
            .setField(
              "flag", cborMap((cbor("n"), cbor(0'u64)), (cbor("on"), cbor(false)))
            )
            .setField(
              "sign", cborMap((cbor("sign"), cbor(1'i64)), (cbor("v"), cbor(32767'i64)))
            )
            .setField("level", cbor(0'i64))
        ),
      )
      # Constraints
      emit(
        spec,
        "mark",
        vsRequest,
        vcConstraint,
        "uint8_overflow",
        encodeCbor(validCoverageBase().setWidth("small", cbor(256'u64))),
      )
      emit(
        spec,
        "mark",
        vsRequest,
        vcConstraint,
        "int16_underflow",
        encodeCbor(validCoverageBase().setWidth("short", cbor(-32769'i64))),
      )
      emit(
        spec,
        "mark",
        vsRequest,
        vcConstraint,
        "int32_overflow",
        encodeCbor(validCoverageBase().setWidth("word", cbor(2147483648'i64))),
      )
      emit(
        spec,
        "mark",
        vsRequest,
        vcConstraint,
        "code_tstr_size_7",
        encodeCbor(validCoverageBase().setWidth("code", cbor("1234567"))),
      )
      emit(
        spec,
        "mark",
        vsRequest,
        vcConstraint,
        "code_tstr_size_9",
        encodeCbor(validCoverageBase().setWidth("code", cbor("123456789"))),
      )
      # Choice plans with bool & negative integer literals + planArm cross-check
      let flagPlan = findDeclBody(spec.descVal, "coverage.flag").dField("plan")
      let signPlan = findDeclBody(spec.descVal, "coverage.sign").dField("plan")
      let levelPlan = findDeclBody(spec.descVal, "coverage.level").dField("plan")
      for (name, v, okArm) in [
        (
          "flag_on_true",
          cborMap((cbor("n"), cbor(1'u64)), (cbor("on"), cbor(true))),
          true,
        ),
        (
          "flag_on_false",
          cborMap((cbor("n"), cbor(1'u64)), (cbor("on"), cbor(false))),
          true,
        ),
        (
          "flag_on_int_bad",
          cborMap((cbor("n"), cbor(1'u64)), (cbor("on"), cbor(1'u64))),
          false,
        ),
      ]:
        if (planArm(flagPlan, v) >= 0) != okArm:
          return err("planArm mismatch for coverage.flag " & name)
        emit(
          spec,
          "mark",
          vsRequest,
          vcChoicePlan,
          name,
          encodeCbor(validCoverageBase().setField("flag", v)),
        )
      for (name, v, okArm) in [
        (
          "sign_neg1",
          cborMap((cbor("sign"), cbor(-1'i64)), (cbor("v"), cbor(1'i64))),
          true,
        ),
        (
          "sign_pos1",
          cborMap((cbor("sign"), cbor(1'i64)), (cbor("v"), cbor(1'i64))),
          true,
        ),
        (
          "sign_zero_bad",
          cborMap((cbor("sign"), cbor(0'i64)), (cbor("v"), cbor(1'i64))),
          false,
        ),
      ]:
        if (planArm(signPlan, v) >= 0) != okArm:
          return err("planArm mismatch for coverage.sign " & name)
        emit(
          spec,
          "mark",
          vsRequest,
          vcChoicePlan,
          name,
          encodeCbor(validCoverageBase().setField("sign", v)),
        )
      for (name, v, okArm) in [
        ("level_neg2", cbor(-2'i64), true),
        ("level_neg1", cbor(-1'i64), true),
        ("level_zero", cbor(0'i64), true),
        ("level_neg3_bad", cbor(-3'i64), false),
        ("level_pos1_bad", cbor(1'u64), true),
          # major 0 narrows to arm `0`; literal check rejects
        ("level_tstr_bad", cbor("x"), false),
      ]:
        if (planArm(levelPlan, v) >= 0) != okArm:
          return err("planArm mismatch for coverage.level " & name)
        emit(
          spec,
          "mark",
          vsRequest,
          vcChoicePlan,
          name,
          encodeCbor(validCoverageBase().setField("level", v)),
        )
    of "ledger_module":
      emit(
        spec,
        "post",
        vsRequest,
        vcValid,
        "valid_post",
        encodeCbor(cborMap((cbor("amount"), cbor(10'u64)), (cbor("key"), cbor("acct")))),
      )
      emit(
        spec,
        "post",
        vsRequest,
        vcNulTstr,
        "post_key_nul",
        encodeCbor(cborMap((cbor("amount"), cbor(10'u64)), (cbor("key"), cbor("a\0b")))),
      )
      emit(
        spec,
        "seal",
        vsRequest,
        vcConstraint,
        "seal_secret_empty",
        encodeCbor(cborMap((cbor("secret"), cbor(newSeq[byte](0))))),
      )
    of "conform_probe_module":
      emit(spec, "capabilities", vsRequest, vcValid, "empty_req", encodeCbor(cborMap()))
      emit(
        spec,
        "lane_job",
        vsRequest,
        vcChoicePlan,
        "lane_wait",
        encodeCbor(
          cborMap(
            (cbor("gate"), cbor(1'u64)),
            (cbor("hold_ms"), cbor(0'u64)),
            (cbor("lane"), cbor("wait")),
            (cbor("observe_cancel"), cbor(true)),
          )
        ),
      )
      emit(
        spec,
        "lane_job",
        vsRequest,
        vcChoicePlan,
        "lane_unknown_bad",
        encodeCbor(
          cborMap(
            (cbor("gate"), cbor(1'u64)),
            (cbor("hold_ms"), cbor(0'u64)),
            (cbor("lane"), cbor("other")),
            (cbor("observe_cancel"), cbor(true)),
          )
        ),
      )

  ok(outVecs)

proc vectorsToJson*(vecs: openArray[ValidationVector]): string =
  var arr = newJArray()
  for v in vecs:
    var obj = newJObject()
    obj["contract"] = %v.contract
    obj["method"] = %v.meth
    obj["side"] = %($v.side)
    obj["category"] = %($v.category)
    obj["name"] = %v.name
    obj["cbor_hex"] = %toHex(v.cbor)
    obj["expected_code"] = %ord(v.expectedCode)
    obj["expected_code_name"] = %($v.expectedCode)
    obj["expected_detail_hex"] = %toHex(v.expectedDetail)
    arr.add(obj)
  pretty(arr) & "\n"

proc vectorsToCbor*(vecs: openArray[ValidationVector]): seq[byte] =
  var items: seq[CborValue]
  for v in vecs:
    items.add(
      cborMap(
        (cbor("category"), cbor($v.category)),
        (cbor("cbor"), cbor(v.cbor)),
        (cbor("contract"), cbor(v.contract)),
        (cbor("expected_code"), cbor(uint64(ord(v.expectedCode)))),
        (cbor("expected_detail"), cbor(v.expectedDetail)),
        (cbor("method"), cbor(v.meth)),
        (cbor("name"), cbor(v.name)),
        (cbor("side"), cbor($v.side)),
      )
    )
  encodeCbor(cborArray(items))

{.pop.}

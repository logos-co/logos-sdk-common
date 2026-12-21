## SDK-1 (I180; DECISIONS G600, G601): the binding description `lcn-common
## describe` writes, and the language-neutral checks that prove it complete
## where it is made (stepSDK plan §2.2; Nim-kit emitter round-trip checks live
## in `logos-sdk-nim/tests/test_describe_roundtrip.nim`):
## - the contract header printed again from a description alone is
##   `lcn-common types`' header, byte for byte;
## - the writer serializes the model read back from a description alone;
## - the committed descriptions, C headers, canonical export lists, and storage
##   fetch root are current (`tools/regen_common.nim`);
## - the checks of Fable's format review (DECISIONS G601): two readers written
##   against description.cddl alone (support/descreaders.nim), a plan reader
##   and a role reader; the encoding order each map carries; the common
##   description's layout against logos_types.h; a description read only when
##   it is what this SDK writes; `lcn-common describe --check`; and the
##   coverage fixture.

import std/[algorithm, os, osproc, sequtils, strutils, tables]
import unittest2
import results
import logos_sdk_common/[cbor, hash, pins]
import logos_sdk_common/commitment
import logos_sdk_common/iface/[accept, cmap, outcome, provider]
import logos_sdk_common/codegen/[describe, describeh, exports]
import logos_sdk_common/testing/[badnames, hosttools]
import ./support/[descreaders, genfixtures_common]
from logos_sdk_common/codegen/common_types import nil

func field(v: CborValue, key: string): CborValue =
  v.lookup(key).get(nil)

func text(v: CborValue, key: string): string =
  let x = v.field(key)
  if x.isNil or x.kind != ckText: "" else: x.text

func bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s:
    result[i] = byte(c)

func list(v: CborValue, key: string): seq[CborValue] =
  let x = v.field(key)
  if x.isNil:
    @[]
  else:
    x.items

proc put(v: CborValue, key: string, x: CborValue) =
  for e in v.entries.mitems:
    if e.key.kind == ckText and e.key.text == key:
      e.value = x
      return
  raiseAssert "no field " & key

proc readBack(d: Described): Result[(Described, CborValue, seq[byte]), string] =
  let bytes = ?describe(d)
  let (back, v) = ?readDescription(bytes)
  ok((back, v, bytes))

proc sameContracts(a, b: seq[Contract]): bool =
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if a[i].source != b[i].source or a[i].root != b[i].root or
        schemaRoot(b[i].model) != a[i].root or a[i].model.modelId != b[i].model.modelId or
        a[i].model.namespace != b[i].model.namespace or
        a[i].model.role != b[i].model.role or
        a[i].model.moduleName != b[i].model.moduleName or
        a[i].model.implemented != b[i].model.implemented:
      return false
  true

func step(n: CborValue, s: CborValue): CborValue =
  ## The node one COMMITMENT §9.2 path segment below `n`, or nil.
  if n.isNil:
    return nil
  case s.text("segment")
  of "field":
    for f in n.list("fields"):
      if f.text("name") == s.text("field"):
        return f.field("node")
    nil
  of "list-element":
    n.field("element")
  of "tuple-position", "choice-arm":
    let xs = n.list(if s.text("segment") == "tuple-position": "items" else: "arms")
    let i = int(s.field("index").uint)
    if i < xs.len:
      xs[i]
    else:
      nil
  else:
    nil

func walk(n: CborValue, path: seq[CborValue]): CborValue =
  result = n
  for s in path:
    result = result.step(s)

func body(v: CborValue, doc: int, name: string): CborValue =
  for d in v.list("documents")[doc].list("declarations"):
    if d.text("name") == name:
      return d.field("body")
  nil

proc named(file: string): DescriptionFixture =
  for f in descriptionFixtures:
    if f.file == file:
      return f
  raiseAssert "no description fixture " & file

proc withSource(f: DescriptionFixture, was, now: string): seq[byte] =
  ## The description of `f` with `was` in its primary document's source made
  ## `now`, and nothing else changed.
  let v = decodeCbor(describe(f.described.get).get).get
  let doc = v.list("documents")[0]
  let source = doc.text("source")
  doAssert was in source, f.file & " has no " & was
  doc.put("source", cbor(source.replace(was, now)))
  encodeCbor(v)

suite "describe: the format (DECISIONS G601)":
  test "description.cddl is a supporting schema this library accepts":
    let set = acceptContractSet(DescriptionDocument)
    check set.isOk
    check set.get.primary.model.role == srSupporting
    check set.get.primary.model.namespace == "lcn.description"
    check DescriptionRoot.startsWith("lcn.description.")

  test "the format's own description reads every committed description":
    # [IMPL] (planning for R2 and C2, 2026-11-26; G602) A renderer's reader
    # bootstrap: the model rebuilt from lcn_NS_description.lcnbd alone, without
    # parsing description.cddl, checks each description as a value of the format.
    let bytes = bytesOf(readFile(named("lcn_NS_description.lcnbd").fixturePath))
    let (d, _) = readDescription(bytes).get
    check d.primary.get.source == DescriptionDocument
    check d.primary.get.model.role == srSupporting
    check d.primary.get.root == acceptContractSet(DescriptionDocument).get.primary.root
    let set = d.contractSet.get
    let root = set.primary.model.find(DescriptionRoot)
    require root.isSome
    let format = planned(schemaSetFor(set.primary.model, set.context))
    for f in descriptionFixtures:
      checkpoint f.file
      let v = decodeCbor(bytesOf(readFile(f.fixturePath))).get
      check format.validatePath(0, root.get.body, v).isOk

  test "the committed descriptions, headers, export lists, and storage-fetch root are current":
    for f in descriptionFixtures:
      checkpoint f.fixturePath
      check f.generated.get == readFile(f.fixturePath)
    for f in headerFixtures:
      checkpoint f.fixturePath
      check f.generated.get == readFile(f.fixturePath)
    for f in commonExportFixtures:
      let path = f.fixturePath(descriptionFixtures)
      checkpoint path
      check f.generated(descriptionFixtures).get == readFile(path)
    check generatedStorageFetchRoot().get == readFile(storageFetchRootPath)

  test "every committed description is what describe writes for the sources it carries":
    for f in descriptionFixtures:
      checkpoint f.fixturePath
      let r = recheckDescription(bytesOf(readFile(f.fixturePath)))
      if r.isErr:
        checkpoint r.error
      check r.isOk

  test "every committed description reads back and writes itself again":
    for f in descriptionFixtures:
      checkpoint f.fixturePath
      let bytes = bytesOf(readFile(f.fixturePath))
      let r = readDescription(bytes)
      check r.isOk
      if r.isOk:
        check describe(r.get[0]).get == bytes

suite "describe: the headers from the description alone (stepSDK §2.2)":
  test "<stem>_types.h printed from a description is lcn-common types' header":
    for f in descriptionFixtures:
      if f.common:
        continue
      checkpoint f.file
      let d = f.described.get
      let (_, v, _) = d.readBack.get
      check renderTypesHeader(v).get == contractHeader(d.cSchemaSet).get

  test "the committed headers, printed from the description":
    for f in headerFixtures:
      if f.primary.len == 0 or f.calls:
        continue
      checkpoint f.header
      let set = acceptContractSet(
        readFile(f.primary),
        f.interfaces.mapIt(readFile(it)),
        f.supporting.mapIt(readFile(it)),
      ).get
      let (_, v, _) = described(set).readBack.get
      check renderTypesHeader(v).get == readFile(f.fixturePath)

  test "every C struct and member names the schema node it stands for":
    for f in descriptionFixtures:
      checkpoint f.file
      let (_, v, _) = f.described.get.readBack.get
      let c = v.field("c")
      for def in c.list("defs"):
        if def.text("def") == "alias":
          continue
        let key = def.text("key")
        let owner = key.split('#')[0]
        let doc = int(def.field("doc").uint)
        checkpoint key
        let node = v.body(doc, owner).walk(def.list("path"))
        check not node.isNil
        if node.isNil:
          continue
        if def.text("def") == "choice":
          check node.text("node") == "choice"
        if '#' notin key:
          check def.list("path").len == 0
        for m in def.list("members"):
          checkpoint m.text("name")
          check not node.walk(m.list("path")).isNil
      for h in c.list("halves"):
        let doc = int(h.field("doc").uint)
        let node = v.body(doc, h.text("name"))
        checkpoint h.text("name")
        check not node.isNil
        for m in h.list("members"):
          checkpoint m.text("name")
          check not node.walk(m.list("path")).isNil

suite "describe: the writer reads the emitters' model (stepSDK §2.2)":
  test "a description read back is the model it was written from":
    for f in descriptionFixtures:
      checkpoint f.file
      let d = f.described.get
      let (back, _, _) = d.readBack.get
      check back.system == d.system
      check back.common == d.common
      check back.module == d.module
      check sameContracts(d.documents, back.documents)
      check sameContracts(d.interfaces, back.interfaces)
      check sameContracts(d.supporting, back.supporting)
      check sameContracts(d.extends, back.extends)
      check back.primary.isSome == d.primary.isSome
      check back.configuration.isSome == d.configuration.isSome
      if d.configuration.isSome and back.configuration.isSome:
        let (a, b) = (d.configuration.get, back.configuration.get)
        check a.root == b.root
        check a.live == b.live
        check sameContracts(@[a.set.primary], @[b.set.primary])

  test "the binding's exports are bindingSymbols, in order, the deferred surface apart":
    # The description derives them via `describe.exportsOf`; `exports.bindingSymbols`
    # (G341) is the canonical language-neutral reference.
    var checked = 0
    for f in descriptionFixtures:
      if f.common:
        continue
      let d = f.described.get
      if d.module.isNone:
        continue
      inc checked
      checkpoint f.file
      let (_, v, _) = d.readBack.get
      let b = v.field("binding")
      let live = d.configuration.isSome and d.configuration.get.live
      let syms = bindingSymbols(d.binding.get, live = live).get
      let exports = b.list("exports")
      check exports.mapIt(it.text("name")) == syms
      for s in exports:
        let (kind, name) = (s.text("kind"), s.text("name"))
        checkpoint kind & " " & name
        if kind == "call":
          check "_CALL_" in name
        else:
          check name.endsWith("_MODULE_" & kind)
    check checked > 0

  test "a provider's call-surface descriptor is the canonical one":
    for f in descriptionFixtures:
      if f.common:
        continue
      let d = f.described.get
      if d.module.isNone:
        continue
      checkpoint f.file
      let (_, v, _) = d.readBack.get
      let b = d.binding.get
      if b.isProvider:
        check v.field("binding").field("call_surface").bytes ==
          callSurfaceDescriptor(b).get
      else:
        check v.field("binding").field("call_surface").isNil

  test "the common description's status enum names the common error codes":
    # The fourth test of this form (F7; R2's request through planning): what
    # names `logos.error_code`'s arms, the listing's enumerators and their bare
    # names, is what ErrorCode holds, in value order.
    let (_, v, _) = commonDescribed().readBack.get
    let defs = v.field("c").list("defs")
    let enums = defs.filterIt(it.text("def") == "enum")
    require enums.len == 1
    check defs[0].text("def") == "enum"
    let e = enums[0]
    check e.text("key") == "logos.error_code"
    check e.text("type_name") == "logos_error_code_t"
    let cases = e.list("cases")
    check cases.len == ErrorCode.high.ord + 1
    for code in ErrorCode:
      checkpoint $code
      if code.ord < cases.len:
        let c = cases[code.ord]
        check c.text("name") == code.cName
        check c.text("label") == $code
        check c.field("value").uint == uint64(code.ord)

  test "every def's and half's local_stem is consistent with the header writer":
    # F8 (C2's request through planning; Fable's §13): the type name built
    # again from `local_stem` is the header writer's.
    var owners: StemOwners
    for f in descriptionFixtures:
      checkpoint f.file
      let (_, v, _) = f.described.get.readBack.get
      let found = stemFindings(v, owners)
      for x in found:
        checkpoint x
      check found.len == 0
    check owners.byDef > 0
    check owners.byHalf > 0

  test "every derived choice's labels are the ones cmap's functions give":
    # F9, Fable's check 1: `armLabels`, which labels the common choices, gives
    # every other choice the labels its C names already carry.
    func segmentOf(x: CborValue): PathSegment =
      case x.text("segment")
      of "field":
        PathSegment(kind: psField, field: x.text("field"))
      of "list-element":
        PathSegment(kind: psListElement)
      of "tuple-position":
        PathSegment(kind: psTuplePosition, index: x.field("index").uint)
      else:
        PathSegment(kind: psChoiceArm, index: x.field("index").uint)

    var (held, symbolic) = (0, 0)
    for f in descriptionFixtures:
      let d = f.described.get
      let (_, v, _) = d.readBack.get
      let docs = d.documents
      for def in v.field("c").list("defs"):
        let i = int(def.field("doc").uint)
        if def.text("def") != "choice" or docs[i].model.role == srCommon:
          continue
        let key = def.text("key")
        checkpoint f.file & " " & key
        let owner = docs[i].model.find(key.split('#')[0]).get
        let node = owner.nodeAt(def.list("path").mapIt(segmentOf(it))).get
        let (sym, words) = armLabels(docs, i, node).get
        for c in def.list("cases"):
          check c.text("label") == words[int(c.field("arm").uint)]
        inc held
        if sym:
          inc symbolic
    check held > 0
    check symbolic > 0
    check symbolic < held

  test "the common choices' words are the Nim kit's kind names, arm by arm":
    # F9, Fable's check 2: by name, through the kit's own decoding of a value of
    # each arm, never by position (the kit's enum lists the words sorted, so its
    # ordinals are not the listing's values). Condition 3: `value` and `arm`
    # stay the listing's canonical index.
    proc kitKind(key: string, x: CborValue): string =
      case key
      of "logos.invalid_params_reason":
        $common_types.fromChecked(common_types.InvalidParamsReason, x).kind
      of "logos.invalid_params_path_segment":
        $common_types.fromChecked(common_types.InvalidParamsPathSegment, x).kind
      else:
        ""

    func sample(a: SchemaNode): CborValue =
      if a.kind == snLiteral and a.literal.kind == skTstr:
        cbor(a.literal.text)
      elif a.kind == snPrimitive and a.scalar == skTstr:
        cbor("x")
      elif a.kind == snPrimitive and a.scalar == skUint64:
        cbor(7'u64)
      else:
        nil

    let d = commonDescribed()
    let (_, v, _) = d.readBack.get
    let model = d.primary.get.model
    var worded: seq[string]
    for def in v.field("c").list("defs"):
      if def.text("def") != "choice":
        continue
      let key = def.text("key")
      checkpoint key
      let arms = model.find(key).get.body.arms
      for c in def.list("cases"):
        let arm = int(c.field("arm").uint)
        checkpoint c.text("name")
        check c.field("value").uint == uint64(arm)
        check c.text("name").endsWith("_ARM_" & $arm)
        let x = sample(arms[arm])
        require not x.isNil
        check kitKind(key, x) == c.text("label")
      worded.add(key)
    check worded.sorted ==
      @["logos.invalid_params_path_segment", "logos.invalid_params_reason"]

  test "[IFC-0985] the common description's named defs are IF §2.1's fixed common names":
    # F7, Fable's condition 3: the common description declares in C exactly
    # the pinned common schema's type declarations, each under its predefined
    # `logos_types.h` name. The method's request and response have none
    # [SPEC INTERFACE §2.1]. Read from the pinned registry and listing.
    let (_, v, _) = commonDescribed().readBack.get
    var named: seq[string]
    for d in v.field("c").list("defs"):
      let key = d.text("key")
      if '#' notin key:
        named.add(key)
        checkpoint key
        let local = key.split('.')[^1]
        check d.text("type_name") == "logos_" & local & "_t"
        check ("} " & d.text("type_name") & ";") in LogosTypesFixed or
          ("typedef " & d.text("aliased") & " " & d.text("type_name") & ";") in
          LogosTypesFixed
    var types: seq[string]
    for (name, declaration, _) in CommonRegistry:
      if declaration == "type":
        types.add(name)
    check types.len == 7 # the table's seven rows (incl. logos.value_commitment)
    check named.deduplicate.len == named.len
    check named.sorted == types.sorted

  test "a def of a kind the format does not name is refused, not printed":
    # F7, Fable's condition 2.
    let (_, v, _) = commonDescribed().readBack.get
    check layoutDeclarations(v).isOk
    v.field("c").list("defs")[0].put("def", cbor("union"))
    let r = layoutDeclarations(v)
    check r.isErr
    if r.isErr:
      check "union" in r.error
    for f in descriptionFixtures:
      let (_, w, _) = f.described.get.readBack.get
      let defs = w.field("c").list("defs")
      if defs.len > 0 and renderTypesHeader(w).isOk:
        for d in defs:
          d.put("def", cbor("union"))
        checkpoint f.file
        check renderTypesHeader(w).isErr
        break

suite "describe: round trip of canonical headers and export lists":
  test "every canonical export list, from the model read back alone":
    for f in commonExportFixtures:
      let path = f.fixturePath(descriptionFixtures)
      checkpoint path
      let df = named(f.description)
      let (back, _, _) = df.described.get.readBack.get
      let b = back.binding.get
      let live = back.configuration.isSome and back.configuration.get.live
      let name = bindingExportListName(b, f.kind)
      check exportList(name, bindingSymbols(b, live = live).get, f.kind) ==
        f.generated(descriptionFixtures).get

  test "every committed header, from the model read back alone":
    for f in headerFixtures:
      if f.primary.len == 0:
        continue
      checkpoint f.header
      let set = acceptContractSet(
        readFile(f.primary),
        f.interfaces.mapIt(readFile(it)),
        f.supporting.mapIt(readFile(it)),
      ).get
      let (back, _, _) = described(set).readBack.get
      let s = back.contractSet.get
      if f.calls:
        check callsHeader(s.cSchemaSet).get == f.generated.get
      else:
        check contractHeader(s.cSchemaSet).get == f.generated.get

  test "a description of a description is the same description":
    for f in descriptionFixtures:
      checkpoint f.file
      let d = f.described.get
      let (back, _, bytes) = d.readBack.get
      check describe(back).get == bytes

# The plan reader's values: built from the model, the smallest and the largest
# each bound allows as testing/schemasuite.nim builds them, and values off
# every arm. The library's `select` is the reference.

type Sampler = object
  byName: Table[(int, string), SchemaNode]
  bySubtree: Table[Digest, (int, SchemaNode)]

proc add(s: var Sampler, doc: int, m: SchemaModel) =
  for decl in m.declarations:
    if decl.kind != dkMethod:
      s.byName[(doc, decl.name)] = decl.body
      s.bySubtree[declarationRoot(m, decl)] = (doc, decl.body)

func literalValue(s: ScalarData): CborValue =
  case s.kind
  of skBool:
    cbor(s.boolean)
  of skUint8 .. skUint64:
    cbor(s.unsigned)
  of skInt8 .. skInt64:
    cbor(s.signed)
  of skTstr:
    cbor(s.text)
  of skBstr:
    cbor(s.bytes)

func highOf(k: ScalarKind): uint64 =
  case k
  of skUint8:
    uint64(high(uint8))
  of skUint16:
    uint64(high(uint16))
  of skUint32:
    uint64(high(uint32))
  else:
    high(uint64)

func lowOf(k: ScalarKind): int64 =
  case k
  of skInt8:
    int64(low(int8))
  of skInt16:
    int64(low(int16))
  of skInt32:
    int64(low(int32))
  else:
    low(int64)

proc sample(s: Sampler, doc: int, n: SchemaNode, large: bool, depth = 0): CborValue =
  ## A value of `n` (in document `doc`), or nil past the depth a recursive
  ## type reaches.
  if depth > 12:
    return nil
  case n.kind
  of snLocalRef:
    if (doc, n.target) notin s.byName:
      return nil
    return s.sample(doc, s.byName.getOrDefault((doc, n.target)), large, depth + 1)
  of snImportedRef:
    if n.imported.subtree notin s.bySubtree:
      return nil
    let (d, b) = s.bySubtree.getOrDefault(n.imported.subtree)
    return s.sample(d, b, large, depth + 1)
  of snPrimitive:
    let (lo, hi) = n.size.get((0'u64, 16'u64))
    let size = int(if large and hi <= 64: hi else: lo)
    case n.scalar
    of skBool:
      return cbor(large)
    of skUint8 .. skUint64:
      return cbor(
        if large:
          highOf(n.scalar)
        else:
          0'u64
      )
    of skInt8 .. skInt64:
      return cbor(
        if large:
          lowOf(n.scalar)
        else:
          0'i64
      )
    of skTstr:
      return cbor("a".repeat(size))
    of skBstr:
      return cbor(newSeq[byte](size))
  of snLiteral:
    return literalValue(n.literal)
  of snMap:
    var es: seq[CborEntry]
    for f in n.fields:
      if f.optional and not large:
        continue
      let x = s.sample(doc, f.node, large, depth + 1)
      if x.isNil:
        if f.optional:
          continue
        return nil
      es.add((cbor(f.name), x))
    return cborMap(es)
  of snList:
    if large:
      let x = s.sample(doc, n.element, large, depth + 1)
      if not x.isNil:
        return cborArray(x)
    return cborArray()
  of snTuple:
    var xs: seq[CborValue]
    for item in n.items:
      let x = s.sample(doc, item, large, depth + 1)
      if x.isNil:
        return nil
      xs.add(x)
    return cborArray(xs)
  of snChoice:
    var order = toSeq(0 ..< n.arms.len)
    if large:
      order.reverse()
    for i in order:
      let x = s.sample(doc, n.arms[i], large, depth + 1)
      if not x.isNil:
        return x
    return nil

proc offValues(): seq[CborValue] =
  @[
    cbor(true),
    cbor(false),
    cbor(0'u64),
    cbor(1'u64),
    cbor(-1'i64),
    cbor(-3'i64),
    cbor(""),
    cbor("zz-off"),
    cbor(newSeq[byte]()),
    cborArray(),
    cborArray(cbor(0'u64)),
    cborArray(cbor(0'u64), cbor(0'u64), cbor(0'u64)),
    cborMap(),
    cborNull(),
    cborTag(1'u64, cbor(0'u64)),
  ]

proc variants(x: CborValue): seq[CborValue] =
  ## `x` with one map field taken out or made another value, or an array one
  ## item longer or shorter.
  case x.kind
  of ckMap:
    for j in 0 ..< x.entries.len:
      var less = x.entries
      less.delete(j)
      result.add(cborMap(less))
      for other in [cbor("zz-off"), cborArray(), cbor(true), cbor(-1'i64)]:
        var es = x.entries
        es[j].value = other
        result.add(cborMap(es))
  of ckArray:
    result.add(cborArray(x.items & cbor(0'u64)))
    if x.items.len > 0:
      result.add(cborArray(x.items[0 ..^ 2]))
  else:
    discard

type PlanTally = object
  choices, probes, none: int

proc planFindings(
    s: Sampler, set: SchemaSet, doc: int, n: SchemaNode, dn: CborValue, t: var PlanTally
): seq[string] =
  ## Every choice below `n`, whose description node is `dn`: the reader's arm
  ## is the library's for every value, and each arm's own values reach it.
  if dn.isNil:
    return @["a node with no description node"]
  case n.kind
  of snMap:
    let fs = dn.list("fields")
    for i, f in n.fields:
      result.add(s.planFindings(set, doc, f.node, fs[i].field("node"), t))
  of snList:
    result.add(s.planFindings(set, doc, n.element, dn.field("element"), t))
  of snTuple:
    let xs = dn.list("items")
    for i, item in n.items:
      result.add(s.planFindings(set, doc, item, xs[i], t))
  of snChoice:
    inc t.choices
    let plan = set.selectionPlan(0, n)
    if plan.isNone:
      return @["a choice the library has no plan for"]
    let written = dn.field("plan")
    var probes: seq[(int, CborValue)]
    for i, a in n.arms:
      for large in [false, true]:
        let x = s.sample(doc, a, large)
        if not x.isNil:
          probes.add((i, x))
    for k in 0 ..< probes.len:
      for y in probes[k][1].variants:
        probes.add((-1, y))
    for x in offValues():
      probes.add((-1, x))
    for (want, x) in probes:
      inc t.probes
      let library = plan.get.select(x).get(-1)
      let reader = planArm(written, x)
      if library < 0:
        inc t.none
      if reader != library:
        result.add(
          "the reader reaches arm " & $reader & " and the library " & $library & " for " &
            x.toDiag
        )
      elif want >= 0 and library != want:
        result.add(
          "a value of arm " & $want & " reaches arm " & $library & ": " & x.toDiag
        )
    let arms = dn.list("arms")
    for i, a in n.arms:
      result.add(s.planFindings(set, doc, a, arms[i], t))
  else:
    discard

func nodesOf(v: CborValue): seq[CborValue] =
  ## Every schema node of the description `v`, its configuration's included.
  var docs = v.list("documents")
  if not v.field("configuration").isNil:
    docs.add(v.field("configuration").field("document"))
  var stack: seq[CborValue]
  for doc in docs:
    for d in doc.list("declarations"):
      if not d.field("body").isNil:
        stack.add(d.field("body"))
  while stack.len > 0:
    let n = stack.pop()
    result.add(n)
    if not n.field("element").isNil:
      stack.add(n.field("element"))
    for f in n.list("fields"):
      stack.add(f.field("node"))
    stack.add(n.list("items"))
    stack.add(n.list("arms"))

func planLiterals(p: CborValue, kinds: var seq[string]) =
  ## The `cbor` kind of every literal the plan `p` compares with.
  for b in p.list("branches"):
    let o = b.field("outcome")
    if o.text("outcome") == "literal":
      kinds.add(o.field("literal").text("cbor"))
    if not b.field("next").isNil:
      planLiterals(b.field("next"), kinds)

proc planCheck(back: Described, v: CborValue, t: var PlanTally): seq[string] =
  ## `planFindings` for every declaration of the description `v`, which
  ## describes `back`, its configuration's included.
  var s: Sampler
  let docs = back.documents
  for i, c in docs:
    s.add(i, c.model)
  let ctx = pinnedContext()
  var models = docs.mapIt(it.model)
  var written = v.list("documents")
  var sets: seq[SchemaSet]
  let depCtx =
    if back.common:
      ctx
    else:
      dependencyContext(back.supporting, back.interfaces)
  for c in docs:
    sets.add(schemaSetFor(c.model, depCtx))
  if back.configuration.isSome:
    let m = back.configuration.get.set.primary.model
    s.add(models.len, m)
    models.add(m)
    written.add(v.field("configuration").field("document"))
    sets.add(schemaSetFor(m, ctx))
  s.add(models.len, ctx.commonModel)
  for i, m in models:
    let decls = written[i].list("declarations")
    for j, decl in m.declarations:
      if decl.kind != dkMethod:
        for x in s.planFindings(sets[i], i, decl.body, decls[j].field("body"), t):
          result.add(decl.name & ": " & x)

suite "describe: the plan reader (Fable's review §3.3)":
  test "every choice's plan reaches the arm the library selects, and none where it refuses":
    var t: PlanTally
    for f in descriptionFixtures:
      checkpoint f.file
      let (back, v, _) = f.described.get.readBack.get
      let found = planCheck(back, v, t)
      for x in found:
        checkpoint x
      check found.len == 0
    checkpoint $t
    check t.choices > 0
    check t.none > 0
    check t.probes > t.none

  test "a plan that leads to another arm is found":
    let (back, v, _) = named("coverage_module.lcnbd").described.get.readBack.get
    var changed = 0
    for n in nodesOf(v):
      if n.text("node") != "choice":
        continue
      var p = n.field("plan")
      while p.text("plan") == "test":
        var next: CborValue = nil
        for b in p.list("branches"):
          if not b.field("next").isNil:
            next = b.field("next")
            break
        p = next
      let arms = n.list("arms").len
      if arms > 1:
        p.put("arm", cbor(uint64((int(p.field("arm").uint) + 1) mod arms)))
        inc changed
    check changed > 0
    var t: PlanTally
    check planCheck(back, v, t).len >= changed

  test "[IMPL-DECISION G1073] a plan deeper than a reader decodes is refused, naming the choice (Fable's review of G1073, §5)":
    # Arms `{ f000: uint8 } / { f001: uint8 } / ...`: each plan level drops
    # one arm and nests three arrays and maps, so some 340 arms reach the
    # reader's 1,024 with a few hundred plan nodes.
    func chain(n: int): string =
      result =
        "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
      for i in 0 ..< n:
        result.add(if i == 0: "  {" else: "  / {")
        result.add(" f" & intToStr(i, 3) & ": uint8 }\n")

    var last = -1
    for n in 330 .. 350:
      let set = acceptContractSet(chain(n))
      require set.isOk
      let d = described(set.get).describe
      if d.isErr:
        checkpoint d.error
        check d.error.startsWith(
          "the choice at demo.go_request []: its selection plan nests "
        )
        check (
          "arrays and maps deep in the description, past the 1024 a description " &
          "reader decodes (DECISIONS G1073)"
        ) in d.error
        check "The contract is valid" in d.error
        break
      last = n
    check last > 330 and last < 350
    # The last one written reads back, and nests exactly as deep as a reader
    # decodes: the refusal is not early.
    let bytes = described(acceptContractSet(chain(last)).get).describe.get
    check readDescription(bytes).isOk
    var opts = defaultDecodeOptions()
    opts.maxDepth = DefaultMaxDepth - 2
    check decodeCbor(bytes, opts).isErr
    echo "  the deepest plan written: ", last, " arms"

suite "describe: the role reader (Fable's review §3.3)":
  test "every C member's role, raw name and path agree with its schema node":
    var read = 0
    for f in descriptionFixtures:
      checkpoint f.file
      let (_, v, _) = f.described.get.readBack.get
      let found = roleFindings(v)
      for x in found:
        checkpoint x
      check found.len == 0
      read += membersRead(v)
    check read > 0

  test "a role the node does not have is found":
    var changed = 0
    for f in descriptionFixtures:
      let (_, v, _) = f.described.get.readBack.get
      var here = 0
      for d in v.field("c").list("defs") & v.field("c").list("halves"):
        for m in d.list("members"):
          if m.text("role") in ["bytes", "list", "presence", "array", "empty"]:
            m.put("role", cbor("value"))
            inc here
      checkpoint f.file
      check roleFindings(v).len >= here
      changed += here
    check changed > 0

  test "a choice with no def, and a status enum case off its arm, are found":
    # F7: every choice node's arms are named by a choice or enum def.
    let (_, v, _) = commonDescribed().readBack.get
    let c = v.field("c")
    let defs = c.list("defs")
    let cases = defs[0].list("cases")
    cases[1].put("arm", cbor(2'u64))
    check roleFindings(v).len >= 2 # a value off its literal; an arm selected twice
    c.put("defs", cborArray(defs[1 .. ^1]))
    let found = roleFindings(v)
    check found.anyIt("logos.error_code" in it and "no choice or enum def" in it)

  test "a local_stem off its type name or its owner's, and a half missing, are found":
    # F8, Fable's §13 conditions 2 and 3.
    var tried = 0
    for f in descriptionFixtures:
      let (_, v, _) = f.described.get.readBack.get
      let c = v.field("c")
      let defs = c.list("defs")
      let halves = c.list("halves")
      let named = defs.filterIt('#' notin it.text("key"))
      if halves.len == 0 or named.len == 0:
        continue
      checkpoint f.file
      check stemFindings(v).len == 0
      named[0].put("local_stem", cbor(named[0].text("local_stem") & "X"))
      let one = stemFindings(v)
      check one.anyIt(named[0].text("key") in it and "type name" in it)
      c.put("halves", cborArray(halves[1 .. ^1]))
      let two = stemFindings(v)
      check two.anyIt(halves[0].text("name") in it and "0 named defs and halves" in it)
      inc tried
    check tried > 0

  test "a choice whose labels mix words and indices is found":
    # F9, Fable's check 3: all or nothing per choice.
    var tried = 0
    for f in descriptionFixtures:
      let (_, v, _) = f.described.get.readBack.get
      for def in v.field("c").list("defs"):
        let cases = def.list("cases")
        if def.text("def") != "choice" or cases.len < 2:
          continue
        let was = cases[0].text("label")
        cases[0].put("label", cbor(if was[0] in Digits: "Word" else: "0"))
        checkpoint f.file & " " & def.text("key")
        check roleFindings(v).anyIt(def.text("key") in it and "mix" in it)
        cases[0].put("label", cbor(was))
        inc tried
        break
    check tried > 0

  test "every module symbol is named by its kind":
    for f in descriptionFixtures:
      let (_, v, _) = f.described.get.readBack.get
      for s in v.field("c").list("module_symbols"):
        checkpoint s.text("name")
        check s.text("name").endsWith("_MODULE_" & s.text("kind"))

suite "describe: the encoding order each map carries (F2)":
  test "fields in canonical name order, and order the keys sorted by their encodings":
    var differs = 0
    for f in descriptionFixtures:
      checkpoint f.file
      let (_, v, _) = f.described.get.readBack.get
      for n in nodesOf(v):
        if n.text("node") != "map":
          continue
        let names = n.list("fields").mapIt(it.text("name"))
        checkpoint names.join(" ")
        check names == names.sorted
        # The encoder's own map order is the reference.
        var es: seq[CborEntry]
        for i, name in names:
          es.add((cbor(name), cbor(uint64(i))))
        let encoded = decodeCbor(encodeCbor(cborMap(es))).get
        let order = n.list("order").mapIt(int(it.uint))
        check order == encoded.entries.mapIt(int(it.value.uint))
        if order != toSeq(0 ..< names.len):
          inc differs
    check differs > 0

suite "describe: the common description's C layout (Fable's review §5)":
  test "every declaration of its layout is one logos_types.h makes":
    let v = decodeCbor(describe(commonDescribed()).get).get
    let declarations = layoutDeclarations(v).get
    check declarations.len > 0
    # The listing breaks a long macro with a `\` continuation; joined, its
    # lines are the description's.
    let header = logosTypesHeader().replace("\\\n    ", "")
    for d in declarations:
      checkpoint d
      check d in header

suite "describe: the SDK's own coverage fixture (Fable's review §9)":
  test "it holds what the other descriptions leave unused":
    var fixture = -1
    for i, f in descriptionFixtures:
      if f.file == "coverage_module.lcnbd":
        fixture = i
    require fixture >= 0
    let (_, v, _) = descriptionFixtures[fixture].described.get.readBack.get
    var scalars, literals: seq[string]
    var exactText = false
    for n in nodesOf(v):
      if n.text("node") == "primitive":
        scalars.add(n.text("scalar"))
        let size = n.field("size")
        if n.text("scalar") == "tstr" and not size.isNil and
            size.field("min").uint == size.field("max").uint:
          exactText = true
      if n.text("node") == "choice":
        planLiterals(n.field("plan"), literals)
    for k in ["uint8", "int16", "int32"]:
      checkpoint k
      check k in scalars
    check exactText
    check "bool" in literals
    check "nint" in literals
    var sensitive = false
    for decl in v.list("documents")[0].list("declarations"):
      if decl.text("kind") == "method" and
          decl.field("sensitive_request").getBool.get(false):
        sensitive = true
    check sensitive

suite "describe: what a reader refuses":
  proc tampered(edit: proc(v: CborValue)): Result[(Described, CborValue), string] =
    let d = descriptionFixtures[4].described.get # sensor_module: three documents
    let v = decodeCbor(describe(d).get).get
    edit(v)
    readDescription(encodeCbor(v))

  test "another format version, by name":
    let r = tampered(
      proc(v: CborValue) =
        v.put("version", cbor(2'u64))
    )
    check r.isErr
    check "format version 2" in r.error
    check "reads version 1" in r.error

  test "not a description":
    check readDescription(encodeCbor(cbor("x"))).isErr
    check readDescription([0xff'u8]).isErr
    let r = tampered(
      proc(v: CborValue) =
        v.put("format", cbor("another-format"))
    )
    check r.isErr
    check "not a binding description" in r.error

  test "a value the format does not admit":
    let r = tampered(
      proc(v: CborValue) =
        v.put("system", cbor("yes"))
    )
    check r.isErr
    check "is not a " & DescriptionRoot in r.error

  test "a document whose model does not have the root it carries":
    let r = tampered(
      proc(v: CborValue) =
        let doc = v.list("documents")[0]
        var root = doc.field("root").bytes
        root[0] = root[0] xor 1
        doc.put("root", cbor(root))
    )
    check r.isErr
    check "does not have the root it carries" in r.error

  test "a model changed under its root":
    let r = tampered(
      proc(v: CborValue) =
        let doc = v.list("documents")[0]
        doc.put("namespace", cbor("another.ns"))
    )
    check r.isErr
    check "does not have the root it carries" in r.error

  proc references(v: CborValue): seq[CborValue] =
    ## Every imported reference in the documents of `v`.
    var found: seq[CborValue]
    proc visit(n: CborValue) =
      if n.isNil or n.kind != ckMap:
        return
      if n.text("node") == "imported-reference":
        found.add(n)
      for k in ["element", "node"]:
        visit(n.field(k))
      for k in ["fields", "items", "arms"]:
        for x in n.list(k):
          visit(x)

    for doc in v.list("documents"):
      for d in doc.list("declarations"):
        visit(d.field("body"))
    found

  proc retargeted(
      pick: proc(v, r: CborValue): bool
  ): Opt[Result[(Described, CborValue), string]] =
    ## The first fixture with a reference `pick` changes, read back.
    for f in descriptionFixtures:
      if f.common:
        continue
      let v = decodeCbor(describe(f.described.get).get).get
      for r in v.references:
        if pick(v, r):
          return Opt.some(readDescription(encodeCbor(v)))
    Opt.none(Result[(Described, CborValue), string])

  test "a common reference that names another common type":
    # The model and its root stay: a reference's name is the description's.
    let common = decodeCbor(describe(commonDescribed()).get).get
    let names = common.list("documents")[0].list("declarations").mapIt(it.text("name"))
    let r = retargeted(
      proc(v, r: CborValue): bool =
        if r.field("document").kind != ckText:
          return false
        for n in names:
          if n != r.text("target"):
            r.put("target", cbor(n))
            return true
    )
    check r.isSome
    check r.get.isErr
    check "does not have the identity it carries" in r.get.error

  test "a reference that names another declaration of its document":
    let r = retargeted(
      proc(v, r: CborValue): bool =
        if r.field("document").kind != ckUint:
          return false
        let t = v.list("documents")[int(r.field("document").uint)]
        for d in t.list("declarations"):
          if d.text("kind") != "method" and d.text("name") != r.text("target"):
            r.put("target", cbor(d.text("name")))
            return true
    )
    check r.isSome
    check r.get.isErr
    check "does not have the identity it carries" in r.get.error

  test "a reference into another document, or into none":
    for d in [0'u64, 99]:
      let doc = d
      let r = retargeted(
        proc(v, r: CborValue): bool =
          if r.field("document").kind != ckUint or r.field("document").uint == doc:
            return false
          r.put("document", cbor(doc))
          true
      )
      check r.isSome
      check r.get.isErr
      check "in no such document" in r.get.error

  test "a description derived under other pins":
    let r = tampered(
      proc(v: CborValue) =
        v.field("context").put("spec_revision", cbor('0'.repeat(40)))
    )
    check r.isErr
    check "spec_revision" in r.error
    let m = tampered(
      proc(v: CborValue) =
        v.field("context").put("c_mapping_revision", cbor(99'u64))
    )
    check m.isErr
    check "C mapping revision" in m.error

  test "a derived part that is not the one this SDK writes":
    # A stem that passes the names' rules, with the header names that follow
    # from it: only the comparison with what this SDK writes sees it.
    let stem = tampered(
      proc(v: CborValue) =
        v.field("c").put("stem", cbor("another_stem"))
        v.field("c").put(
          "headers", cborArray(cbor("another_stem_types.h"), cbor("logos_types.h"))
        )
    )
    check stem.isErr
    check "not the one this SDK writes" in stem.error
    check "first at c.headers" in stem.error or "first at c.stem" in stem.error
    let order = tampered(
      proc(v: CborValue) =
        for n in nodesOf(v):
          if n.text("node") == "map" and n.list("fields").len > 1:
            n.put("order", cborArray(n.list("order").reversed))
            return
    )
    check order.isErr
    check "not the one this SDK writes" in order.error

  test "a declaration that does not have the subtree root it carries":
    let r = tampered(
      proc(v: CborValue) =
        let d = v.list("documents")[0].list("declarations")[0]
        var root = d.field("subtree").bytes
        root[0] = root[0] xor 1
        d.put("subtree", cbor(root))
    )
    check r.isErr
    check "does not have the subtree root it carries" in r.error

  test "a source that is not its model: without a call surface only the recheck sees it":
    # demo describes a contract set alone: nothing derived from its source.
    let data =
      named("demo.lcnbd").withSource("demo.counter = uint32", "demo.counter = uint16")
    check readDescription(data).isOk
    let r = recheckDescription(data)
    check r.isErr
    check "do not describe to it" in r.error
    # A provider's call-surface descriptor holds its sources, so a read sees it.
    let provider = named("shapes_module.lcnbd").withSource(
        "shapes.counter = uint32", "shapes.counter = uint16"
      )
    let read = readDescription(provider)
    check read.isErr
    check "not the one this SDK writes" in read.error
    check recheckDescription(provider).isErr

  test "documents out of order":
    let r = tampered(
      proc(v: CborValue) =
        let docs = v.list("documents")
        docs[0].put("place", cbor("supporting"))
    )
    check r.isErr

  test "a configuration root that is not a type of its schema":
    var seen = 0
    for f in descriptionFixtures:
      if f.configuration.len == 0:
        continue
      inc seen
      let v = decodeCbor(describe(f.described.get).get).get
      v.field("configuration").put("root", cbor("tuner.nothing"))
      let r = readDescription(encodeCbor(v))
      check r.isErr
      check "is not a type of its schema" in r.error
    check seen == 2

suite "describe: the names a reader refuses (DECISIONS G1072)":
  proc formatModel(): SchemaModel =
    acceptContractSet(DescriptionDocument, [], [], AcceptOptions()).get.primary.model

  proc textFields(m: SchemaModel): seq[(string, string)] =
    ## Every field of a map in description.cddl that holds text, by the
    ## declaration whose body holds the map; references are their own.
    var found: seq[(string, string)]
    for d in m.declarations:
      if d.kind == dkMethod:
        continue
      var work = @[d.body]
      while work.len > 0:
        let n = work.pop()
        case n.kind
        of snMap:
          for f in n.fields:
            if m.shapeOf(f.node) != tsNone:
              if (d.name, f.name) notin found:
                found.add((d.name, f.name))
            else:
              work.add(f.node)
        of snList:
          work.add(n.element)
        of snTuple:
          work.add(n.items)
        of snChoice:
          work.add(n.arms)
        else:
          discard
    found

  test "every text field of description.cddl has a rule, and every rule a field":
    let fields = formatModel().textFields
    check fields.len == TextRules.len
    for (owner, field) in fields:
      checkpoint owner & " " & field
      check ruleOf(owner, field).isSome
    for (owner, field, _) in TextRules:
      checkpoint owner & " " & field
      check (owner, field) in fields
      check TextRules.countIt(it.owner == owner and it.field == field) == 1
    # The walk sees through the format's shapes: a list of texts and a text
    # field of a choice's inline map are found.
    check ("lcn.description.c_layout", "headers") in fields
    check ("lcn.description.node", "target") in fields
    check ("lcn.description.binding", "module") in fields

  test "docs/LCN-COMMON.md lists this table":
    const begin = "<!-- G1072 rules: begin -->\n"
    const finish = "<!-- G1072 rules: end -->"
    let doc = readFile("docs/LCN-COMMON.md")
    let a = doc.find(begin)
    let b = doc.find(finish)
    check a >= 0 and b > a
    if a >= 0 and b > a:
      check doc[a + begin.len ..< b] == rulesListing()

  test "the refused names' fixtures and their list are current":
    let all = badNames().get
    check all.len == badNameFiles.len
    for (b, bytes) in all:
      checkpoint b.file
      check readFile(badNamesDir / b.file) == asText(bytes)
    check readFile(badNamesDir / badNamesManifest) == manifest(all)
    # One fixture for each rule that refuses a text.
    for r in TextRule:
      if r notin {trFreeText, trUnwritten}:
        checkpoint $r
        check all.anyIt(it[0].rule == r)

  test "each fixture carries its models' roots, so its name is what is refused":
    for (b, bytes) in badNames().get:
      checkpoint b.file
      let v = decodeCbor(bytes).get
      for doc in v.list("documents"):
        let m = documentModel(doc).get
        check @(schemaRoot(m)) == doc.field("root").bytes
        for j, d in doc.list("declarations"):
          check @(declarationRoot(m, m.declarations[j])) == d.field("subtree").bytes
      let surface = decodeCbor(v.field("binding").field("call_surface").bytes).get
      check surface.field("primary").field("commitment").field("schema_root").bytes ==
        v.list("documents")[0].field("root").bytes

  test "the common reader refuses each fixture, naming its field":
    for (b, bytes) in badNames().get:
      checkpoint b.file
      let r = readDescription(bytes)
      check r.isErr
      if r.isErr:
        checkpoint r.error
        check ("the description's " & b.field & ": ") in r.error
      check recheckDescription(bytes).isErr

  test "a description describe writes passes every rule":
    for f in descriptionFixtures:
      checkpoint f.file
      let bytes = bytesOf(readFile(f.fixturePath))
      check readDescription(bytes).isOk
    check readDescription(describe(commonDescribed()).get).isOk

  proc edited(edit: proc(v: CborValue)): Result[(Described, CborValue), string] =
    readDescription(badnames.edited(edit).get)

  proc rename(v: CborValue, was, now: string) =
    ## The declaration `was` of the primary document named `now`, the
    ## method's request and response with it.
    for d in v.list("documents")[0].list("declarations"):
      for k in ["name", "request", "response"]:
        if d.text(k).startsWith(was):
          d.put(k, cbor(now & d.text(k)[was.len .. ^1]))

  test "acceptance's naming rules beyond the table: a reserved field name":
    let r = edited(
      proc(v: CborValue) =
        let doc = v.list("documents")[0]
        for d in doc.list("declarations"):
          if d.text("name") == "coverage.widths":
            for f in d.field("body").list("fields"):
              if f.text("name") == "small":
                f.put("name", cbor("has_small"))
    )
    check r.isErr
    check "document 0" in r.error
    check "begins with has_" in r.error

  test "acceptance's naming rules beyond the table: a well-known method name":
    let r = edited(
      proc(v: CborValue) =
        v.rename("coverage.mark", "coverage.schema")
    )
    check r.isErr
    check "well-known method name schema" in r.error

  test "acceptance's naming rules beyond the table: a reserved name outside a system set":
    let set = acceptContractSet(
      "logos_probe.thing = uint8\nlogos_probe.other = { thing: logos_probe.thing }\n",
      [],
      [],
      AcceptOptions(system: true),
    ).get
    let bytes = describe(described(set, system = true)).get
    check readDescription(bytes).isOk
    let v = decodeCbor(bytes).get
    v.put("system", cbor(false))
    let r = readDescription(encodeCbor(v))
    check r.isErr
    check "reserved Logos name" in r.error

  test "a model construction could not have made is refused, not a defect":
    # A declaration outside the namespace: before G1072 the derivation
    # sliced the method's bare name out of it.
    for (was, now) in [
      ("coverage.widths", "other.widths"),
      ("coverage.mark", "c"),
      ("coverage.mark_request", "coverage.mark_req"),
    ]:
      checkpoint was & " -> " & now
      let (a, b) = (was, now)
      let r = edited(
        proc(v: CborValue) =
          for d in v.list("documents")[0].list("declarations"):
            if d.text("name") == a:
              d.put("name", cbor(b))
      )
      check r.isErr
      check "document 0" in r.error
    let unsorted = edited(
      proc(v: CborValue) =
        let ds = v.list("documents")[0].field("declarations")
        swap(ds.items[0], ds.items[1])
    )
    check unsorted.isErr
    check "canonical order" in unsorted.error

  proc decl(v: CborValue, name: string): CborValue =
    for d in v.list("documents")[0].list("declarations"):
      if d.text("name") == name:
        return d
    raiseAssert "no declaration " & name

  proc node(kind: string, more: varargs[CborEntry]): CborValue =
    cborMap(@[(cbor("node"), cbor(kind))] & @more)

  test "what construction guarantees about bodies is checked before anything reads them (G1072)":
    # Before: `cmap.nim` followed the aliases forever, and read the members
    # of a body that is not a map (a FieldDefect).
    let cycle = edited(
      proc(v: CborValue) =
        v.decl("coverage.sign").put(
          "body", node("local-reference", (cbor("target"), cbor("coverage.widths")))
        )
        v.decl("coverage.widths").put(
          "body", node("local-reference", (cbor("target"), cbor("coverage.sign")))
        )
    )
    check cycle.isErr
    check "coverage.sign, coverage.widths form a cycle (G153)" in cycle.error
    let bodies = [
      node("primitive", (cbor("scalar"), cbor("bool"))),
      node("list", (cbor("element"), node("primitive", (cbor("scalar"), cbor("bool"))))),
      node("tuple", (cbor("items"), cborArray())),
      node("local-reference", (cbor("target"), cbor("coverage.widths"))),
    ]
    for half in ["coverage.mark_request", "coverage.mark_response"]:
      for body in bodies:
        checkpoint half & " = " & body.text("node")
        let (h, b) = (half, body)
        let r = edited(
          proc(v: CborValue) =
            v.decl(h).put("body", b)
        )
        check r.isErr
        check ("the body of " & half & " is not a map or a choice of maps") in r.error
    # An event whose body is a list.
    let event = edited(
      proc(v: CborValue) =
        let e = decodeCbor(encodeCbor(v.decl("coverage.widths"))).get
        e.put("kind", cbor("event"))
        e.put("name", cbor("coverage.widths_event"))
        e.put("subtree", cbor(newSeq[byte](32)))
        e.put("body", bodies[1])
        v.list("documents")[0].field("declarations").items.add(e)
    )
    check event.isErr
    check "the body of coverage.widths_event is not a map" in event.error

  test "a reference to anything but a named type is refused (G1072; COMMITMENT §3.1 step 6)":
    let local = edited(
      proc(v: CborValue) =
        v.decl("coverage.widths").field("body").list("fields")[0].put(
          "node",
          node("local-reference", (cbor("target"), cbor("coverage.mark_request"))),
        )
    )
    check local.isErr
    check "a local reference to no type coverage.mark_request" in local.error
    var subtree: Digest
    for (n, _, root) in pinnedContext().common:
      if n == "logos.schema_request":
        subtree = root
    let common = edited(
      proc(v: CborValue) =
        v.decl("coverage.widths").field("body").list("fields")[0].put(
          "node",
          node(
            "imported-reference",
            (cbor("document"), cbor("common")),
            (cbor("target"), cbor("logos.schema_request")),
            (cbor("root"), cbor(@(pinnedContext().commonRoot))),
            (cbor("subtree"), cbor(@subtree)),
          ),
        )
    )
    check common.isErr
    check "the common reference logos.schema_request is not a type" in common.error

  test "fields, arms and bounds in the order and form construction gives them (G1072)":
    # Before, each of these read when its derived parts were written for it:
    # the final comparison writes the model's own order back.
    proc refused(edit: proc(v: CborValue), says: string) =
      let r = edited(edit)
      check r.isErr
      if r.isErr:
        checkpoint r.error
        check says in r.error

    refused(
      proc(v: CborValue) =
        let fs = v.decl("coverage.widths").field("body").field("fields")
        swap(fs.items[0], fs.items[1]),
      "coverage.widths: map fields are not in strictly ascending order",
    )
    refused(
      proc(v: CborValue) =
        let fs = v.decl("coverage.widths").field("body").field("fields")
        fs.items[1] = decodeCbor(encodeCbor(fs.items[0])).get,
      "coverage.widths: map fields are not in strictly ascending order",
    )
    refused(
      proc(v: CborValue) =
        let arms = v.decl("coverage.flag").field("body").field("arms")
        swap(arms.items[0], arms.items[1]),
      "coverage.flag: choice arms are not in strictly ascending order",
    )
    refused(
      proc(v: CborValue) =
        let arms = v.decl("coverage.flag").field("body").field("arms")
        arms.items.setLen(1),
      "coverage.flag: a choice with fewer than two arms",
    )
    # A430-CM-09: a text literal holding U+0000, which construction refuses.
    # The description's own schema refuses it first: its `value_text` is Logos
    # text (INTERFACE §2.2), and `checkConstructed` would after.
    refused(
      proc(v: CborValue) =
        for x in v.decl("coverage.widths").field("body").list("fields"):
          if x.text("name") == "code":
            x.put(
              "node",
              node(
                "literal",
                (
                  cbor("literal"),
                  cborMap(
                    (cbor("scalar"), cbor("tstr")), (cbor("value_text"), cbor("a\0b"))
                  ),
                ),
              ),
            )
      ,
      "is not a lcn.description.description value at [\"documents\", 0, " &
        "\"declarations\", 6, \"body\", \"fields\", 0, \"node\", \"literal\", " &
        "\"value_text\"]",
    )
    for (field, size, says) in [
      ("code", (9'u64, 8'u64), "a .size minimum exceeds its maximum"),
      ("small", (1'u64, 1'u64), "a .size bound on uint8"),
    ]:
      let (f, b) = (field, size)
      refused(
        proc(v: CborValue) =
          for x in v.decl("coverage.widths").field("body").list("fields"):
            if x.text("name") == f:
              let n = x.field("node")
              let bound = cborMap((cbor("min"), cbor(b[0])), (cbor("max"), cbor(b[1])))
              if n.field("size").isNil:
                n.entries.add((cbor("size"), bound))
              else:
                n.put("size", bound)
        ,
        "coverage.widths: " & says,
      )

  test "a configuration's names":
    for f in descriptionFixtures:
      if f.configuration.len == 0:
        continue
      checkpoint f.file
      let v = decodeCbor(describe(f.described.get).get).get
      v.field("configuration").put("root", cbor("tuner.config\n"))
      let bad = readDescription(encodeCbor(v))
      check bad.isErr
      check "configuration.root" in bad.error

suite "describe: the command line":
  let exe = "build/tools/lcn_common_describe".addFileExt(ExeExt)
  setup:
    when not deviceTarget:
      if not fileExists(exe):
        let (built, code) = execCmdEx(
          quoteShellCommand(
            [
              getCurrentCompilerExe(),
              "c",
              "--hints:off",
              "--nimcache:build/nimcache/lcn_common_describe",
              "-o:" & exe,
              "lcn_common.nim",
            ]
          )
        )
        checkpoint built
        require code == 0

  proc run(args: openArray[string]): int =
    let (output, code) =
      execCmdEx(quoteShellCommand(@[exe] & @args), options = {poStdErrToStdOut})
    checkpoint output
    code

  test "it writes the committed descriptions and their headers":
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      let dir = "build/lcn_common_describe"
      for f in descriptionFixtures:
        checkpoint f.file
        removeDir(dir)
        var args = @["describe", "--out:" & dir]
        if f.common:
          args.add("--common")
        if f.system:
          args.add("--system")
        if f.binding.len > 0:
          args.add("--module:" & f.binding)
        if f.primary.len > 0:
          args.add(f.primary)
        for x in f.interfaces:
          args.add("--interface:" & x)
        for x in f.supporting:
          args.add("--supporting:" & x)
        for x in f.extends:
          args.add("--extends:" & x)
        if f.configuration.len > 0:
          args.add("--configuration:" & f.configuration)
          args.add("--configuration-root:" & f.configurationRoot)
        if f.live:
          args.add("--live-reconfiguration")
        check run(args) == 0
        check readFile(dir / f.file) == readFile(f.fixturePath)
        check readFile(dir / "logos_types.h") == logosTypesHeader()
        if not f.common:
          let stem = f.file.changeFileExt("")
          check readFile(dir / stem & "_types.h") ==
            contractHeader(f.described.get.cSchemaSet).get

  test "exports writes canonical .exports and .map files":
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      let dir = "build/lcn_common_exports"
      for f in descriptionFixtures:
        if f.common:
          continue
        let d = f.described.get
        if d.module.isNone:
          continue
        checkpoint f.file
        removeDir(dir)
        var args = @["exports", "--out:" & dir]
        if f.system:
          args.add("--system")
        if f.binding.len > 0:
          args.add("--module:" & f.binding)
        if f.primary.len > 0:
          args.add(f.primary)
        for x in f.interfaces:
          args.add("--interface:" & x)
        for x in f.supporting:
          args.add("--supporting:" & x)
        for x in f.extends:
          args.add("--extends:" & x)
        if f.live:
          args.add("--live-reconfiguration")
        check run(args) == 0
        let stem = f.file.changeFileExt("")
        for ext in [".exports", ".map"]:
          let expected = homeOf(f.home, stem & ext) / (stem & ext)
          check readFile(dir / (stem & ext)) == readFile(expected)

  test "--check passes every committed description and refuses a tampered one":
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      for f in descriptionFixtures:
        checkpoint f.file
        check run(["describe", "--check:" & f.fixturePath]) == 0
      let dir = "build/lcn_common_describe_check"
      createDir(dir)
      let tampered = dir / "tampered.lcnbd"
      writeFile(
        tampered,
        asText(
          named("demo.lcnbd").withSource(
            "demo.counter = uint32", "demo.counter = uint16"
          )
        ),
      )
      check run(["describe", "--check:" & tampered]) == 1
      check run(["describe", "--check:" & dir / "missing.lcnbd"]) == 1

  test "it refuses what it cannot describe, and then writes nothing":
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      let dir = "build/lcn_common_describe_bad"
      removeDir(dir)
      let shapes = fixtureDir / "shapes_module.cddl"
      for bad in [
        @["describe", "--out:" & dir],
        @["describe", "--out:" & dir, "--common", shapes],
        @["describe", "--out:" & dir, "--common", "--module:idle_module"],
        @["describe", "--out:" & dir, "--async-api", shapes],
        @[
          "describe",
          "--out:" & dir,
          "--check:" & named("shapes_module.lcnbd").fixturePath,
          shapes,
        ],
        @[
          "types",
          "--out:" & dir,
          "--check:" & named("shapes_module.lcnbd").fixturePath,
          shapes,
        ],
        @[
          "describe",
          "--out:" & dir,
          "spec/mirrors/IFC/3.9.2.interface.cddl",
          "--configuration:" & fixtureDir / "tuner_config.cddl",
          "--configuration-root:tuner.config",
        ],
        @[
          "describe",
          "--out:" & dir,
          fixtureDir / "tuner_module.cddl",
          "--configuration:" & fixtureDir / "tuner_config.cddl",
          "--configuration-root:tuner.nothing",
        ],
        @[
          "describe",
          "--out:" & dir,
          "--accepts-admission-reference",
          "--module:idle_module",
        ],
        @[
          "describe",
          "--out:" & dir,
          "--accepts-admission-reference",
          "spec/mirrors/IFC/3.9.2.interface.cddl",
        ],
        @["describe", "--out:" & dir, "--accepts-admission-reference", "--common"],
        @[
          "describe",
          "--out:" & dir,
          "--accepts-admission-reference",
          "--check:" & named("shapes_module.lcnbd").fixturePath,
        ],
        @["types", "--out:" & dir, "--accepts-admission-reference", shapes],
      ]:
        check run(bad) == 1
      check not dirExists(dir)

  test "accepts_admission_reference round-trips through describe, readDescription, recheckDescription, and CLI":
    let base = named("meter_module.lcnbd").described.get
    check not base.acceptsAdmissionReference
    var d = base
    d.acceptsAdmissionReference = true
    let bytes = describe(d).tryGet
    let (back, v) = readDescription(bytes).tryGet
    check back.acceptsAdmissionReference
    check back.binding.tryGet.acceptsAdmissionReference
    check v.field("binding").lookup("accepts_admission_reference").get.getBool ==
      Opt.some(true)
    let csBytes = v.field("binding").field("call_surface").bytes
    let csBinding = acceptCallSurfaceDescriptor(csBytes, back.module.get).tryGet
    check csBinding.acceptsAdmissionReference
    check recheckDescription(bytes).isOk

    # Explicit ModuleBinding path (`--module:` / interface-only provider).
    var ifaceBinding = named("metrics_only_module.lcnbd").described.get.binding.tryGet
    ifaceBinding.acceptsAdmissionReference = true
    let ifaceBytes = describe(described(ifaceBinding)).tryGet
    let (ifaceBack, _) = readDescription(ifaceBytes).tryGet
    check ifaceBack.acceptsAdmissionReference
    check recheckDescription(ifaceBytes).isOk

    # Negative: non-provider module binding rejects acceptsAdmissionReference = true.
    var idle = named("idle_module.lcnbd").described.get
    idle.acceptsAdmissionReference = true
    check describe(idle).isErr

    # Negative: interface-only contract set (no module binding) rejects it.
    var ifaceSet = named("metrics_provider.lcnbd").described.get
    ifaceSet.acceptsAdmissionReference = true
    check describe(ifaceSet).isErr

    # Negative: tampered binding.accepts_admission_reference = false rejected.
    let badBool = decodeCbor(bytes).tryGet
    badBool.field("binding").put("accepts_admission_reference", cbor(false))
    check readDescription(encodeCbor(badBool)).isErr
    check recheckDescription(encodeCbor(badBool)).isErr

    # Negative: tampered binding with accepts_admission_reference: true but
    # call_surface without it (and vice versa) rejected by readDescription & recheckDescription.
    let baseV = decodeCbor(describe(base).tryGet).tryGet
    let mismatchA = decodeCbor(bytes).tryGet
    mismatchA.field("binding").put(
      "call_surface", baseV.field("binding").field("call_surface")
    )
    check readDescription(encodeCbor(mismatchA)).isErr
    check recheckDescription(encodeCbor(mismatchA)).isErr

    let mismatchB = decodeCbor(describe(base).tryGet).tryGet
    mismatchB.field("binding").put(
      "call_surface", v.field("binding").field("call_surface")
    )
    check readDescription(encodeCbor(mismatchB)).isErr
    check recheckDescription(encodeCbor(mismatchB)).isErr

    # Negative: tampered non-provider .lcnbd carrying accepts_admission_reference: true.
    let idleV =
      decodeCbor(describe(named("idle_module.lcnbd").described.get).tryGet).tryGet
    idleV.field("binding").entries.add(
      (cbor("accepts_admission_reference"), cbor(true))
    )
    check readDescription(encodeCbor(idleV)).isErr
    check recheckDescription(encodeCbor(idleV)).isErr

    # CLI round-trip: `lcn-common describe --accepts-admission-reference` + `--check`.
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      let dir = "build/lcn_common_describe_admission"
      removeDir(dir)
      check run(
        [
          "describe",
          "--out:" & dir,
          "--accepts-admission-reference",
          "spec/mirrors/IFC/3.9.1.module.cddl",
        ]
      ) == 0
      let outFile = dir / "meter_module.lcnbd"
      check readFile(outFile) == asText(bytes)
      check run(["describe", "--check:" & outFile]) == 0

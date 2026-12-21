## `lcn-gen describe`: the binding description, format version 1 (DECISIONS
## G600, G601; I180).
##
## A description holds everything `lcn-gen` derives from an accepted module
## binding or contract set (INTERFACE §1, §2; COMMITMENT §3, §9), as one Logos
## deterministic-CBOR value of `description.cddl`, so that an SDK renderer in
## another language formats and never derives:
## - each document's canonical model (COMMITMENT §9.1) with its references
##   resolved to a document and a declaration, its root, its source and its C
##   names;
## - the structural selection plan of every choice (COMMITMENT §3.1; G9);
## - what the set exposes, the module's exports (G341) and its call-surface
##   descriptor (INTERFACE §2.6);
## - every C declaration `<stem>_types.h` makes (`cmap.cHeaderParts`), with the
##   schema path each C struct and member stands for.
##
## `readDescription` goes the other way: from a description alone, without
## parsing a document's source, it rebuilds the model the Nim emitters read
## (`Described`) and checks every root it carries. SDK-1's completeness checks
## run the emitters on that model (sdk/tests/test_describe.nim).
##
## The description is itself checked against `description.cddl`, accepted by
## this library's own acceptance, before it is written and when it is read.
##
## [IMPL] (planning, 2026-11-26) This module and `describeh` import neither the
## kit nor the Nim emitters, only the language-neutral base (`cbor`, `pins`,
## `commitment`, `iface`), so that `describe` can move with that base. The
## round-trip test (sdk/tests/test_describe.nim) runs the Nim emitters on what
## `readDescription` returns.

{.push raises: [].}

import std/[algorithm, sequtils, strutils, tables]
import results
import ../cbor
import ../pins
import ../base/[hex, perthread]
import ../hash/hashinput
import ../commitment
import ../iface/[accept, cmap, names, provider, surface]
from ../iface/outcome import ErrorCode, cName
import ./descnames

export results, accept

const
  DescriptionFormat* = "logos-binding-description"
  DescriptionVersion* = 1'u64
    ## [IMPL] (DECISIONS G601) the format version this library writes and reads
  DescriptionDocument* = staticRead("description.cddl")
    ## [IMPL] (DECISIONS G601) the format, which SDK renderers read too
  DescriptionRoot* = "lcn.description.description"
  DescriptionExt* = ".lcnbd"

type DescribedConfiguration* = object
  ## [SPEC CONFIG §2] A module's configuration schema and the type of its
  ## value; the kit's `KitConfiguration` holds the same three.
  set*: ContractSet
    ## the document, accepted as its own supporting schema against the pinned
    ## common schema only (`describedConfiguration`)
  root*: string ## the configuration value's type
  live*: bool ## the module declares live reconfiguration (CONFIG §8)

type Described* = object
  ## [IMPL] (DECISIONS G601) What a description describes: the model the Nim
  ## emitters read. `lcn-gen describe` makes it from accepted input;
  ## `readDescription` rebuilds it from a description alone.
  system*: bool ## a Logos system contract set (INTERFACE §1.3)
  common*: bool ## the pinned common schema itself, its only document
  primary*: Opt[Contract]
  interfaces*: seq[Contract] ## the binding's or set's order
  supporting*: seq[Contract]
  extends*: seq[Contract] ## a binding's earlier contracts (INTERFACE §2.6)
  module*: Opt[string] ## the module binding's runtime module name
  configuration*: Opt[DescribedConfiguration]
  acceptsAdmissionReference*: bool
    ## [SPEC INTERFACE §2.6] provider declares `accepts_admission_reference: true`

type FormatSchema = object
  model: SchemaModel ## description.cddl's
  set: PlannedSet
  body: SchemaNode ## `lcn.description.description`

proc loadFormat(): FormatSchema =
  let s = acceptContractSet(DescriptionDocument, [], [], AcceptOptions(embedded: true))
  doAssert s.isOk, "description.cddl is not accepted: " & s.error
  let m = s.get.primary.model
  let d = m.find(DescriptionRoot)
  doAssert d.isSome and d.get.kind == dkType,
    "description.cddl has no " & DescriptionRoot
  FormatSchema(model: m, set: planned(schemaSetFor(m, s.get.context)), body: d.get.body)

perThread(formatSchema, FormatSchema, loadFormat())

proc checkFormat(v: CborValue): Result[void, string] =
  ## [SPEC INTERFACE §4.5] `v` is a value of the format, checked as every
  ## Logos value is: by the schema, each choice by its selection plan.
  let f = formatSchema()
  f.set.validatePath(0, f.body, v).isOkOr:
    return err(
      "the description is not a " & DescriptionRoot & " value at [" &
        error.mapIt(toDiag(it)).join(", ") & "]"
    )
  ok()

proc checkNames(v: CborValue): Result[void, string] =
  ## [IMPL] (DECISIONS G1072) Every text of the format-checked description `v`
  ## follows its field's rule (`descnames`), the error naming the field.
  func textAt(v: CborValue, key: string): string =
    let x =
      if v.isNil or v.kind != ckMap:
        Opt.none(CborValue)
      else:
        v.lookup(key)
    if x.isSome and x.get.kind == ckText: x.get.text else: ""

  let docs = v.lookup("documents").get(nil)
  let common =
    not docs.isNil and docs.kind == ckArray and docs.items.len == 1 and
    docs.items[0].textAt("role") == "common"
  let system = v.lookup("system").get(nil)
  checkTexts(
    formatSchema().model,
    DescriptionRoot,
    v,
    RuleContext(
      system:
        not system.isNil and system.kind == ckSimple and system.simple == SimpleTrue,
      common: common,
      commitmentModel: v.lookup("context").get(nil).textAt("commitment_model"),
    ),
  ).isOkOr:
    return err("the description's " & error)
  ok()

# The model ----------------------------------------------------------------------

func checkConfiguration(c: DescribedConfiguration): Result[void, string] =
  if c.set.primary.model.role != srSupporting:
    return err("the configuration schema is not a supporting schema")
  let r = c.set.primary.model.find(c.root)
  if r.isNone or r.get.kind != dkType:
    # [SPEC CONFIG §2 l.77]
    return err("the configuration root " & c.root & " is not a type of its schema")
  ok()

proc describedConfiguration*(
    document, root: string, live = false
): Result[DescribedConfiguration, string] =
  ## [SPEC CONFIG §2 l.62-66] A module's configuration schema accepted as the
  ## Runtime accepts it, a supporting schema resolved against itself and the
  ## pinned common schema only, with the type of its value.
  let set = acceptContractSet(document, [], [], AcceptOptions()).valueOr:
    return err("the configuration schema is not accepted: " & error)
  let c = DescribedConfiguration(set: set, root: root, live: live)
  ?checkConfiguration(c)
  ok(c)

func described*(
    s: ContractSet,
    system = false,
    configuration = Opt.none(DescribedConfiguration),
    acceptsAdmissionReference = false,
): Described =
  ## A contract set, with the binding its concrete module document establishes.
  let p = s.primary.model
  Described(
    system: system,
    primary: Opt.some(s.primary),
    interfaces: s.interfaces,
    supporting: s.supporting,
    module:
      if p.role == srModule:
        p.moduleName
      else:
        Opt.none(string),
    configuration: configuration,
    acceptsAdmissionReference: acceptsAdmissionReference,
  )

func described*(
    b: ModuleBinding, system = false, configuration = Opt.none(DescribedConfiguration)
): Described =
  ## An explicit module binding (INTERFACE §2).
  Described(
    system: system,
    primary: b.primary,
    interfaces: b.interfaces,
    supporting: b.supporting,
    extends: b.extends,
    module: Opt.some(b.module),
    configuration: configuration,
    acceptsAdmissionReference: b.acceptsAdmissionReference,
  )

proc commonContract(): Contract =
  let ctx = pinnedContext()
  Contract(source: CommonSchemaDocument, model: ctx.commonModel, root: ctx.commonRoot)

proc commonDescribed*(): Described =
  ## [IMPL] (DECISIONS G601) The pinned common schema (COMMITMENT §5), which
  ## every description's "common" references name and `logos_types.h`
  ## declares in C.
  Described(system: true, common: true, primary: Opt.some(commonContract()))

func documents*(d: Described): seq[Contract] =
  ## [primary,] interfaces, supporting schemas, then earlier contracts: the
  ## order a description's `document` and `doc` indices follow.
  if d.primary.isSome:
    result.add(d.primary.get)
  result.add(d.interfaces)
  result.add(d.supporting)
  result.add(d.extends)

proc contractSet*(d: Described): Result[ContractSet, string] =
  ## The contract set of a description with a primary document.
  if d.primary.isNone or d.common:
    return err("the description has no primary contract")
  ok(
    ContractSet(
      primary: d.primary.get,
      interfaces: d.interfaces,
      supporting: d.supporting,
      context: dependencyContext(d.supporting, d.interfaces),
    )
  )

func binding*(d: Described): Result[ModuleBinding, string] =
  ## The module binding of a description that has one.
  if d.module.isNone:
    return err("the description has no module binding")
  ok(
    ModuleBinding(
      module: d.module.get,
      primary: d.primary,
      interfaces: d.interfaces,
      supporting: d.supporting,
      extends: d.extends,
      acceptsAdmissionReference: d.acceptsAdmissionReference,
    )
  )

func cSchemaSet*(d: Described): CSchemaSet =
  func doc(c: Contract): CDocument =
    CDocument(model: c.model, root: c.root)

  CSchemaSet(
    primary: d.primary.map(doc),
    interfaces: d.interfaces.mapIt(doc(it)),
    supporting: d.supporting.mapIt(doc(it)),
    module: d.module,
  )

# Writing ------------------------------------------------------------------------

type Refs = Table[string, (CborValue, string)]
  ## (schema root, subtree root) -> (the declaring document, the declaration)

func refKey(root, subtree: Digest): string =
  toHex(root) & toHex(subtree)

func entry(k: string, v: CborValue): CborEntry =
  (cbor(k), v)

func u32(v: SomeInteger): CborValue =
  cbor(uint64(v))

func digest(d: Digest): CborValue =
  cbor(d)

func textList(xs: openArray[string]): CborValue =
  cborArray(xs.mapIt(cbor(it)))

func segmentValue(s: PathSegment): CborValue =
  case s.kind
  of psField:
    cborMap(entry("segment", cbor("field")), entry("field", cbor(s.field)))
  of psListElement:
    cborMap(entry("segment", cbor("list-element")))
  of psTuplePosition, psChoiceArm:
    cborMap(entry("segment", cbor($s.kind)), entry("index", u32(s.index)))

func pathValue(path: openArray[PathSegment]): CborValue =
  cborArray(path.mapIt(segmentValue(it)))

func scalarLiteral(d: ScalarData): Result[CborValue, string] =
  case d.kind
  of skBool:
    ok(cborMap(entry("scalar", cbor("bool")), entry("value_bool", cbor(d.boolean))))
  of UnsignedKinds:
    ok(
      cborMap(entry("scalar", cbor($d.kind)), entry("value_unsigned", cbor(d.unsigned)))
    )
  of SignedKinds:
    ok(cborMap(entry("scalar", cbor($d.kind)), entry("value_signed", cbor(d.signed))))
  of skTstr:
    ok(cborMap(entry("scalar", cbor("tstr")), entry("value_text", cbor(d.text))))
  of skBstr:
    err("a byte-string literal") # construction admits none

func planLiteral(v: CborValue): Result[CborValue, string] =
  case v.kind
  of ckUint:
    ok(cborMap(entry("cbor", cbor("uint")), entry("value_unsigned", cbor(v.uint))))
  of ckNint:
    ok(cborMap(entry("cbor", cbor("nint")), entry("value_negative", cbor(v.nint))))
  of ckText:
    ok(cborMap(entry("cbor", cbor("tstr")), entry("value_text", cbor(v.text))))
  of ckSimple:
    if v.simple notin [SimpleTrue, SimpleFalse]:
      return err("a selection plan compares with a simple value other than a bool")
    ok(
      cborMap(
        entry("cbor", cbor("bool")), entry("value_bool", cbor(v.simple == SimpleTrue))
      )
    )
  else:
    err("a selection plan compares with a non-scalar value")

func outcomeValue(o: Outcome): Result[CborValue, string] =
  case o.kind
  of ocMajor:
    ok(cborMap(entry("outcome", cbor("major")), entry("major", u32(o.major))))
  of ocLiteral:
    let literal = ?planLiteral(o.literal)
    ok(cborMap(entry("outcome", cbor("literal")), entry("literal", literal)))
  of ocLength:
    ok(cborMap(entry("outcome", cbor("length")), entry("length", cbor(o.length))))
  of ocAbsent:
    ok(cborMap(entry("outcome", cbor("absent"))))
  of ocOther:
    ok(cborMap(entry("outcome", cbor("other"))))
  of ocNotApplicable:
    ok(cborMap(entry("outcome", cbor("not-applicable"))))

func planValue(p: SelectionPlan): Result[CborValue, string] =
  ## [SPEC COMMITMENT §3.1] The plan, every outcome of every test kept.
  if p.leaf:
    return ok(cborMap(entry("plan", cbor("leaf")), entry("arm", u32(p.arm))))
  var branches: seq[CborValue]
  for (o, child) in p.branches:
    let outcome = ?outcomeValue(o)
    var b = @[entry("outcome", outcome)]
    if not child.isNil:
      let next = ?planValue(child)
      b.add(entry("next", next))
    branches.add(cborMap(b))
  var es = @[
    entry("plan", cbor("test")),
    entry("test", cbor($p.test)),
    entry("branches", cborArray(branches)),
  ]
  if p.test == ptFieldLiteral:
    es.add(entry("field", cbor(p.field)))
  ok(cborMap(es))

func encodingOrder(fields: openArray[SchemaField]): seq[int] =
  ## [SPEC INTERFACE l.3060] The fields' indices with their keys sorted by
  ## their complete encoded bytes, the order an encoder writes a map in; the
  ## model lists them in canonical field-name order (COMMITMENT l.207).
  let keys = fields.mapIt(encodeCbor(cbor(it.name)))
  result = toSeq(0 ..< fields.len)
  result.sort(
    proc(a, b: int): int =
      let (x, y) = (keys[a], keys[b])
      for i in 0 ..< min(x.len, y.len):
        if x[i] != y[i]:
          return cmp(x[i], y[i])
      cmp(x.len, y.len)
  )

const BodyDepth = 6
  ## The arrays and maps a declaration's body sits in, itself included: the
  ## description, `documents` (or `configuration`), a document, `declarations`,
  ## the declaration and the body.

func nesting(v: CborValue): int =
  ## The arrays and maps `v` nests, itself included, as a decoder counts them
  ## (`DecodeOptions.maxDepth`).
  var stack = @[(v, 1)]
  while stack.len > 0:
    let (x, d) = stack.pop()
    case x.kind
    of ckArray:
      result = max(result, d)
      for y in x.items:
        stack.add((y, d + 1))
    of ckMap:
      result = max(result, d)
      for (k, y) in x.entries:
        stack.add((k, d + 1))
        stack.add((y, d + 1))
    else:
      discard

func nodeValue(
    n: SchemaNode, s: SchemaSet, refs: Refs, depth: int
): Result[CborValue, string] =
  ## [SPEC COMMITMENT §9.1] One schema node, its references resolved and each
  ## choice with its plan. `depth` is the arrays and maps the node's own map
  ## sits in, itself included.
  case n.kind
  of snPrimitive:
    var es = @[entry("node", cbor("primitive")), entry("scalar", cbor($n.scalar))]
    if n.size.isSome:
      let (lo, hi) = n.size.get
      es.add(entry("size", cborMap(entry("min", cbor(lo)), entry("max", cbor(hi)))))
    ok(cborMap(es))
  of snLiteral:
    let literal = ?scalarLiteral(n.literal)
    ok(cborMap(entry("node", cbor("literal")), entry("literal", literal)))
  of snMap:
    var fields: seq[CborValue]
    for f in n.fields:
      let node = ?nodeValue(f.node, s, refs, depth + 3) # fields, field, node
      fields.add(
        cborMap(
          entry("name", cbor(f.name)),
          entry("optional", cbor(f.optional)),
          entry("node", node),
        )
      )
    ok(
      cborMap(
        entry("node", cbor("map")),
        entry("fields", cborArray(fields)),
        entry("order", cborArray(encodingOrder(n.fields).mapIt(u32(it)))),
      )
    )
  of snList:
    let element = ?nodeValue(n.element, s, refs, depth + 1)
    ok(cborMap(entry("node", cbor("list")), entry("element", element)))
  of snTuple:
    var items: seq[CborValue]
    for x in n.items:
      items.add(?nodeValue(x, s, refs, depth + 2)) # items, item
    ok(cborMap(entry("node", cbor("tuple")), entry("items", cborArray(items))))
  of snChoice:
    var arms: seq[CborValue]
    for x in n.arms:
      arms.add(?nodeValue(x, s, refs, depth + 2)) # arms, arm
    let plan = s.planTree(0, n).valueOr: # [IMPL-DECISION G1073] 4,096 nodes at most
      return err(error)
    let planned = ?planValue(plan)
    # [IMPL-DECISION G1073] A plan level nests three arrays and maps: a plan
    # deeper than a description reader decodes (`DefaultMaxDepth`) is refused,
    # naming the choice, rather than written and never read.
    let deepest = depth + nesting(planned)
    if deepest > DefaultMaxDepth:
      return err(
        s.choiceAt(0, n) & ": its selection plan nests " & $deepest &
          " arrays and maps deep in the description, past the " & $DefaultMaxDepth &
          " a description reader decodes (DECISIONS G1073). The contract is " &
          "valid; its description cannot carry the plan. A field with its own " &
          "literal in each arm keeps a plan shallow"
      )
    ok(
      cborMap(
        entry("node", cbor("choice")),
        entry("arms", cborArray(arms)),
        entry("plan", planned),
      )
    )
  of snLocalRef:
    ok(cborMap(entry("node", cbor("local-reference")), entry("target", cbor(n.target))))
  of snImportedRef:
    let k = refKey(n.imported.root, n.imported.subtree)
    if k notin refs:
      return err("an imported reference to no document of the description")
    let (doc, name) = refs.getOrDefault(k)
    ok(
      cborMap(
        entry("node", cbor("imported-reference")),
        entry("document", doc),
        entry("target", cbor(name)),
        entry("root", digest(n.imported.root)),
        entry("subtree", digest(n.imported.subtree)),
      )
    )

func declarationValue(
    m: SchemaModel, d: Declaration, s: SchemaSet, refs: Refs
): Result[CborValue, string] =
  ## [SPEC COMMITMENT §9.1] One declaration, with its schema subtree root: a
  ## route's lists name declarations by it (RUNTIME l.2926-2927), and a
  ## configuration's commitment holds its root type's (CONFIG l.70).
  let subtree = digest(declarationRoot(m, d))
  if d.kind == dkMethod:
    return ok(
      cborMap(
        entry("kind", cbor("method")),
        entry("name", cbor(d.name)),
        entry("subtree", subtree),
        entry("request", cbor(d.request)),
        entry("response", cbor(d.response)),
        entry("sensitive_request", cbor(d.sensitiveRequest)),
        entry("sensitive_response", cbor(d.sensitiveResponse)),
      )
    )
  let body = ?nodeValue(d.body, s, refs, BodyDepth)
  ok(
    cborMap(
      entry("kind", cbor($d.kind)),
      entry("name", cbor(d.name)),
      entry("subtree", subtree),
      entry("body", body),
    )
  )

func macroValue(m: (string, string)): CborValue =
  cborMap(entry("name", cbor(m[0])), entry("value", cbor(m[1])))

func cNamespaceOf(m: SchemaModel): string =
  if m.role == srCommon:
    "logos" # [SPEC INTERFACE §2.1 l.801-814] the common document's
  else:
    projectNamespace(m.namespace)

proc documentValue(
    c: Contract,
    place: string,
    ctx: SchemaContext,
    refs: Refs,
    constants: seq[(string, string)],
): Result[CborValue, string] =
  let s = schemaSetFor(c.model, ctx)
  var decls: seq[CborValue]
  for d in c.model.declarations:
    decls.add(?declarationValue(c.model, d, s, refs))
  var es = @[
    entry("place", cbor(place)),
    entry("role", cbor($c.model.role)),
    entry("namespace", cbor(c.model.namespace)),
    entry("c_namespace", cbor(cNamespaceOf(c.model))),
    entry("model_id", cbor(c.model.modelId)),
    entry("root", digest(c.root)),
    entry("source", cbor(c.source)),
    entry("implements", cborArray(c.model.implemented.mapIt(digest(it)))),
    entry("declarations", cborArray(decls)),
    entry("c_constants", cborArray(constants.mapIt(macroValue(it)))),
  ]
  if c.model.moduleName.isSome:
    es.add(entry("module_name", cbor(c.model.moduleName.get)))
  ok(cborMap(es))

func roleName(r: MemberRole): string =
  case r
  of mrValue: "value"
  of mrPresence: "presence"
  of mrBytes: "bytes"
  of mrLen: "len"
  of mrList: "list"
  of mrCount: "count"
  of mrArray: "array"
  of mrEmpty: "empty"

func memberValue(m: CMember): CborValue =
  var es = @[
    entry("name", cbor(m.name)),
    entry("raw", cbor(m.raw)),
    entry("role", cbor(roleName(m.role))),
    entry("ctype", cbor(m.ctype)),
    entry("by_pointer", cbor(m.byPointer)),
    entry("recursive", cbor(m.recursive)),
    entry("path", pathValue(m.path)),
  ]
  if m.arrayLen > 0:
    es.add(entry("array_size", cbor(m.arrayLen)))
  if m.element.len > 0:
    es.add(entry("element", cbor(m.element)))
  if m.target.len > 0:
    es.add(entry("target", cbor(m.target)))
  if m.listTarget.len > 0:
    es.add(entry("list_target", cbor(m.listTarget)))
  cborMap(es)

func localStem(typeName: string, model: SchemaModel): Result[string, string] =
  ## [IMPL] (DECISIONS G601; Fable's F8) A C type name's stem after its
  ## document's C namespace component: `logos_<stem>_t` read back, the family
  ## suffix removed once [SPEC INTERFACE §2.1], so that the stem is
  ## `<c_namespace>_<local stem>`. The common document's types keep their
  ## fixed names [SPEC INTERFACE §2.1 l.801-814]: theirs is the name without
  ## `logos_` and `_t`, which is not a §2.1 stem.
  let prefix =
    if model.role == srCommon:
      "logos_"
    else:
      "logos_" & cNamespaceOf(model) & "_"
  if typeName.len <= prefix.len + 2 or not typeName.startsWith(prefix) or
      not typeName.endsWith("_t"):
    return err("the C type " & typeName & " is not of its document's family")
  ok(typeName[prefix.len ..< typeName.len - 2])

func halfStem(name: string, model: SchemaModel): string =
  ## [SPEC INTERFACE §2.1] A map-valued half's capitalized local declaration
  ## name: its stem after the C namespace component, which no typedef spells
  ## (INTERFACE §2.4 flattens it into parameters). As `cmap` derives it.
  let local = localName(name, model.namespace)
  if model.role == srCommon:
    local
  else:
    capitalize(local)

proc armLabels*(
    docs: seq[Contract], doc: int, n: SchemaNode
): Result[(bool, seq[string]), string] =
  ## [SPEC INTERFACE §2.3] The choice `n` of document `doc`: whether its form
  ## is symbolic, and one label per canonical arm, a word or the decimal index.
  ## `cmap`'s own `armLabelOf` and `choiceSteps`, with a reference arm's label
  ## from the declaration it names (`referenceLabel`); for a derived choice,
  ## the labels its C names carry. [IMPL] (DECISIONS G601; Fable's F9)
  if n.kind != snChoice:
    return err("a " & $n.kind & " node has no arm labels")
  var labels: seq[Opt[string]]
  for a in n.arms:
    case a.kind
    of snLocalRef:
      let m = docs[doc].model
      let t = m.find(a.target)
      if t.isNone:
        return err("the reference " & a.target & " names no declaration")
      labels.add(armLabelOf(a, referenceLabel(m.namespace, t.get.name)))
    of snImportedRef:
      var named = Opt.none(string)
      for c in docs & @[commonContract()]:
        if c.root == a.imported.root:
          let t = c.model.declarationBySubtree(a.imported.subtree)
          if t.isSome:
            named = Opt.some(referenceLabel(c.model.namespace, t.get.name))
            break
      if named.isNone:
        return err("an imported reference names no declaration the description holds")
      labels.add(armLabelOf(a, named.get))
    else:
      labels.add(armLabelOf(a))
  ok(choiceSteps(labels))

proc caseLabelsOf(d: CDef, docs: seq[Contract]): Result[seq[string], string] =
  ## [IMPL] (DECISIONS G601; Fable's F9) Each case's label: `cmap`'s, which a
  ## derived choice's C names spell. The pinned common document's choices keep
  ## the listing's index names [SPEC INTERFACE §2.1 l.813-816, §5.2], and a
  ## common choice whose arms all have distinct candidate labels [SPEC
  ## INTERFACE §2.3] is labelled with those words instead; `value` and `arm`
  ## stay the listing's canonical index.
  if d.kind == dAlias:
    return ok(newSeq[string]())
  if d.kind != dChoice or docs[d.doc].model.role != srCommon:
    return ok(d.caseLabels)
  let owner = docs[d.doc].model.find(d.key.split('#')[0])
  if owner.isNone:
    return err("the common choice " & d.key & " has no owner declaration")
  let (symbolic, words) = ?armLabels(docs, d.doc, ?owner.get.nodeAt(d.path))
  if not symbolic:
    return ok(d.caseLabels)
  ok(d.caseArms.mapIt(words[it]))

func defValue(d: CDef, stem: string, labels: seq[string]): CborValue =
  case d.kind
  of dAlias:
    cborMap(
      entry("def", cbor("alias")),
      entry("key", cbor(d.key)),
      entry("doc", u32(d.doc)),
      entry("type_name", cbor(d.typeName)),
      entry("local_stem", cbor(stem)),
      entry("aliased", cbor(d.aliased)),
      entry("needs", textList(d.needs)),
    )
  of dStruct, dChoice:
    var es = @[
      entry("def", cbor(if d.kind == dStruct: "struct" else: "choice")),
      entry("key", cbor(d.key)),
      entry("doc", u32(d.doc)),
      entry("path", pathValue(d.path)),
      entry("type_name", cbor(d.typeName)),
      entry("local_stem", cbor(stem)),
      entry("tag", cbor(d.tag)),
      entry("forward", cbor(d.forward)),
      entry("members", cborArray(d.members.mapIt(memberValue(it)))),
    ]
    if d.kind == dChoice:
      var cases: seq[CborValue]
      for i, (name, value) in d.cases:
        cases.add(
          cborMap(
            entry("name", cbor(name)),
            entry("label", cbor(labels[i])),
            entry("value", cbor(value)),
            entry("arm", u32(d.caseArms[i])),
          )
        )
      es.add(entry("kind_name", cbor(d.kindName)))
      es.add(entry("cases", cborArray(cases)))
    cborMap(es)

func bareErrorName(enumerator: string): Result[string, string] =
  ## [SPEC INTERFACE §5.2] A `logos_error_code_t` enumerator's bare error name:
  ## the kit's `ErrorCode` name of the code whose enumerator it is. The
  ## enumerators and values are read from the listing; two names come from
  ## §5.2's prose instead (`LOGOS_ERR_MODULE` is `MODULE_ERROR`,
  ## `LOGOS_ERR_TRANSPORT` is `TRANSPORT_ERROR`), typed in `ErrorCode` and
  ## covered by the text pin `bare-error-names`, so a re-pin shows a change.
  ## [IMPL] (DECISIONS G601; Fable's F7) `OK` for `LOGOS_OK`, which has no bare
  ## name, as `ErrorCode` names it.
  for code in ErrorCode:
    if code.cName == enumerator:
      return ok($code)
  err("the status enumerator " & enumerator & " is no code of the kit's")

proc statusEnumValue(common: SchemaModel): Result[CborValue, string] =
  ## [SPEC INTERFACE §2.1, §5.2] `logos.error_code` maps to the listing's fixed
  ## enum instead of a choice declaration. [IMPL] (DECISIONS G601) The common
  ## description's `enum` def names its arms as `logos_types.h` does: the
  ## enumerators are read from the pinned listing, never typed, and each
  ## selects the arm whose literal is its value.
  const name = "logos.error_code"
  let decl = common.find(name)
  if decl.isNone or decl.get.body.kind != snChoice:
    return err("the common schema's " & name & " is not a choice")
  let arms = decl.get.body.arms
  let lines = LogosTypesFixed.splitLines.mapIt(it.strip)
  let open = lines.find("typedef enum {")
  if open < 0:
    return err("the pinned listing declares no status enum")
  var close = open + 1
  while close < lines.len and not lines[close].startsWith("}"):
    inc close
  if close >= lines.len or lines[close] != "} logos_error_code_t;":
    return err("the pinned listing's status enum is not logos_error_code_t")
  var cases: seq[CborValue]
  var selected = newSeq[bool](arms.len)
  for l in lines[open + 1 ..< close]:
    let parts = l.strip(chars = {','} + Whitespace).split('=')
    if parts.len != 2:
      return err("the status enum line " & l & " is not NAME = value")
    let enumerator = parts[0].strip
    let value =
      try:
        parseBiggestUInt(parts[1].strip)
      except ValueError:
        return err("the status enumerator " & enumerator & " has no integer value")
    var arm = -1
    for i, a in arms:
      if a.kind == snLiteral and a.literal.kind in UnsignedKinds and
          a.literal.unsigned == value:
        arm = i
    if arm < 0 or selected[arm]:
      return err("the status enumerator " & enumerator & " selects no arm of its own")
    selected[arm] = true
    cases.add(
      cborMap(
        entry("name", cbor(enumerator)),
        entry("label", cbor(?bareErrorName(enumerator))),
        entry("value", cbor(value)),
        entry("arm", u32(arm)),
      )
    )
  if not selected.allIt(it):
    return err("an arm of " & name & " has no status enumerator")
  ok(
    cborMap(
      entry("def", cbor("enum")),
      entry("key", cbor(name)),
      entry("doc", u32(0)),
      entry("path", cborArray(newSeq[CborValue]())),
      entry("type_name", cbor("logos_error_code_t")),
      entry("local_stem", cbor(?localStem("logos_error_code_t", common))),
      entry("cases", cborArray(cases)),
    )
  )

func paramValue(p: CParamInfo): CborValue =
  var es = @[
    entry("name", cbor(p.name)),
    entry("ctype", cbor(p.ctype)),
    entry("role", cbor($p.role)),
  ]
  if p.arrayLen > 0:
    es.add(entry("array_size", cbor(p.arrayLen)))
  if p.role in {cpRequestMember, cpResponseMember}:
    es.add(entry("member", u32(p.member)))
  cborMap(es)

func declaringDoc(docs: seq[Contract], name: string): int =
  ## The document that declares `name`; namespaces are distinct in a set.
  for i, c in docs:
    if c.model.find(name).isSome:
      return i
  -1

proc headerParts(d: Described): Result[(CHeaderParts, string, seq[string]), string] =
  ## [SPEC INTERFACE §2] The header's declarations (`cHeaderParts`), its stem
  ## and the headers it is written with.
  if d.common:
    return ok((commonHeaderParts(), "logos", @["logos_types.h"]))
  let s = d.cSchemaSet
  let parts = ?cHeaderParts(s)
  ok((parts, s.headerName, @[s.headerName & "_types.h", "logos_types.h"]))

func symbolValue(s: (string, string)): CborValue =
  ## [SPEC INTERFACE §2.4, §2.6] A module binding's C symbol: (kind, name).
  cborMap(entry("kind", cbor(s[0])), entry("name", cbor(s[1])))

proc layoutValue(
    parts: CHeaderParts,
    stem: string,
    headers: seq[string],
    docs: seq[Contract],
    first: seq[CborValue],
): Result[CborValue, string] =
  ## [SPEC INTERFACE §2] The header's declarations; `first` are the defs before
  ## `cHeaderParts`' ones (the common description's status enum).
  var defs = first
  for k in parts.order:
    let d = parts.layout.defs.getOrDefault(k)
    if d.doc notin 0 ..< docs.len:
      return err("the C def " & k & " names no document")
    defs.add(
      defValue(d, ?localStem(d.typeName, docs[d.doc].model), ?caseLabelsOf(d, docs))
    )
  var halves: seq[CborValue]
  for name in toSeq(parts.layout.halves.keys).sorted:
    let doc = docs.declaringDoc(name)
    if doc < 0:
      return err("the method half " & name & " is declared by no document")
    halves.add(
      cborMap(
        entry("name", cbor(name)),
        entry("doc", u32(doc)),
        entry("local_stem", cbor(halfStem(name, docs[doc].model))),
        entry(
          "members",
          cborArray(parts.layout.halves.getOrDefault(name).mapIt(memberValue(it))),
        ),
      )
    )
  var methods: seq[CborValue]
  for i, m in parts.layout.methods:
    let p = parts.methods[i]
    var es = @[
      entry("component", cbor(m.component)),
      entry("name", cbor(m.methodName)),
      entry("bare", cbor(m.bare)),
      entry("request", cbor(m.request)),
      entry("response", cbor(m.response)),
      entry("doc", u32(docs.declaringDoc(m.methodName))),
      entry("fn_typedef", cbor(p.fnTypedef)),
      entry("params", cborArray(p.params.mapIt(paramValue(it)))),
    ]
    if p.call.len > 0:
      es.add(entry("call", cbor(p.call)))
    methods.add(cborMap(es))
  ok cborMap(
    entry("stem", cbor(stem)),
    entry("headers", textList(headers)),
    entry(
      "constraints",
      cborArray(
        parts.constraints.mapIt(
          cborMap(entry("name", cbor(it[0])), entry("aliased", cbor(it[1])))
        )
      ),
    ),
    entry("defs", cborArray(defs)),
    entry(
      "macros",
      cborArray(
        parts.macros.mapIt(
          cborMap(
            entry("name", cbor(it[0])),
            entry("doc", u32(it[1])),
            entry("value", cbor(it[2])),
          )
        )
      ),
    ),
    entry("halves", cborArray(halves)),
    entry("methods", cborArray(methods)),
    entry("module_constants", cborArray(parts.moduleConstants.mapIt(macroValue(it)))),
    entry("module_symbols", cborArray(parts.moduleSymbols.mapIt(symbolValue(it)))),
  )

proc surfaceValue(c: CallSurface): CborValue =
  var methods, events: seq[CborValue]
  for m in c.methods:
    methods.add(
      cborMap(
        entry("bare", cbor(m.bare)),
        entry("name", cbor(m.name)),
        entry("namespace", cbor(m.namespace)),
        entry("request", cbor(m.request)),
        entry("response", cbor(m.response)),
        entry("contract", digest(m.contract)),
        entry("doc", u32(m.doc)),
        entry("sensitive_request", cbor(m.sensitiveRequest)),
        entry("sensitive_response", cbor(m.sensitiveResponse)),
      )
    )
  for e in c.events:
    events.add(
      cborMap(
        entry("id", cbor(e.id)),
        entry("namespace", cbor(e.namespace)),
        entry("contract", digest(e.contract)),
        entry("doc", u32(e.doc)),
      )
    )
  cborMap(entry("methods", cborArray(methods)), entry("events", cborArray(events)))

func exportsOf(
    b: ModuleBinding, parts: CHeaderParts, live: bool
): seq[(string, string)] =
  ## [SPEC INTERFACE §2.4, §2.6] [DECISIONS G341] The C symbols the module
  ## exports as (kind, name), spelled as the header declares them and in the
  ## order the Nim kit lists them: the identity and lifecycle symbols,
  ## `_MODULE_apply_configuration` for live reconfiguration (CONFIG §8), then a
  ## provider's call-surface, free and dispatch symbols and its typed `_CALL_`
  ## functions. Not the deferred surface, which is each SDK's choice (G338;
  ## `async_api`).
  for s in parts.moduleSymbols:
    if s[0] in ["name", "init", "destroy"]:
      result.add(s)
  if live:
    result.add(
      (
        "apply_configuration",
        "logos_" & projectModule(b.module) & "_MODULE_apply_configuration",
      )
    )
  if b.isProvider:
    for s in parts.moduleSymbols:
      if s[0] in ["call_surface", "free", "dispatch"]:
        result.add(s)
    for c in parts.layout.calls:
      result.add(("call", c.symbol))

proc bindingValue(
    d: Described, b: ModuleBinding, parts: CHeaderParts
): Result[CborValue, string] =
  ## [SPEC INTERFACE §2.4, §2.6] The module binding: its names, its exports
  ## (`exportsOf`) and, for a provider, its call-surface descriptor.
  let moduleC = projectModule(b.module)
  let live = d.configuration.isSome and d.configuration.get.live
  let symbols = exportsOf(b, parts, live)
  var es = @[
    entry("module", cbor(b.module)),
    entry("module_c", cbor(moduleC)),
    entry("provider", cbor(b.isProvider)),
    entry("exports", cborArray(symbols.mapIt(symbolValue(it)))),
  ]
  if b.isProvider:
    es.add(entry("async_api", cbor("logos_" & moduleC & "_MODULE_async_api")))
    es.add(entry("call_surface", cbor(?callSurfaceDescriptor(b))))
    if b.acceptsAdmissionReference:
      es.add(entry("accepts_admission_reference", cbor(true)))
  ok(cborMap(es))

proc contextValue(): CborValue =
  let ctx = pinnedContext()
  cborMap(
    entry("spec_revision", cbor(SpecRevision)),
    entry("commitment_model", cbor(CommitmentModelId)),
    entry("hash_profile", cbor(HashProfileId)),
    entry("hash_suite", cbor(HashSuiteId)),
    entry("common_root", digest(ctx.commonRoot)),
    entry("c_mapping_revision", u32(CMappingRevision)),
    entry("c_context_markers", textList(contextMarkers())),
  )

func checkConfiguration(d: Described): Result[void, string] =
  ## A configuration schema goes with a module binding only (CONFIG §2).
  if d.configuration.isNone:
    return ok()
  if d.module.isNone:
    return err("a configuration schema without a module binding")
  checkConfiguration(d.configuration.get)

func checkAdmissionReference(d: Described): Result[void, string] =
  ## [SPEC INTERFACE §2.6] `accepts_admission_reference` applies only to a
  ## provider module binding.
  if not d.acceptsAdmissionReference:
    return ok()
  if d.module.isNone:
    return err("accepts_admission_reference without a module binding")
  let b = ?d.binding
  if not b.isProvider:
    return err("accepts_admission_reference requires a provider module binding")
  ok()

proc descriptionValue*(d: Described): Result[CborValue, string] =
  ## [IMPL] (DECISIONS G601) The description of `d`, unchecked.
  ?d.checkConfiguration
  ?d.checkAdmissionReference
  let ctx = pinnedContext()
  let docs = d.documents
  var refs: Refs
  for (name, _, subtree) in ctx.common:
    refs[refKey(ctx.commonRoot, subtree)] = (cbor("common"), name)
  for i, c in docs:
    for decl in c.model.declarations:
      if decl.kind != dkMethod:
        refs[refKey(c.root, declarationRoot(c.model, decl))] = (u32(i), decl.name)
  let (parts, stem, headers) = ?headerParts(d)
  var first: seq[CborValue]
  if d.common:
    # [SPEC INTERFACE §5.2] the listing declares the status enum first
    first.add(?statusEnumValue(d.primary.get.model))
  let layout = ?layoutValue(parts, stem, headers, docs, first)
  let constants = parts.docConstants
  let depCtx =
    if d.common:
      ctx
    else:
      dependencyContext(d.supporting, d.interfaces)
  var values: seq[CborValue]
  let exposed = (if d.primary.isSome: 1 else: 0) + d.interfaces.len
  for i, c in docs:
    let place =
      if d.primary.isSome and i == 0:
        "primary"
      elif i < exposed:
        "interface"
      elif i < exposed + d.supporting.len:
        "supporting"
      else:
        "extends"
    values.add(
      ?documentValue(
        c,
        place,
        depCtx,
        refs,
        if i < constants.len:
          constants[i]
        else:
          @[],
      )
    )
  let surface =
    if d.common:
      CallSurface()
    elif d.module.isSome:
      callSurface(?d.binding)
    else:
      callSurface(?d.contractSet)
  var es = @[
    entry("format", cbor(DescriptionFormat)),
    entry("version", cbor(DescriptionVersion)),
    entry("context", contextValue()),
    entry("system", cbor(d.system)),
    entry("documents", cborArray(values)),
    entry("surface", surfaceValue(surface)),
    entry("c", layout),
  ]
  if d.module.isSome:
    let b = ?d.binding
    let binding = ?bindingValue(d, b, parts)
    es.add(entry("binding", binding))
  if d.configuration.isSome:
    let c = d.configuration.get
    var common: Refs
    for (name, _, subtree) in ctx.common:
      common[refKey(ctx.commonRoot, subtree)] = (cbor("common"), name)
    let document = ?documentValue(c.set.primary, "supporting", ctx, common, @[])
    es.add(
      entry(
        "configuration",
        cborMap(
          entry("document", document),
          entry("root", cbor(c.root)),
          entry("live", cbor(c.live)),
        ),
      )
    )
  ok(cborMap(es))

proc describe*(d: Described): Result[seq[byte], string] =
  ## [IMPL] (DECISIONS G601) The description of `d` as `lcn-gen describe`
  ## writes it, checked against `description.cddl`: a function of `d`, the
  ## pins and the format version alone.
  let v = ?descriptionValue(d)
  ?checkFormat(v)
  ?checkNames(v)
  ok(encodeCbor(v))

# Reading ------------------------------------------------------------------------

func field(v: CborValue, key: string): CborValue =
  ## A field of a checked description: present wherever the schema requires it.
  v.lookup(key).get(nil)

func text(v: CborValue, key: string): string =
  let x = v.field(key)
  if x.isNil: "" else: x.text

func uintOf(v: CborValue, key: string): uint64 =
  let x = v.field(key)
  if x.isNil: 0 else: x.uint

func boolOf(v: CborValue, key: string): bool =
  let x = v.field(key)
  not x.isNil and x.kind == ckSimple and x.simple == SimpleTrue

func itemsOf(v: CborValue, key: string): seq[CborValue] =
  let x = v.field(key)
  if x.isNil:
    @[]
  else:
    x.items

func digestOf(v: CborValue): Digest =
  for i in 0 ..< min(DigestLen, v.bytes.len):
    result[i] = v.bytes[i]

func optText(v: CborValue, key: string): Opt[string] =
  let x = v.field(key)
  if x.isNil:
    Opt.none(string)
  else:
    Opt.some(x.text)

func scalarOf(s: string): Result[ScalarKind, string] =
  let k = parseScalarKind(s)
  if k.isNone:
    return err("unknown scalar kind " & s)
  ok(k.get)

func literalOf(v: CborValue): Result[ScalarData, string] =
  let k = ?scalarOf(v.text("scalar"))
  case k
  of skBool:
    ok(ScalarData(kind: skBool, boolean: v.boolOf("value_bool")))
  of UnsignedKinds:
    ok(ScalarData(kind: k, unsigned: v.uintOf("value_unsigned")))
  of SignedKinds:
    let x = v.field("value_signed")
    let s =
      if x.kind == ckUint:
        int64(x.uint)
      else:
        -1'i64 - int64(x.nint)
    ok(ScalarData(kind: k, signed: s))
  of skTstr:
    ok(ScalarData(kind: skTstr, text: v.text("value_text")))
  of skBstr:
    err("a byte-string literal")

type Pending = object
  ## A reference whose identity `readDescription` checks once every model is built.
  doc: int ## the document it is in
  node: SchemaNode
  target: CborValue ## its `document`

func nodeOf(
    v: CborValue, doc: int, pending: var seq[Pending]
): Result[SchemaNode, string] =
  ## [SPEC COMMITMENT §9.1] A schema node from a checked description node.
  case v.text("node")
  of "primitive":
    let scalar = ?scalarOf(v.text("scalar"))
    let n = SchemaNode(kind: snPrimitive, scalar: scalar)
    let size = v.field("size")
    if not size.isNil:
      n.size = Opt.some((size.uintOf("min"), size.uintOf("max")))
    ok(n)
  of "literal":
    let literal = ?literalOf(v.field("literal"))
    ok(SchemaNode(kind: snLiteral, literal: literal))
  of "map":
    var fields: seq[SchemaField]
    for f in v.itemsOf("fields"):
      let node = ?nodeOf(f.field("node"), doc, pending)
      fields.add(
        SchemaField(name: f.text("name"), optional: f.boolOf("optional"), node: node)
      )
    ok(SchemaNode(kind: snMap, fields: fields))
  of "list":
    let element = ?nodeOf(v.field("element"), doc, pending)
    ok(SchemaNode(kind: snList, element: element))
  of "tuple":
    var items: seq[SchemaNode]
    for x in v.itemsOf("items"):
      items.add(?nodeOf(x, doc, pending))
    ok(SchemaNode(kind: snTuple, items: items))
  of "choice":
    var arms: seq[SchemaNode]
    for x in v.itemsOf("arms"):
      arms.add(?nodeOf(x, doc, pending))
    ok(SchemaNode(kind: snChoice, arms: arms))
  of "local-reference":
    let n = SchemaNode(kind: snLocalRef, target: v.text("target"))
    pending.add(Pending(doc: doc, node: n))
    ok(n)
  of "imported-reference":
    let n = SchemaNode(
      kind: snImportedRef,
      imported: SchemaImport(
        root: digestOf(v.field("root")), subtree: digestOf(v.field("subtree"))
      ),
    )
    pending.add(
      Pending(
        doc: doc, node: n, target: cborArray(v.field("document"), v.field("target"))
      )
    )
    ok(n)
  else:
    err("unknown node kind")

func roleOf(s: string): Result[SchemaRole, string] =
  for r in SchemaRole:
    if $r == s:
      return ok(r)
  err("unknown document role " & s)

func declKindOf(s: string): Result[DeclKind, string] =
  for k in DeclKind:
    if $k == s:
      return ok(k)
  err("unknown declaration kind " & s)

proc modelOf(
    v: CborValue, doc: int, pending: var seq[Pending]
): Result[SchemaModel, string] =
  ## One document's model, built from the description alone: from the
  ## declarations, never from the source. Nothing about it is checked here.
  let role = ?roleOf(v.text("role"))
  var m = SchemaModel(
    modelId: v.text("model_id"),
    role: role,
    namespace: v.text("namespace"),
    moduleName: v.optText("module_name"),
  )
  for r in v.itemsOf("implements"):
    m.implemented.add(digestOf(r))
  for d in v.itemsOf("declarations"):
    let kind = ?declKindOf(d.text("kind"))
    if kind == dkMethod:
      m.declarations.add(
        Declaration(
          kind: dkMethod,
          name: d.text("name"),
          request: d.text("request"),
          response: d.text("response"),
          sensitiveRequest: d.boolOf("sensitive_request"),
          sensitiveResponse: d.boolOf("sensitive_response"),
        )
      )
    else:
      var decl = Declaration(kind: kind, name: d.text("name"))
      decl.body = ?nodeOf(d.field("body"), doc, pending)
      m.declarations.add(decl)
  ok(m)

proc documentModel*(v: CborValue): Result[SchemaModel, string] =
  ## [IMPL] (DECISIONS G1072) The model of one format-checked description
  ## document, rebuilt as `readDescription` rebuilds it, with nothing checked:
  ## for a tool that computes a changed document's roots again (the refused
  ## names' fixtures, `testing/badnames.nim`).
  var pending: seq[Pending]
  modelOf(v, 0, pending)

proc contractOf(
    v: CborValue, doc: int, pending: var seq[Pending]
): Result[Contract, string] =
  ## One document's contract, built from the description alone: its model
  ## from the declarations, never from the source.
  let m = ?modelOf(v, doc, pending)
  let root = digestOf(v.field("root"))
  # [SPEC COMMITMENT §9.1] The model is complete only if it has the root.
  if schemaRoot(m) != root:
    return err(
      "the document " & m.namespace & " does not have the root it carries: its model is " &
        toHex(schemaRoot(m)) & ", the description says " & toHex(root)
    )
  # [SPEC COMMITMENT §9.1] Each declaration's subtree root, which routes and a
  # configuration's commitment name (RUNTIME l.2926-2927; CONFIG l.70).
  for i, d in v.itemsOf("declarations"):
    if declarationRoot(m, m.declarations[i]) != digestOf(d.field("subtree")):
      return err(
        "the declaration " & m.declarations[i].name &
          " does not have the subtree root it carries"
      )
  ok(Contract(source: v.text("source"), model: m, root: root))

proc checkReferences(docs: seq[Contract], pending: seq[Pending]): Result[void, string] =
  ## Each reference names a declaration that has the identity it carries, and
  ## [SPEC COMMITMENT §3.1 step 6] (G6) the declaration is a named type: never
  ## a method, its request or response, or an event.
  let ctx = pinnedContext()
  for p in pending:
    let own = docs[p.doc]
    if p.node.kind == snLocalRef:
      let d = own.model.find(p.node.target)
      if d.isNone or d.get.kind != dkType:
        return
          err(own.model.namespace & ": a local reference to no type " & p.node.target)
      continue
    let (target, name) = (p.target.items[0], p.target.items[1].text)
    let i = p.node.imported
    if target.kind == ckText:
      var found = Opt.none(DeclKind)
      for (n, kind, subtree) in ctx.common:
        if n == name and subtree == i.subtree:
          found = Opt.some(kind)
      if found.isNone or i.root != ctx.commonRoot:
        return err(
          own.model.namespace & ": the common reference " & name &
            " does not have the identity it carries"
        )
      if found.get != dkType:
        return
          err(own.model.namespace & ": the common reference " & name & " is not a type")
      continue
    let t = int(target.uint)
    if t >= docs.len or docs[t].root != i.root:
      return
        err(own.model.namespace & ": a reference to " & name & " in no such document")
    let d = docs[t].model.find(name)
    if d.isNone or declarationRoot(docs[t].model, d.get) != i.subtree:
      return err(
        own.model.namespace & ": the reference to " & name &
          " does not have the identity it carries"
      )
    if d.get.kind != dkType:
      return err(own.model.namespace & ": the reference to " & name & " is not a type")
  ok()

proc checkContext(v: CborValue): Result[void, string] =
  ## The description was derived under this library's pins.
  let c = v.field("context")
  let ctx = pinnedContext()
  for (key, want) in [
    ("spec_revision", SpecRevision),
    ("commitment_model", CommitmentModelId),
    ("hash_profile", HashProfileId),
    ("hash_suite", HashSuiteId),
  ]:
    if c.text(key) != want:
      return err(
        "the description's context." & key & ": " & shown(c.text(key)) &
          " is not this SDK's pin " & shown(want)
      )
  if digestOf(c.field("common_root")) != ctx.commonRoot:
    return err("the description's common schema root is not the one this SDK pins")
  if c.uintOf("c_mapping_revision") != uint64(CMappingRevision):
    return err(
      "the description's C mapping revision is " & $c.uintOf("c_mapping_revision") &
        "; this SDK maps revision " & $CMappingRevision
    )
  ok()

proc checkRebuilt(m: SchemaModel, system: bool): Result[void, string] =
  ## [IMPL] (DECISIONS G1072) A model rebuilt from a description is one that
  ## contract acceptance makes and accepts: the shape construction gives it
  ## (COMMITMENT §3.1 steps 2-8; its bodies by `checkConstructed`), the
  ## reserved names (INTERFACE §1.3, which `checkSource` applies to a source's
  ## rules), and the naming rules and limits of `checkModel`. The pinned common
  ## schema is not checked here: its root is compared instead. It runs before
  ## anything is derived from the model (`descriptionValue`), which follows
  ## aliases to their end and reads every body's members.
  if m.modelId != CommitmentModelId:
    return err(
      "its model_id " & shown(m.modelId) & " is not the context's commitment_model " &
        shown(CommitmentModelId)
    )
  ?checkNamespace(m.namespace)
  var names: seq[string]
  for d in m.declarations:
    if d.kind != dkMethod:
      names.add(d.name)
  let ns = namespaceOf(names).valueOr:
    return err(error)
  if ns != m.namespace:
    return err("its declarations are not one segment below its namespace")
  for i in 1 ..< m.declarations.len:
    if m.declarations[i].name <= m.declarations[i - 1].name:
      return err("its declarations are not in canonical order")
  for d in m.declarations:
    ?checkQualifiedName(d.name)
    let kind =
      if m.role == srSupporting:
        dkType
      elif d.name.endsWith("_request"):
        dkRequest
      elif d.name.endsWith("_response"):
        dkResponse
      elif d.name.endsWith("_event"):
        dkEvent
      else:
        dkType
    if d.kind == dkMethod:
      let (req, resp) = (m.find(d.request), m.find(d.response))
      if m.role == srSupporting or d.request != d.name & "_request" or
          d.response != d.name & "_response" or req.isNone or req.get.kind != dkRequest or
          resp.isNone or resp.get.kind != dkResponse:
        return err("the method " & shown(d.name) & " is not its request and response")
      continue
    if d.kind != kind:
      return
        err("the declaration " & shown(d.name) & " is not of the kind its name gives")
    if d.kind in {dkRequest, dkResponse}:
      let base = d.name[0 ..< d.name.rfind('_')]
      let meth = m.find(base)
      if meth.isNone or meth.get.kind != dkMethod:
        return err("the declaration " & shown(d.name) & " has no method")
    # [SPEC INTERFACE §1.3]
    if d.name.isReservedName and not system:
      return err(shown(d.name) & " uses a reserved Logos name (INTERFACE §1.3)")
  ?checkModel(m, pinnedContext(), AcceptOptions(system: system))
  checkConstructed(m)

func firstDifference(a, b: CborValue): string =
  ## The path of the first place where `b` is not `a`, for an error: map
  ## fields by key, array items by index. The walk keeps its work on the heap.
  var work = @[(a, b, "")]
  while work.len > 0:
    let (x, y, path) = work.pop()
    if x.isNil or y.isNil or x.kind != y.kind:
      return path
    case x.kind
    of ckMap:
      if x.entries.len != y.entries.len:
        return path
      for i in countdown(x.entries.high, 0):
        let (k, vx) = x.entries[i]
        if k.kind != ckText:
          return path
        let at =
          if path.len == 0:
            k.text
          else:
            path & "." & k.text
        let vy = y.lookup(k.text)
        if vy.isNone:
          return at
        work.add((vx, vy.get, at))
    of ckArray:
      if x.items.len != y.items.len:
        return path
      for i in countdown(x.items.high, 0):
        work.add((x.items[i], y.items[i], path & "[" & $i & "]"))
    of ckTag:
      if x.tag != y.tag:
        return path
      work.add((x.content, y.content, path))
    else:
      if encodeCbor(x) != encodeCbor(y):
        return path
  ""

proc readDescription*(data: openArray[byte]): Result[(Described, CborValue), string] =
  ## [IMPL] (DECISIONS G601) The model a description describes, rebuilt from
  ## the description alone, and the checked description itself. The version is
  ## read before the schema check, so another version is refused by name.
  ## [IMPL] (DECISIONS G1072) Every text then follows its field's rule
  ## (`descnames`), and every rebuilt model is one contract acceptance accepts
  ## (`checkRebuilt`; `binding.module` is a module name): a name `describe`
  ## could not have written is refused before anything is derived from it. It
  ## ends by describing the model again: a description reads only if it is,
  ## byte for byte, what this library writes for that model, which checks every
  ## derived part (plans, encoding orders, surface, binding, C layout).
  let v = decodeCbor(data).valueOr:
    return err("not a binding description: " & $error)
  if v.kind != ckMap:
    return err("not a binding description")
  let format = v.field("format")
  if format.isNil or format.kind != ckText or format.text != DescriptionFormat:
    return err("not a binding description")
  let version = v.field("version")
  if version.isNil or version.kind != ckUint or version.uint != DescriptionVersion:
    return err(
      "a binding description of format version " &
        (if version.isNil or version.kind != ckUint: "?"
        else: $version.uint) & "; this SDK reads version " & $DescriptionVersion
    )
  ?checkFormat(v)
  ?checkContext(v)
  ?checkNames(v)
  var d = Described(system: v.boolOf("system"))
  var pending: seq[Pending]
  var docs: seq[Contract]
  var places: seq[string]
  let documents = v.itemsOf("documents")
  for i, x in documents:
    let c = ?contractOf(x, i, pending)
    # The pinned common schema alone is compared with its pin below.
    if not (documents.len == 1 and c.model.role == srCommon):
      checkRebuilt(c.model, d.system).isOkOr:
        return err(
          "the description's document " & $i & " (" & shown(c.model.namespace) & "): " &
            error
        )
    docs.add(c)
    places.add(x.text("place"))
  ?checkReferences(docs, pending)
  # [primary,] interfaces, supporting schemas, earlier contracts, in that order.
  const order = ["primary", "interface", "supporting", "extends"]
  for i, c in docs:
    if i > 0 and order.find(places[i]) < order.find(places[i - 1]):
      return err("the description's documents are out of order")
    case places[i]
    of "primary":
      if i != 0:
        return err("the primary document is not the first")
      d.primary = Opt.some(c)
    of "interface":
      d.interfaces.add(c)
    of "supporting":
      d.supporting.add(c)
    else:
      d.extends.add(c)
  if docs.len == 1 and docs[0].model.role == srCommon:
    if docs[0].root != pinnedContext().commonRoot:
      return err("a common schema that is not the pinned one")
    d.common = true
  let b = v.field("binding")
  if not b.isNil:
    # [SPEC RUNTIME §1.3; INTERFACE §1.3]
    if checkModuleName(b.text("module"), d.system).isErr:
      return err(
        "the description's binding.module: " & shown(b.text("module")) &
          " is not a module name"
      )
    d.module = Opt.some(b.text("module"))
    let adm = b.lookup("accepts_admission_reference")
    if adm.isSome:
      if adm.get.getBool != Opt.some(true):
        return err("the description's binding.accepts_admission_reference must be true")
      d.acceptsAdmissionReference = true
  let c = v.field("configuration")
  if not c.isNil:
    var own: seq[Pending]
    let doc = ?contractOf(c.field("document"), 0, own)
    # [SPEC CONFIG §2 l.62-66] accepted as an ordinary supporting schema
    checkRebuilt(doc.model, system = false).isOkOr:
      return err("the description's configuration document: " & error)
    ?checkReferences(@[doc], own)
    d.configuration = Opt.some(
      DescribedConfiguration(
        set: ContractSet(primary: doc, context: dependencyContext([])),
        root: c.text("root"),
        live: c.boolOf("live"),
      )
    )
  ?d.checkConfiguration
  ?d.checkAdmissionReference
  let again = ?descriptionValue(d)
  if encodeCbor(again) != @data:
    let at = firstDifference(again, v)
    return err(
      "the description is not the one this SDK writes for the model it carries " &
        "(a derived part differs, or its encoding is not deterministic)" &
        (if at.len > 0: ", first at " & at else: "")
    )
  ok((d, v))

proc recheckDescription*(data: openArray[byte]): Result[void, string] =
  ## [IMPL] (DECISIONS G601) `lcn-gen describe --check`: the description reads
  ## (`readDescription`), and the sources it carries, accepted again as
  ## `lcn-gen describe` accepts them, describe to the same bytes. It needs
  ## nothing beside the file, and it is the one check of each document's
  ## `source` against its model.
  let (d, _) = ?readDescription(data)
  if d.common:
    let pinned = ?describe(commonDescribed())
    if pinned != @data:
      return err("the description is not the pinned common schema's")
    return ok()
  let opts = AcceptOptions(system: d.system)
  let ifaces = d.interfaces.mapIt(it.source)
  let supp = d.supporting.mapIt(it.source)
  let earlier = d.extends.mapIt(it.source)
  var config = Opt.none(DescribedConfiguration)
  if d.configuration.isSome:
    let c = d.configuration.get
    config = Opt.some(?describedConfiguration(c.set.primary.source, c.root, c.live))
  var again: Described
  let own =
    d.primary.isSome and d.primary.get.model.role == srModule and
    d.primary.get.model.moduleName == d.module and earlier.len == 0
  if d.module.isSome and not own:
    let primary =
      if d.primary.isSome:
        Opt.some(d.primary.get.source)
      else:
        Opt.none(string)
    var b = acceptBinding(d.module.get, primary, ifaces, supp, opts, earlier).valueOr:
      return err("the sources it carries are not accepted: " & error)
    b.acceptsAdmissionReference = d.acceptsAdmissionReference
    again = described(b, d.system, config)
  else:
    let set = acceptContractSet(d.primary.get.source, ifaces, supp, opts).valueOr:
      return err("the sources it carries are not accepted: " & error)
    again = described(set, d.system, config, d.acceptsAdmissionReference)
  let bytes = ?describe(again)
  if bytes != @data:
    return
      err("the sources it carries do not describe to it: a source and its model differ")
  ok()

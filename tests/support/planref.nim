## The selection-plan construction of COMMITMENT §3.1 as common built it up to
## v0.1.12 (`commitment/choice.nim` at 0f4605a), kept as the reference model:
## the tree, built in full. DECISIONS G1073's check and walk are tested against
## it (`test_choice_plan.nim`). Exponential in the number of arms for some
## choices: give it small ones.

{.push raises: [].}

import std/[algorithm, sets, tables]
import logos_sdk_common/cbor
import logos_sdk_common/commitment

type
  ObsKind = enum
    obMajor
    obScalarIs
    obScalarOther
    obNonScalar
    obLength
    obLengthOther
    obNonArray
    obFieldAbsent
    obFieldIs
    obFieldOther
    obNonMap

  Obs = object
    ## One outcome of one test, as a question asked of a schema node: can it
    ## accept a value with this observed structure?
    kind: ObsKind
    major: uint8
    literal: CborValue
    literals: seq[CborValue]
    length: uint64
    lengths: seq[uint64]
    field: string

  Planner = object
    set: ptr SchemaSet
    memo: Table[string, bool]
    visiting: HashSet[string]

func key(v: CborValue): string =
  let b = encodeCbor(v)
  var k = newString(b.len)
  for i, x in b:
    k[i] = char(x)
  k

func contains(vs: seq[CborValue], v: CborValue): bool =
  let k = key(v)
  for x in vs:
    if key(x) == k:
      return true
  false

func acceptsOther(n: SchemaNode, literals: seq[CborValue]): bool =
  ## Whether the primitive accepts some scalar that is none of `literals`.
  var taken = 0'u64
  for l in literals:
    if n.primitiveAccepts(l):
      inc taken
  taken < n.capacity

# Structural questions --------------------------------------------------------------

func obsKey(o: Obs): string =
  var k = $o.kind & "|" & o.field & "|" & $o.major & "|" & $o.length
  if not o.literal.isNil:
    k.add("|" & key(o.literal))
  for l in o.literals:
    k.add("," & key(l))
  for n in o.lengths:
    k.add(";" & $n)
  k

func accepts(p: var Planner, doc: int, n: SchemaNode, o: Obs): bool

func follow(p: var Planner, doc: int, n: SchemaNode, o: Obs): bool =
  let target = p.set[].resolveRef(doc, n)
  if target.isNone:
    return true # nothing proves a rejection
  let (d, decl) = target.get
  let k = $d & "|" & decl.name & "|" & obsKey(o)
  if k in p.memo:
    return p.memo.getOrDefault(k)
  if k in p.visiting:
    return true # a reference cycle gives no finite outcome for this question
  p.visiting.incl(k)
  let r = p.accepts(d, decl.body, o)
  p.visiting.excl(k)
  p.memo[k] = r
  r

func fieldOf(n: SchemaNode, name: string): Opt[SchemaField] =
  for f in n.fields:
    if f.name == name:
      return Opt.some(f)
  Opt.none(SchemaField)

func accepts(p: var Planner, doc: int, n: SchemaNode, o: Obs): bool =
  ## [SPEC COMMITMENT §3.1] Whether `n` can accept a value with the observed
  ## structure; true unless the schema proves otherwise.
  case n.kind
  of snLocalRef, snImportedRef:
    return p.follow(doc, n, o)
  of snChoice:
    for a in n.arms:
      if p.accepts(doc, a, o):
        return true
    return false
  else:
    discard
  case o.kind
  of obMajor:
    case n.kind
    of snPrimitive:
      case n.scalar
      of skBool:
        o.major == 7
      of skUint8 .. skUint64:
        o.major == 0
      of skInt8 .. skInt64:
        o.major in {0'u8, 1}
      of skTstr:
        o.major == 3
      of skBstr:
        o.major == 2
    of snLiteral:
      o.major == majorOf(literalValue(n.literal))
    of snMap:
      o.major == 5
    else:
      o.major == 4
  of obScalarIs:
    case n.kind
    of snPrimitive:
      n.primitiveAccepts(o.literal)
    of snLiteral:
      key(literalValue(n.literal)) == key(o.literal)
    else:
      false
  of obScalarOther:
    case n.kind
    of snPrimitive:
      n.acceptsOther(o.literals)
    of snLiteral:
      literalValue(n.literal) notin o.literals
    else:
      false
  of obNonScalar:
    n.kind in {snMap, snList, snTuple}
  of obLength:
    (n.kind == snTuple and uint64(n.items.len) == o.length) or n.kind == snList
  of obLengthOther:
    (n.kind == snTuple and uint64(n.items.len) notin o.lengths) or n.kind == snList
  of obNonArray:
    n.kind notin {snList, snTuple}
  of obFieldAbsent:
    n.kind == snMap and (let f = n.fieldOf(o.field); f.isNone or f.get.optional)
  of obFieldIs:
    if n.kind != snMap or n.fieldOf(o.field).isNone:
      return false
    p.accepts(
      doc, n.fieldOf(o.field).get.node, Obs(kind: obScalarIs, literal: o.literal)
    )
  of obFieldOther:
    if n.kind != snMap or n.fieldOf(o.field).isNone:
      return false
    let f = n.fieldOf(o.field).get.node
    p.accepts(doc, f, Obs(kind: obScalarOther, literals: o.literals)) or
      p.accepts(doc, f, Obs(kind: obNonScalar))
  of obNonMap:
    n.kind != snMap

# What the candidate arms state at their top level ---------------------------------

type Facts = object
  literals: seq[CborValue]
  lengths: seq[uint64]
  fields: seq[string]

func collect(
    p: Planner,
    doc: int,
    n: SchemaNode,
    field: string,
    facts: var Facts,
    seen: var HashSet[string],
) =
  ## [IMPL-DECISION G9] Literals, tuple lengths and field names on the observed
  ## value itself, through references and nested choices. With `field` set, the
  ## literals of that field's value in each map.
  case n.kind
  of snLocalRef, snImportedRef:
    let t = p.set[].resolveRef(doc, n)
    if t.isSome:
      let (d, decl) = t.get
      if not seen.containsOrIncl($d & "|" & decl.name):
        p.collect(d, decl.body, field, facts, seen)
  of snChoice:
    for a in n.arms:
      p.collect(doc, a, field, facts, seen)
  of snLiteral:
    if field.len == 0:
      let v = literalValue(n.literal)
      if v notin facts.literals:
        facts.literals.add(v)
  of snTuple:
    if field.len == 0 and uint64(n.items.len) notin facts.lengths:
      facts.lengths.add(uint64(n.items.len))
  of snMap:
    if field.len == 0:
      for f in n.fields:
        if f.name notin facts.fields:
          facts.fields.add(f.name)
    else:
      let f = n.fieldOf(field)
      if f.isSome:
        var inner: HashSet[string]
        var sub: Facts
        p.collect(doc, f.get.node, "", sub, inner)
        for l in sub.literals:
          if l notin facts.literals:
            facts.literals.add(l)
  of snPrimitive, snList:
    discard

func facts(
    p: Planner, doc: int, arms: seq[SchemaNode], cands: seq[int], field = ""
): Facts =
  ## Outcomes are listed in a fixed order so the plan never depends on arm order.
  var
    seen: HashSet[string]
    f: Facts
  for i in cands:
    p.collect(doc, arms[i], field, f, seen)
  f.literals.sort(
    proc(a, b: CborValue): int =
      cmpBytes(encodeCbor(a), encodeCbor(b))
  )
  f.lengths.sort()
  f.fields.sort()
  f

# Plan construction -----------------------------------------------------------------

func outcomes(test: PlanTest, f: Facts, field: string): seq[(Outcome, Obs)] =
  var res: seq[(Outcome, Obs)]
  case test
  of ptMajorType:
    for m in 0'u8 .. 7'u8:
      res.add((Outcome(kind: ocMajor, major: m), Obs(kind: obMajor, major: m)))
  of ptScalarLiteral:
    for l in f.literals:
      res.add((Outcome(kind: ocLiteral, literal: l), Obs(kind: obScalarIs, literal: l)))
    res.add((Outcome(kind: ocOther), Obs(kind: obScalarOther, literals: f.literals)))
    res.add((Outcome(kind: ocNotApplicable), Obs(kind: obNonScalar)))
  of ptTupleLength:
    for n in f.lengths:
      res.add((Outcome(kind: ocLength, length: n), Obs(kind: obLength, length: n)))
    res.add((Outcome(kind: ocOther), Obs(kind: obLengthOther, lengths: f.lengths)))
    res.add((Outcome(kind: ocNotApplicable), Obs(kind: obNonArray)))
  of ptFieldLiteral:
    res.add((Outcome(kind: ocAbsent), Obs(kind: obFieldAbsent, field: field)))
    for l in f.literals:
      res.add(
        (
          Outcome(kind: ocLiteral, literal: l),
          Obs(kind: obFieldIs, field: field, literal: l),
        )
      )
    res.add(
      (
        Outcome(kind: ocOther),
        Obs(kind: obFieldOther, field: field, literals: f.literals),
      )
    )
    res.add((Outcome(kind: ocNotApplicable), Obs(kind: obNonMap)))
  res

func plan(
    p: var Planner, doc: int, arms: seq[SchemaNode], cands: seq[int]
): Opt[SelectionPlan] =
  if cands.len == 1:
    return Opt.some(SelectionPlan(leaf: true, arm: cands[0]))
  let top = p.facts(doc, arms, cands)
  var tests: seq[(PlanTest, string)] =
    @[(ptMajorType, ""), (ptScalarLiteral, ""), (ptTupleLength, "")]
  for f in top.fields:
    tests.add((ptFieldLiteral, f))
  for (test, field) in tests:
    let f =
      if test == ptFieldLiteral:
        p.facts(doc, arms, cands, field)
      else:
        top
    var split: seq[(Outcome, seq[int])]
    var progress = true
    for (outcome, obs) in outcomes(test, f, field):
      var kept: seq[int]
      for i in cands:
        if p.accepts(doc, arms[i], obs):
          kept.add(i)
      if kept.len == cands.len:
        progress = false
        break
      split.add((outcome, kept))
    if not progress:
      continue
    var node = SelectionPlan(leaf: false, test: test, field: field)
    for (outcome, kept) in split:
      if kept.len == 0:
        node.branches.add((outcome, SelectionPlan(nil)))
      else:
        let child = p.plan(doc, arms, kept)
        if child.isNone:
          return Opt.none(SelectionPlan)
        node.branches.add((outcome, child.get))
    return Opt.some(node)
  Opt.none(SelectionPlan)

func referencePlan*(s: SchemaSet, doc: int, n: SchemaNode): Opt[SelectionPlan] =
  ## [SPEC COMMITMENT §3.1] The plan tree, built as common v0.1.12 built it;
  ## none when no plan separates the arms.
  doAssert n.kind == snChoice
  var p = Planner(set: addr s)
  var all: seq[int]
  for i in 0 ..< n.arms.len:
    all.add(i)
  p.plan(doc, n.arms, all)

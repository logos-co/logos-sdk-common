## [IMPL-DECISION G1073] Comparing a choice's verdict, plan tree and selection
## with the reference model (`planref.nim`, the construction common v0.1.12
## built), and making values for a schema to compare selection on. Used by
## `test_choice_plan.nim` and by `choicescan.nim`, which runs the comparison
## over every contract below a directory.

import std/[random, sets]
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import ./planref

func planText*(p: SelectionPlan): string =
  ## A plan, every outcome and child kept, for comparing two plans.
  if p.isNil:
    return "-"
  if p.leaf:
    return "#" & $p.arm
  result = $p.test & "(" & p.field & ")["
  for (o, child) in p.branches:
    result.add($o.kind & ":")
    case o.kind
    of ocMajor:
      result.add($o.major)
    of ocLiteral:
      result.add(toDiag(o.literal))
    of ocLength:
      result.add($o.length)
    else:
      discard
    result.add("=" & planText(child) & ",")
  result.add("]")

proc agree*(
    s: SchemaSet, doc: int, n: SchemaNode, values: openArray[CborValue]
): (bool, string) =
  ## The verdict, the tree and the arm each value selects, by both ways: the
  ## reference construction and G1073's check, plan tree and selector (one
  ## prepared ahead in full, one built per value, and one whose root is
  ## compact wherever it can be: budget 0 and no table past it, G1073 item
  ## 11). Each selector selects with the call's cache (steps built for earlier
  ## values followed), with a new one (one step built, then the walk) and with
  ## one that keeps no step (the walk from the steps built ahead).
  let old = s.referencePlan(doc, n)
  var a = initAnalyzer()
  let an = a.analyze(s, doc, n)
  let v = an.verdict
  if old.isSome != (v == vValid):
    return (false, "verdict " & $v & ", reference " & $old.isSome)
  if old.isNone:
    return (true, "")
  let tree = an.planTree(1_000_000)
  if tree.isErr:
    return (false, "tree " & tree.error)
  if planText(tree.get) != planText(old.get):
    return (false, "tree\n" & planText(tree.get) & "\n" & planText(old.get))
  for (budget, ratio) in [(0, RootRatio), (PrepareBudget, RootRatio), (0, 0)]:
    var work = 0
    var b = initAnalyzer()
    let sel = b.prepare(s, doc, n, work, budget, ratio)
    var cache = initWalkCache()
    var keepsNone = initWalkCache(maxKept = 0)
    for x in values:
      let want = old.get.select(x)
      let got = sel.select(x, cache)
      var fresh = initWalkCache()
      let walked = sel.select(x, fresh)
      let unkept = sel.select(x, keepsNone)
      if want != got or want != walked or want != unkept:
        return (
          false,
          "budget " & $budget & ", ratio " & $ratio & ", value " & toDiag(x) & ": " &
            $got & ", walked " & $walked & ", unkept " & $unkept & ", reference " & $want,
        )
    if keepsNone.keptArms != 0:
      return (false, "a cache of no arms kept " & $keepsNone.keptArms)
  (true, "")

# Values for a schema ----------------------------------------------------------------

proc stray(r: var Rand): CborValue =
  ## A value of no particular shape.
  case r.rand(7)
  of 0:
    cbor(0'u64)
  of 1:
    cbor(-1'i64)
  of 2:
    cbor("a")
  of 3:
    cbor(true)
  of 4:
    cbor(@[byte(0)])
  of 5:
    cborArray(@[])
  of 6:
    cborMap(@[])
  else:
    cbor(70000'u64)

proc text(r: var Rand, lo, hi: uint64): string =
  let top = min(hi, lo + 3)
  let n = int(lo + uint64(r.rand(int(top - lo))))
  for _ in 0 ..< n:
    result.add(r.sample(['a', 'b', 'z']))

proc primitive(r: var Rand, n: SchemaNode): CborValue =
  let (lo, hi) =
    if n.size.isSome:
      n.size.get
    else:
      (0'u64, high(uint64))
  case n.scalar
  of skBool:
    cbor(r.rand(1) == 1)
  of skUint8 .. skUint64:
    let top =
      case n.scalar
      of skUint8:
        255'u64
      of skUint16:
        65535'u64
      of skUint32:
        4294967295'u64
      else:
        high(uint64)
    case r.rand(3)
    of 0:
      cbor(0'u64)
    of 1:
      cbor(top)
    of 2:
      cbor(
        if top < high(uint64):
          top + 1
        else:
          1'u64
      )
    else:
      cbor(uint64(r.rand(3)))
  of skInt8 .. skInt64:
    let top =
      case n.scalar
      of skInt8:
        127'i64
      of skInt16:
        32767'i64
      of skInt32:
        2147483647'i64
      else:
        high(int64)
    case r.rand(3)
    of 0:
      cbor(-1'i64)
    of 1:
      cbor(-top - 1)
    of 2:
      cbor(top)
    else:
      cbor(int64(r.rand(3)))
  of skTstr:
    cbor(r.text(lo, hi))
  of skBstr:
    var b: seq[byte]
    for c in r.text(lo, hi):
      b.add(byte(c))
    cbor(b)

proc valueFor*(
    r: var Rand, s: SchemaSet, doc: int, n: SchemaNode, depth = 6
): CborValue =
  ## A value for the node `n` of `s.docs[doc]`: mostly one it accepts, with now
  ## and then a field dropped or added, a wrong scalar or a value of another
  ## shape, so that selection sees near misses too.
  if r.rand(19) == 0:
    return r.stray()
  case n.kind
  of snPrimitive:
    r.primitive(n)
  of snLiteral:
    if r.rand(9) == 0:
      r.stray()
    else:
      literalValue(n.literal)
  of snMap:
    var es: seq[CborEntry]
    for f in n.fields:
      let keep =
        if f.optional:
          r.rand(1) == 0
        else:
          r.rand(24) > 0
      if keep and depth > 0:
        es.add((cbor(f.name), r.valueFor(s, doc, f.node, depth - 1)))
      elif keep:
        es.add((cbor(f.name), r.stray()))
    if r.rand(19) == 0:
      es.add((cbor("zz"), cbor(1'u64)))
    cborMap(es)
  of snList:
    var xs: seq[CborValue]
    if depth > 0:
      for _ in 0 ..< r.rand(2):
        xs.add(r.valueFor(s, doc, n.element, depth - 1))
    cborArray(xs)
  of snTuple:
    var xs: seq[CborValue]
    for x in n.items:
      xs.add(
        if depth > 0:
          r.valueFor(s, doc, x, depth - 1)
        else:
          r.stray()
      )
    if r.rand(19) == 0 and xs.len > 0:
      xs.setLen(xs.len - 1)
    elif r.rand(19) == 0:
      xs.add(cbor(0'u64))
    cborArray(xs)
  of snChoice:
    r.valueFor(s, doc, r.sample(n.arms), depth)
  of snLocalRef, snImportedRef:
    let t = s.resolveRef(doc, n)
    if t.isNone or depth <= 0:
      r.stray()
    else:
      r.valueFor(s, t.get[0], t.get[1].body, depth - 1)

# Every choice of a set ---------------------------------------------------------------

proc choicesOf*(s: SchemaSet, doc: int): seq[SchemaNode] =
  ## The choice nodes of the bodies of `s.docs[doc]`'s declarations, each once.
  var seen: HashSet[pointer]
  var found: seq[SchemaNode]
  proc walk(n: SchemaNode) =
    case n.kind
    of snMap:
      for f in n.fields:
        walk(f.node)
    of snList:
      walk(n.element)
    of snTuple:
      for x in n.items:
        walk(x)
    of snChoice:
      if not seen.containsOrIncl(cast[pointer](n)):
        found.add(n)
      for x in n.arms:
        walk(x)
    else:
      discard

  for d in s.docs[doc].declarations:
    if d.kind != dkMethod:
      walk(d.body)
  found

type ChoiceCheck* = object
  choices*: int ## choices compared
  valid*: int ## of them, valid by both ways
  values*: int ## values whose selection was compared
  failures*: seq[string]

proc checkChoices*(r: var Rand, s: SchemaSet, doc: int, perChoice = 60): ChoiceCheck =
  ## Every choice of `s.docs[doc]` compared with the reference model, on
  ## `perChoice` values made from the choice itself and from each of its arms.
  for n in s.choicesOf(doc):
    var values: seq[CborValue]
    for i in 0 ..< perChoice:
      values.add(r.valueFor(s, doc, n.arms[i mod n.arms.len]))
    let (same, why) = agree(s, doc, n, values)
    inc result.choices
    result.values += values.len
    var a = initAnalyzer()
    if a.analyze(s, doc, n).verdict == vValid:
      inc result.valid
    if not same:
      result.failures.add(toDiag(toCbor(n)) & ": " & why)

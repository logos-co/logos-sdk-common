## [IMPL-DECISION G1073] Choice validity by pairs and selection by walking the
## construction, against the reference model: the plan tree, built in full as
## common v0.1.12 built it (`support/planref.nim`).

import std/[algorithm, random, sequtils, strutils]
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/testing/testdirs
import ./support/[choicecheck, choicescan, planref]

# Random schemas --------------------------------------------------------------------

type Gen = object
  r: Rand
  decls: int ## the number of named types, demo.t0 .. demo.t<n-1>

const
  Fields = ["a", "b", "kind", "z"]
  Texts = ["a", "b", "x", ""]

proc prim(g: var Gen): SchemaNode =
  case g.r.rand(9)
  of 0:
    SchemaNode(kind: snPrimitive, scalar: skBool)
  of 1:
    SchemaNode(kind: snPrimitive, scalar: skUint8)
  of 2:
    SchemaNode(kind: snPrimitive, scalar: skUint64)
  of 3:
    SchemaNode(kind: snPrimitive, scalar: skInt8)
  of 4:
    SchemaNode(kind: snPrimitive, scalar: skTstr)
  of 5:
    SchemaNode(kind: snPrimitive, scalar: skBstr)
  of 6:
    SchemaNode(kind: snPrimitive, scalar: skTstr, size: Opt.some((0'u64, 1'u64)))
  of 7:
    SchemaNode(kind: snPrimitive, scalar: skBstr, size: Opt.some((1'u64, 1'u64)))
  of 8:
    SchemaNode(kind: snPrimitive, scalar: skInt64)
  else:
    SchemaNode(kind: snPrimitive, scalar: skUint16)

proc literal(g: var Gen): SchemaNode =
  let s =
    case g.r.rand(4)
    of 0:
      boolScalar(g.r.rand(1) == 1)
    of 1:
      uintScalar(skUint64, uint64(g.r.rand(3)))
    of 2:
      intScalar(skInt64, -int64(g.r.rand(2)) - 1)
    else:
      textScalar(g.r.sample(Texts))
  SchemaNode(kind: snLiteral, literal: s)

proc node(g: var Gen, depth: int): SchemaNode =
  let pick = g.r.rand(if depth <= 0: 3 else: 9)
  case pick
  of 0:
    g.prim()
  of 1:
    g.literal()
  of 2, 3:
    if g.decls == 0:
      g.literal()
    else:
      SchemaNode(kind: snLocalRef, target: "demo.t" & $g.r.rand(g.decls - 1))
  of 4, 5, 6:
    var m = SchemaNode(kind: snMap)
    var names = Fields.toSeq
    g.r.shuffle(names)
    for name in names[0 ..< g.r.rand(3)].sorted:
      m.fields.add(
        SchemaField(name: name, optional: g.r.rand(2) == 0, node: g.node(depth - 1))
      )
    m
  of 7:
    var t = SchemaNode(kind: snTuple)
    for _ in 0 ..< g.r.rand(2):
      t.items.add(g.node(depth - 1))
    t
  of 8:
    SchemaNode(kind: snList, element: g.node(depth - 1))
  else:
    var c = SchemaNode(kind: snChoice)
    for _ in 0 ..< 2 + g.r.rand(1):
      c.arms.add(g.node(depth - 1))
    c

proc model(g: var Gen, choice: SchemaNode): SchemaModel =
  result = SchemaModel(modelId: "logos-schema-v1", role: srModule, namespace: "demo")
  var decls: seq[Declaration]
  for i in 0 ..< g.decls:
    decls.add(Declaration(kind: dkType, name: "demo.t" & $i, body: g.node(2)))
  decls.add(Declaration(kind: dkType, name: "demo.u", body: choice))
  decls.sort(
    proc(a, b: Declaration): int =
      cmp(a.name, b.name)
  )
  result.declarations = decls

proc value(g: var Gen, depth: int): CborValue =
  case g.r.rand(if depth <= 0: 5 else: 8)
  of 0:
    cbor(uint64(g.r.rand(4)))
  of 1:
    cbor(-int64(g.r.rand(2)) - 1)
  of 2:
    cbor(g.r.sample(Texts))
  of 3:
    cbor(g.r.rand(1) == 1)
  of 4:
    cbor(@[byte(g.r.rand(2))])
  of 5:
    cbor(uint64(300))
  of 6, 7:
    var es: seq[CborEntry]
    var names = Fields.toSeq
    g.r.shuffle(names)
    for name in names[0 ..< g.r.rand(3)].sorted:
      es.add((cbor(name), g.value(depth - 1)))
    cborMap(es)
  else:
    var xs: seq[CborValue]
    for _ in 0 ..< g.r.rand(2):
      xs.add(g.value(depth - 1))
    cborArray(xs)

# Arms that share enumerations ------------------------------------------------------
#
# Fable's addendum A2.1: one to three fields whose literals most arms share, so
# that many values leave one kept path at the same step by different outcomes.

const SharedTexts = ["t0", "t1", "t2", "t3", "t4"]

type Shared = object
  fields: seq[string]
  enums: seq[seq[SchemaNode]] ## each field's literals

proc sharedChoice(g: var Gen, sh: var Shared): SchemaNode =
  ## Arms over two to four fields, often all of one enumeration, often
  ## optional: values that have few of the fields leave one kept path at
  ## different steps by the same outcome, and at one step by different ones.
  var names = Fields.toSeq
  g.r.shuffle(names)
  sh.fields = names[0 .. 1 + g.r.rand(2)].sorted
  sh.enums.setLen(0)
  let one = g.r.rand(1) == 0 # every field of one enumeration
  for x in 0 ..< sh.fields.len:
    if one and x > 0:
      sh.enums.add(sh.enums[0])
      continue
    var e: seq[SchemaNode]
    let text = one or g.r.rand(1) == 0
    for k in 0 ..< 2 + g.r.rand(3):
      let lit =
        if text:
          textScalar(SharedTexts[k])
        else:
          uintScalar(skUint64, uint64(k))
      e.add(SchemaNode(kind: snLiteral, literal: lit))
    sh.enums.add(e)
  result = SchemaNode(kind: snChoice)
  for _ in 0 ..< 3 + g.r.rand(5):
    var m = SchemaNode(kind: snMap)
    for x, f in sh.fields:
      if g.r.rand(4) == 0:
        continue # this arm lacks the field
      let e = sh.enums[x]
      var node: SchemaNode
      case g.r.rand(5)
      of 0:
        node = g.prim()
      of 1, 2:
        node = e[g.r.rand(e.high)]
      else:
        var c = SchemaNode(kind: snChoice)
        for lit in e:
          if g.r.rand(1) == 0:
            c.arms.add(lit)
        if c.arms.len == 0:
          c.arms.add(e[0])
        node = (if c.arms.len == 1: c.arms[0] else: c)
      m.fields.add(SchemaField(name: f, optional: g.r.rand(1) == 0, node: node))
    result.arms.add(m)

proc sharedValue(g: var Gen, sh: Shared): CborValue =
  if g.r.rand(9) == 0:
    return cbor(uint64(g.r.rand(4))) # not a map
  let skip = 1 + g.r.rand(2) # out of 4: values with few of the fields
  var es: seq[CborEntry]
  for x, f in sh.fields:
    if g.r.rand(3) < skip:
      continue
    let v =
      if g.r.rand(4) == 0:
        cbor(uint64(9)) # none of the literals
      else:
        literalValue(sh.enums[x][g.r.rand(sh.enums[x].high)].literal)
    es.add((cbor(f), v))
  cborMap(es)

suite "commitment: choices accepted and selected without the plan tree (DECISIONS G1073)":
  test "[IMPL-DECISION G1073] random choices with references and cycles: the same verdict, tree and arms as the reference":
    var g = Gen(r: initRand(1073))
    var (valid, invalid, rare) = (0, 0, 0)
    for round in 0 ..< 4000:
      g.decls = g.r.rand(3)
      var c = SchemaNode(kind: snChoice)
      for _ in 0 ..< 2 + g.r.rand(4):
        c.arms.add(g.node(2))
      let m = g.model(c)
      let s = schemaSetFor(m, pinnedContext())
      var values: seq[CborValue]
      for _ in 0 ..< 40:
        values.add(g.value(2))
      let (same, why) = agree(s, 0, c, values)
      if not same:
        checkpoint "round " & $round & ": " & why
        for d in m.declarations:
          checkpoint d.name & " = " & toDiag(toCbor(d.body))
      check same
      if not same:
        break
      var a = initAnalyzer()
      let an = a.analyze(s, 0, c)
      if s.referencePlan(0, c).isSome:
        inc valid
        if an.inseparablePairs > 0:
          inc rare
      else:
        inc invalid
    echo "  valid ", valid, ", invalid ", invalid, ", of the rare shape ", rare
    check valid > 300
    check invalid > 300

  test "[IMPL-DECISION G1073] random choices whose arms share enumerations: the same verdict, tree and arms as the reference":
    # Values leave the kept paths (spines) at one step by different outcomes
    # and at different steps by the same outcome, so a spine key without its
    # spine, step or outcome selects a wrong arm here (Fable's addendum A2.1).
    var g = Gen(r: initRand(2026))
    var sh: Shared
    var (valid, invalid) = (0, 0)
    for round in 0 ..< 6000:
      g.decls = 0
      let c = g.sharedChoice(sh)
      let m = g.model(c)
      let s = schemaSetFor(m, pinnedContext())
      var values: seq[CborValue]
      for _ in 0 ..< 60:
        values.add(g.sharedValue(sh))
      let (same, why) = agree(s, 0, c, values)
      if not same:
        checkpoint "round " & $round & ": " & why
        checkpoint "demo.u = " & toDiag(toCbor(c))
      check same
      if not same:
        break
      if s.referencePlan(0, c).isSome:
        inc valid
      else:
        inc invalid
    echo "  valid ", valid, ", invalid ", invalid
    check valid > 300

  test "[IMPL-DECISION G1073] the rare shape: arms only other arms' literals separate":
    # Arms like `{ a: tstr .size(0) }` and `{ a: tstr .size(1) }`, which only
    # another arm's literal `""` separates, or `{ a: bool }` and `{ a: tstr }`
    # with `a: true` and `a: false` in two more arms (G1073): the pair check
    # alone cannot decide; the search follows the construction.
    var g = Gen(r: initRand(73))
    var (valid, invalid, rare) = (0, 0, 0)
    let pool = [
      SchemaNode(kind: snPrimitive, scalar: skBool),
      SchemaNode(kind: snPrimitive, scalar: skTstr),
      SchemaNode(kind: snPrimitive, scalar: skTstr, size: Opt.some((0'u64, 0'u64))),
      SchemaNode(kind: snPrimitive, scalar: skTstr, size: Opt.some((1'u64, 1'u64))),
      SchemaNode(kind: snPrimitive, scalar: skTstr, size: Opt.some((0'u64, 1'u64))),
      SchemaNode(kind: snPrimitive, scalar: skBstr, size: Opt.some((0'u64, 0'u64))),
      SchemaNode(kind: snPrimitive, scalar: skBstr, size: Opt.some((1'u64, 1'u64))),
      SchemaNode(kind: snLiteral, literal: boolScalar(true)),
      SchemaNode(kind: snLiteral, literal: boolScalar(false)),
      SchemaNode(kind: snLiteral, literal: textScalar("a")),
      SchemaNode(kind: snLiteral, literal: textScalar("")),
      SchemaNode(kind: snLiteral, literal: bytesScalar([])),
      SchemaNode(kind: snPrimitive, scalar: skUint8),
    ]
    for round in 0 ..< 20000:
      g.decls = 0
      var c = SchemaNode(kind: snChoice)
      for _ in 0 ..< 3 + g.r.rand(3):
        var m = SchemaNode(kind: snMap)
        for name in ["a", "b"]:
          if name == "a" or g.r.rand(3) == 0:
            m.fields.add(
              SchemaField(
                name: name, optional: g.r.rand(4) == 0, node: g.r.sample(pool)
              )
            )
        c.arms.add(m)
      let m = g.model(c)
      let s = schemaSetFor(m, pinnedContext())
      var values: seq[CborValue]
      for _ in 0 ..< 30:
        var es: seq[CborEntry]
        for name in ["a", "b"]:
          if g.r.rand(3) > 0:
            es.add(
              (
                cbor(name),
                [
                  cbor(true),
                  cbor(false),
                  cbor("a"),
                  cbor(""),
                  cbor("zz"),
                  cbor(newSeq[byte]()),
                  cbor([7'u8]),
                  cbor(3'u64),
                ][g.r.rand(7)],
              )
            )
        values.add(cborMap(es))
      let (same, why) = agree(s, 0, c, values)
      if not same:
        checkpoint "round " & $round & ": " & why
        checkpoint toDiag(toCbor(c))
      check same
      if not same:
        break
      var a = initAnalyzer()
      let an = a.analyze(s, 0, c)
      if s.referencePlan(0, c).isSome:
        inc valid
        if an.inseparablePairs > 0:
          inc rare
      else:
        inc invalid
    echo "  valid ", valid, ", invalid ", invalid, ", of the rare shape ", rare
    check rare >= 50

  test "[IMPL-DECISION G1073] Fable's rare shape: bool and tstr, which the arms with true and false tell apart":
    for (src, valid) in [
      ("{a: bool, k: uint8} / {a: tstr, k: uint8} / {a: true} / {a: false}", true),
      # Without `false`, `{a: bool}` and `{a: tstr}` both keep `other` below `true`.
      ("{a: bool, k: uint8} / {a: tstr, k: uint8} / {a: true}", false),
    ]:
      checkpoint src
      let m = buildSchema("_module = \"demo_module\"\ndemo.u = " & src, pinnedContext())
      check m.isOk == valid
      if not valid:
        check "selection plan" in m.error
        continue
      let s = schemaSetFor(m.get, pinnedContext())
      let c = m.get.find("demo.u").get.body
      var a = initAnalyzer()
      let an = a.analyze(s, 0, c)
      check an.inseparablePairs == 1
      check an.verdict == vValid
      var g = Gen(r: initRand(1))
      var values: seq[CborValue]
      for _ in 0 ..< 200:
        values.add(g.r.valueFor(s, 0, c))
      check agree(s, 0, c, values)[0]

  test "[IMPL-DECISION G1073] the walk's kept paths: values that leave one path at the same step by different outcomes":
    # Past the steps built ahead (none, at budget 0), a call keeps the path a
    # map without the fields takes, and each value leaves it at its first
    # field there. These leave it at `a0` with `1` or `2`, each keeping two
    # arms, and then go on from different paths, kept for the call too.
    let src =
      "{a: uint8} / {a0: 1, x1: uint8} / {a0: 1, x2: uint8} / " &
      "{a0: 2, y1: uint8} / {a0: 2, y2: uint8}"
    let m = buildSchema("_module = \"demo_module\"\ndemo.u = " & src, pinnedContext())
    require m.isOk
    let s = schemaSetFor(m.get, pinnedContext())
    let c = m.get.find("demo.u").get.body
    func entry(k: string, v: CborValue): CborValue =
      cborMap(@[(cbor(k), v)])

    var values: seq[CborValue]
    for (x, y) in [(1'u64, "x1"), (2'u64, "y2"), (2'u64, "y1"), (1'u64, "x2")]:
      values.add(cborMap(@[(cbor("a0"), cbor(x)), (cbor(y), cbor(7'u64))]))
    values.add(
      @[
        entry("a0", cbor(1'u64)),
        entry("a0", cbor(2'u64)),
        entry("a0", cbor(3'u64)),
        entry("a0", cbor("1")),
        entry("y1", cbor(7'u64)),
        entry("a", cbor(7'u64)),
        cborMap(@[]),
        cbor(7'u64),
        cborMap(@[(cbor("a0"), cbor(2'u64)), (cbor("x1"), cbor(7'u64))]),
      ]
    )
    let (same, why) = agree(s, 0, c, values)
    checkpoint why
    check same

  test "[IMPL-DECISION G1073] the plan tree for describe: refused past its node cap, naming the choice":
    let m = buildSchema(
      "_module = \"demo_module\"\ndemo.u = {x: [\"a\" / \"b\" / \"c\"]}",
      pinnedContext(),
    )
    require m.isOk
    let s = schemaSetFor(m.get, pinnedContext())
    let c = m.get.find("demo.u").get.body.fields[0].node.items[0]
    # One scalar-literal node and three leaves.
    check s.planTree(0, c, maxNodes = 4).isOk
    let r = s.planTree(0, c, maxNodes = 3)
    check r.isErr
    if r.isErr:
      check r.error.startsWith("the choice at demo.u ")
      check ": its selection plan has more than 3 nodes, the description format's limit (DECISIONS G1073)" in
        r.error
      check "The contract is valid" in r.error
    check MaxPlanNodes == 4_096

  test "[IMPL-DECISION G1073] every contract of this repository: the same verdict, tree and arms as the reference":
    # The same comparison over every contract of the workspace's repositories
    # is `support/choicescan.nim` run on the workspace.
    let r = scan([sdkSrcDir()])
    echo "  files ",
      r.found, ", distinct ", r.unique, ", built ", r.built, ", choices ",
      r.check.choices, ", values ", r.check.values
    for f in r.check.failures:
      checkpoint f
    check r.check.failures.len == 0
    check r.built > 40
    check r.check.choices > 50

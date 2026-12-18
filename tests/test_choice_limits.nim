## [IMPL-DECISION G1073] Choices at the INTERFACE §5.3 limits (a 1 MiB document,
## 65,536 schema nodes), each accepted, prepared, validated and refused by
## `describe` within a time limit. Audit 430's CM-02 shape (every pair of arms
## told apart by a field one lacks and the other requires) took 43 s to accept
## at 18 arms with the plan tree, and twice as long per further arm.

import std/[algorithm, os, osproc, random, sequtils, strutils, times]
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/codegen/describe
import logos_sdk_common/iface/[accept, payload]
import logos_sdk_common/testing/hosttools

const
  MaxDocumentBytes = 1 shl 20 ## INTERFACE §5.3
  MaxNodes = 65_536 ## INTERFACE §5.3

func base36(k: int): string =
  const digits = "0123456789abcdefghijklmnopqrstuvwxyz"
  var k = k
  while true:
    result.insert($digits[k mod 36], 0)
    k = k div 36
    if k == 0:
      break

func pairName(a, b, arms: int, paired = false): string =
  ## With `paired`, the fields of the pairs (1, 2), (3, 4) ... come first in
  ## canonical order.
  if paired and a mod 2 == 1 and b == a + 1:
    "a" & base36(a)
  else:
    "p" & base36(a * arms + b)

func scanShape(groups, perGroup: int, paired = false): string =
  ## Audit 430's CM-02 contract: in each group, for every pair a < b of its
  ## arms, a field absent from arm a, required in arm b and optional in every
  ## other arm of the group. A field `g` tells the groups apart.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
  for g in 0 ..< groups:
    for i in 0 ..< perGroup:
      result.add(if g == 0 and i == 0: "  {" else: "  / {")
      if groups > 1:
        result.add(" g: " & $g & ",")
      for a in 0 ..< perGroup:
        for b in a + 1 ..< perGroup:
          if a == i:
            continue
          result.add(if b == i: " " else: " ? ")
          result.add(pairName(a, b, perGroup, paired) & ": bool,")
      result.add(" }\n")

func rareShape(perGroup: int): string =
  ## `scanShape(1, perGroup, paired = true)` with arm 0 three times over:
  ## `{ r: tstr .size 0 }` and `{ r: tstr .size 1 }`, which only the third's
  ## literal `r: ""` tells apart, and `{ r: "", s: bool }`. The construction
  ## first takes the pairs (1, 2), (3, 4) ... one after the other, dropping one
  ## arm of each: 2^24 arm sets, every one holding the three. Deciding the
  ## choice follows it into them, and stops at 65,536.
  let arms = scanShape(1, perGroup, paired = true).splitLines
  for line in arms:
    if line.startsWith("  {"):
      let body = line[3 .. ^3]
      result.add("  { r: tstr .size 0," & body & "}\n")
      result.add("  / { r: tstr .size 1," & body & "}\n")
      result.add("  / { r: \"\", s: bool," & body & "}\n")
    else:
      result.add(line & "\n")

func workArm(fields: string, at = -1, value = 0): string =
  ## An arm of `workShape`: the twelve fields, `uint8` except `at`, which holds
  ## the literal `value`, then `fields`.
  result = "{"
  for f in 0 ..< 12:
    result.add(" a" & intToStr(f, 2) & ": ")
    result.add(
      if f == at:
        $value
      else:
        "uint8"
    )
    result.add(",")
  result.add(fields & " }")

func workShape(textArms: int): string =
  ## Fable's shape (the review of G1073, §2.2), every field required:
  ## - twelve fields `a00` .. `a11`, `uint8` in every arm except as below;
  ## - four arms for the rare shape: `z00: bool` and `z00: tstr`, each with
  ##   `z01: uint8`, then `z00: true` and `z00: false`;
  ## - for each `aNN`, two arms with the literals 1 and 2 there, each with its
  ##   own text literal in `z02`;
  ## - `textArms` arms, each with its own text literal in `z00`.
  ## The twelve fields come first and give 3^12 arm sets, each holding the
  ## rare pair, and a step on one tests every text literal on every arm.
  var arms = @[
    workArm(" z00: bool, z01: uint8"),
    workArm(" z00: tstr, z01: uint8"),
    workArm(" z00: true"),
    workArm(" z00: false"),
  ]
  for f in 0 ..< 12:
    for v in 1 .. 2:
      arms.add(workArm(" z02: \"l" & $(2 * f + v) & "\"", f, v))
  for t in 0 ..< textArms:
    arms.add(workArm(" z00: \"t" & $t & "\""))
  "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n  " &
    arms.join("\n  / ") & "\n"

func scanValue(groups, perGroup, group, arm: int): CborValue =
  ## A value of arm `arm` of group `group`: its required fields only.
  var es: seq[CborEntry]
  if groups > 1:
    es.add((cbor("g"), cbor(uint64(group))))
  for a in 0 ..< arm:
    es.add((cbor(pairName(a, arm, perGroup)), cbor(true)))
  cborMap(es)

func literalShape(n: int): string =
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { c: demo.color }\n\ndemo.color =\n")
  for i in 0 ..< n:
    result.add(if i == 0: "  \"l" else: "  / \"l")
    result.add($i & "\"\n")

func kindShape(n: int): string =
  ## `n` maps, each with a `kind` literal and eleven more fields.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
  for i in 0 ..< n:
    result.add(if i == 0: "  { kind: \"k" else: "  / { kind: \"k")
    result.add($i & "\"")
    for f in "abcdefghijk":
      result.add(", " & f & ": uint8")
    result.add(" }\n")

func kindValue(i: int): CborValue =
  var es = @[(cbor("kind"), cbor("k" & $i))]
  for f in "abcdefghijk":
    es.add((cbor($f), cbor(uint64(i mod 256))))
  cborMap(es)

func chainShape(n: int): string =
  ## Fable's shape (the review of G1073, §4 item 1): `n` arms of one field
  ## each, `{ f00000: uint8 } / { f00001: uint8 } / ...`. Each step of the
  ## construction drops one arm.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
  for i in 0 ..< n:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" f" & intToStr(i, 5) & ": uint8 }\n")

func chainListShape(n: int): string =
  ## A list of `chainShape(n)`'s choice: `{ v: [* demo.c] }`.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: [* demo.c] }\n\ndemo.c =\n")
  for i in 0 ..< n:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" f" & intToStr(i, 5) & ": uint8 }\n")

func aliasShape(n: int): string =
  ## Fable's shape (the review of G1073, §4 item 6): a list of `demo.a0`, and
  ## `n` aliases `demo.a0 = demo.a1`, ... ending at `uint32`.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: [* demo.a0] }\n\n")
  for i in 0 ..< n:
    result.add("demo.a" & base36(i) & " = ")
    result.add(
      if i + 1 < n:
        "demo.a" & base36(i + 1) & "\n"
      else:
        "uint32\n"
    )

func enumeration(name: string, n: int): string =
  ## `name = 0 / 1 / ... / n-1`.
  result = name & " =\n"
  for i in 0 ..< n:
    result.add(if i == 0: "  " else: "  / ")
    result.add($i & "\n")
  result.add("\n")

func enumFieldShape(arms, lits: int): string =
  ## Fable's addendum A3.1, first shape, as a list: `{ v: [* demo.c] }`, where
  ## `demo.c` has `arms` arms `{ fNNNNN: demo.e }` and `demo.e` `lits`
  ## literals.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: [* demo.c] }\n\ndemo.c =\n")
  for i in 0 ..< arms:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" f" & intToStr(i, 5) & ": demo.e }\n")
  result.add("\n" & enumeration("demo.e", lits))

func sharedEnumShape(arms, lits: int): string =
  ## Fable's addendum A3.1, second shape: `arms` arms `{ a: demo.e, fNNNNN:
  ## uint8 }` and one with `a: demo.e` and every `? fNNNNN: "x"`; `demo.e` has
  ## `lits` literals. Every pair shares `demo.e`'s list.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
  for i in 0 ..< arms:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" a: demo.e, f" & intToStr(i, 5) & ": uint8 }\n")
  result.add("  / { a: demo.e")
  for i in 0 ..< arms:
    result.add(", ? f" & intToStr(i, 5) & ": \"x\"")
  result.add(" }\n\n" & enumeration("demo.e", lits))

func declChainShape(n: int): string =
  ## Fable's addendum A3.1, third shape: `n` declarations `demo.cN = demo.cN+1
  ## / { fN: uint8 }`. Each choice's first arm reaches every later map.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: demo.c00000 }\n\n")
  for i in 0 ..< n:
    let me = "demo.c" & intToStr(i, 5)
    if i + 1 < n:
      result.add(me & " = demo.c" & intToStr(i + 1, 5) & " / { f" & intToStr(i, 5))
      result.add(": uint8 }\n")
    else:
      result.add(me & " = { f" & intToStr(i, 5) & ": uint8 } / { g: uint8 }\n")

func spineShape(d: int): string =
  ## Arms `A_t`, `{ ? y00 .. y(t-1): demo.bit, z: t }`, and `B_t`, every field
  ## `demo.bit` and only `yt` required, `z: 100 + t`. A map-field step at `yj`
  ## drops `B_j` when the field is absent and the arms without it when
  ## present, so a value takes a chain of spines, one per field it has, and
  ## values with different fields take different chains.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.bit = 0 / 1\n\ndemo.go_request =\n")
  for t in 0 .. d:
    result.add(if t == 0: "  {" else: "  / {")
    for k in 0 ..< t:
      result.add(" ? y" & intToStr(k, 2) & ": demo.bit,")
    result.add(" z: " & $t & " }\n")
    if t < d:
      result.add("  / {")
      for k in 0 ..< d:
        result.add((if k == t: " y" else: " ? y") & intToStr(k, 2) & ": demo.bit,")
      result.add(" z: " & $(100 + t) & " }\n")

func anyTextShape(literals, textArms: int): string =
  ## Fable's item 11 review, "a related cost": two choices `demo.b1` and
  ## `demo.b2` of the same arms, `uint8`, `{ f: demo.e }`, `{ f: demo.g }`
  ## (two text enumerations of `literals` / 2 each) and `textArms` maps `{ f:
  ## tstr, g: "kNNNN" }`, the second in a list. Below the major-type root,
  ## the map-field step at `f` lists every text arm for every literal. The
  ## first choice's spends the prepared set's budget, so the second has only
  ## its root built ahead.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: [* demo.b1], w: [* demo.b2] }\n\n")
  for (name, prefix) in [("demo.e", "e"), ("demo.g", "g")]:
    result.add(name & " =\n")
    for i in 0 ..< literals div 2:
      result.add((if i == 0: "  \"" else: "  / \"") & prefix & $i & "\"\n")
    result.add("\n")
  result.add("demo.x = { f: demo.e }\n\ndemo.z = { f: demo.g }\n\n")
  var arms = "uint8 / demo.x / demo.z"
  for i in 0 ..< textArms:
    let a = "demo.a" & intToStr(i, 4)
    result.add(a & " = { f: tstr, g: \"k" & intToStr(i, 4) & "\" }\n\n")
    arms.add(" / " & a)
  result.add("demo.b1 = " & arms & "\n\ndemo.b2 = " & arms & "\n")

func taggedUnionShape(variants, choices: int): string =
  ## Fable's second addendum B2: a union `demo.ev` of `variants` maps `{ kind:
  ## "kN", p0: tstr, p1: tstr, p2: tstr }`, an arm of each of `choices`
  ## fields `fNNNNN: demo.ev / { status: "unavailable", code: tstr }`.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = {")
  for i in 0 ..< choices:
    result.add((if i == 0: " " else: ", ") & "f" & intToStr(i, 5))
    result.add(": demo.ev / { status: \"unavailable\", code: tstr }")
  result.add(" }\n\ndemo.ev =\n")
  for i in 0 ..< variants:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" kind: \"k" & $i & "\", p0: tstr, p1: tstr, p2: tstr }\n")

func openArmShape(chain, arms, lits: int): string =
  ## Fable's second addendum B3: a list `{ v: [* demo.c] }`, where `demo.c`
  ## has arms `{ a: uint8 }`, `{ b: tstr, g: uint8 }` (open: any text),
  ## `{ b: 7, h: uint8 }` and `arms` arms `{ b: demo.eNNNNN, fNNNNN: uint8
  ## }`, each `demo.eNNNNN` an alias of `demo.e`, which has `lits` literals:
  ## each arm's value is a closure of its own. A choice of `chain` one-field
  ## arms comes first and spends the prepared set's budget, so that
  ## `demo.c`'s steps below its root are built per call.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.a_chain =\n"
  for i in 0 ..< chain:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" x" & intToStr(i, 5) & ": uint8 }\n")
  result.add("\ndemo.go_request = { v: [* demo.c] }\n\ndemo.c =\n")
  result.add("  { a: uint8 }\n  / { b: tstr, g: uint8 }\n  / { b: 7, h: uint8 }\n")
  for i in 0 ..< arms:
    result.add("  / { b: demo.e" & intToStr(i, 5) & ", f" & intToStr(i, 5))
    result.add(": uint8 }\n")
  for i in 0 ..< arms:
    result.add("\ndemo.e" & intToStr(i, 5) & " = demo.e\n")
  result.add("\n" & enumeration("demo.e", lits))

func primitiveShape(lits, maps, arms: int): string =
  ## Fable's second addendum B4: `demo.e`, `lits` text literals, declared
  ## first; `demo.x`, `maps` maps `{ k: "kNNNN", a0 .. a4: tstr .size N }`
  ## with N their own, and one more with `k: "xlast"`, `demo.e`'s last
  ## literal in `a0` .. `a3`, another size in `a4` and `arms` optional fields
  ## `gNNNN: bool`; `demo.c`, `demo.x` and `arms` arms `{ a0 .. a4: demo.e,
  ## gNNNN: bool, ? k: tstr }`. Each pair of `demo.x` and another arm tries
  ## `maps` primitives for each literal of five fields.
  let last = "\"e" & intToStr(lits - 1, 4) & "\""
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.e =\n"
  for i in 0 ..< lits:
    result.add((if i == 0: "  " else: "  / ") & "\"e" & intToStr(i, 4) & "\"\n")
  result.add("\ndemo.go_request = { v: demo.c }\n\ndemo.c =\n  demo.x\n")
  for i in 0 ..< arms:
    result.add("  / { a0: demo.e, a1: demo.e, a2: demo.e, a3: demo.e, a4: demo.e, g")
    result.add(intToStr(i, 4) & ": bool, ? k: tstr }\n")
  result.add("\ndemo.x =\n")
  for i in 0 ..< maps:
    let t = "tstr .size " & $(6 + i)
    result.add(if i == 0: "  {" else: "  / {")
    result.add(
      " k: \"k" & intToStr(i, 4) & "\", a0: " & t & ", a1: " & t & ", a2: " & t
    )
    result.add(", a3: " & t & ", a4: " & t & " }\n")
  result.add("  / { k: \"xlast\", a0: " & last & ", a1: " & last & ", a2: " & last)
  result.add(", a3: " & last & ", a4: tstr .size " & $(6 + maps))
  for i in 0 ..< arms:
    result.add(", ? g" & intToStr(i, 4) & ": bool")
  result.add(" }\n")

func referenceShape(n: int): string =
  ## A contract with no choice: a request of `n` fields, each a map of its
  ## own (104 KB at 1,000).
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request = {"
  for i in 0 ..< n:
    let k = intToStr(i, 5)
    result.add((if i == 0: " " else: ", ") & "r" & k & ": demo.t" & k)
  result.add(" }\n")
  for i in 0 ..< n:
    let k = intToStr(i, 5)
    result.add(
      "\ndemo.t" & k & " = { a" & k & ": uint8, b" & k & ": tstr .size (1..64)"
    )
    result.add(", ? c" & k & ": [* uint16] }\n")

func deterministic(v: CborValue): seq[byte] =
  ## `v` with its map keys in deterministic order (RFC 8949 §4.2.1).
  if v.kind != ckMap:
    return encodeCbor(v)
  var es = v.entries
  es.sort(
    proc(x, y: CborEntry): int =
      cmp(encodedKey(x[0]), encodedKey(y[0]))
  )
  encodeCbor(cborMap(es))

proc seconds(t0: float): float =
  ## The processor time this thread took since `t0`, a `cpuTime()` reading
  ## (on Windows, where C's `clock` is the wall clock, the time since `t0`).
  ## Other processes on a loaded machine do not count.
  cpuTime() - t0

proc plannedNow(s: SchemaSet): PlannedSet =
  ## `planned` with every document's node identities already computed, as
  ## `planned` did before DECISIONS G1076: the bounds below time each call,
  ## not the set's one-time preparation, which a first commitment now pays.
  ## How long that took is printed.
  result = planned(s)
  let t0 = cpuTime()
  for d in 0 ..< s.docs.len:
    for x in s.docs[d].declarations:
      if x.kind != dkMethod:
        discard result.identityAt(d, x.body) # computes the whole document's
        break
  echo "  identities computed in ", seconds(t0).formatFloat(ffDecimal, 3), " s"

# Item 11's shapes ------------------------------------------------------------------

const Head = "_module = \"demo_module\"\n\ndemo.go_response = {}\n"

func enumeration(name, prefix: string, n: int): string =
  result = "demo." & name & " = "
  for i in 0 ..< n:
    result.add((if i > 0: " / " else: "") & "\"" & prefix & base36(i) & "\"")
  result.add("\n")

func request(fields: openArray[string]): string =
  "demo.go_request = {" & fields.join(", ") & "}\n"

func item11Shape(kind: string, a: openArray[int]): string =
  ## [IMPL-DECISION G1073 item 11] Fable's shapes for the prepared set's memory
  ## (`tier5-plans/fable-checks/item11-shapes-2.py`, the same text).
  case kind
  of "b6", "scalar": # L literals in each of two enumerations, C choices over them
    let (L, C) = (a[0], a[1])
    result = Head & enumeration("e", "e", L) & enumeration("g", "g", L)
    var fs: seq[string]
    if kind == "b6":
      result.add("demo.x = {a: demo.e, b: bool}\ndemo.y = {a: demo.g, c: bool}\n")
      for i in 0 ..< C:
        fs.add("c" & base36(i) & ": demo.x / demo.y")
    else:
      for i in 0 ..< C:
        fs.add("c" & base36(i) & ": demo.e / demo.g")
    result.add(request(fs))
  of "wide", "widechild": # L literals in all, Y arms that take any text, C choices
    let (L, Y, C) = (a[0], a[1], a[2])
    result =
      Head & enumeration("e", "e", L div 2) & enumeration("g", "g", L - L div 2) &
      "demo.x = {f: demo.e}\ndemo.z = {f: demo.g}\n"
    var arms = (if kind == "widechild": @["uint8"] else: @[]) & @["demo.x", "demo.z"]
    for i in 0 ..< Y:
      result.add("demo.a" & base36(i) & " = {f: tstr, g: \"" & base36(i) & "\"}\n")
      arms.add("demo.a" & base36(i))
    var fs: seq[string]
    for i in 0 ..< C:
      fs.add("c" & base36(i) & ": " & arms.join(" / "))
    result.add(request(fs))
  of "tuple": # lengths 1 .. N, odd ones in one arm, even ones in the other; C choices
    let (N, C) = (a[0], a[1])
    func t(n: int): string =
      "[" & repeat("bool, ", n - 1) & "bool]"
    var odd, even: seq[string]
    for n in 1 .. N:
      if n mod 2 == 1:
        odd.add(t(n))
      else:
        even.add(t(n))
    result =
      Head & "demo.t = " & odd.join(" / ") & "\ndemo.u = " & even.join(" / ") & "\n"
    var fs: seq[string]
    for i in 0 ..< C:
      fs.add("c" & base36(i) & ": demo.t / demo.u")
    result.add(request(fs))
  of "scan": # C choices of the same P arms, by reference: a field for every pair
    let (P, C) = (a[0], a[1])
    result = Head
    for i in 0 ..< P:
      var fs: seq[string]
      for x in 0 ..< P:
        for y in x + 1 ..< P:
          if x != i:
            fs.add((if y == i: "" else: "? ") & "p" & base36(x * P + y) & ": bool")
      result.add("demo.s" & base36(i) & " = {" & fs.join(", ") & "}\n")
    var arms: seq[string]
    for j in 0 ..< P:
      arms.add("demo.s" & base36(j))
    var fs: seq[string]
    for i in 0 ..< C:
      fs.add("c" & base36(i) & ": " & arms.join(" / "))
    result.add(request(fs))
  of "scan2": # `scan`, each arm a choice of M maps of the same fields
    let (P, C, M) = (a[0], a[1], a[2])
    result = Head
    for i in 0 ..< P:
      var fs: seq[string]
      for x in 0 ..< P:
        for y in x + 1 ..< P:
          if x != i:
            fs.add((if y == i: "" else: "? ") & "p" & base36(x * P + y) & ": bool")
      var maps: seq[string]
      for m in 0 ..< M:
        result.add(
          "demo.s" & base36(i) & "m" & $m & " = {" & fs.join(", ") & ", k" & $m &
            ": bool}\n"
        )
        maps.add("demo.s" & base36(i) & "m" & $m)
      result.add("demo.s" & base36(i) & " = " & maps.join(" / ") & "\n")
    var arms: seq[string]
    for j in 0 ..< P:
      arms.add("demo.s" & base36(j))
    var fs: seq[string]
    for i in 0 ..< C:
      fs.add("c" & base36(i) & ": " & arms.join(" / "))
    result.add(request(fs))
  of "tag": # two choices `uint8 / {f: "a0"} / ...` of N arms; the second in a list
    let N = a[0]
    result = Head
    for c in ["a", "b"]:
      var arms = @["uint8"]
      for i in 0 ..< N:
        arms.add("{f: \"" & c & base36(i) & "\"}")
      result.add("demo." & c & " = " & arms.join(" / ") & "\n")
    result.add(request(["v: [* demo.a]", "w: [* demo.b]"]))
  of "prof2":
    # B choices of 14 one-field arms, then C three-arm choices, one arm of F fields
    let (F, C, B) = (a[0], a[1], a[2])
    var zs: seq[string]
    for i in 0 ..< F:
      zs.add("z" & base36(i) & ": bool")
    result =
      Head & "demo.p = {a: bool}\ndemo.q = {b: bool}\ndemo.r = {" & zs.join(", ") & "}\n"
    var many: seq[string]
    for i in 0 ..< 14:
      result.add("demo.s" & base36(i) & " = {s" & base36(i) & ": bool}\n")
      many.add("demo.s" & base36(i))
    var fs: seq[string]
    for i in 0 ..< B:
      fs.add("a" & base36(i) & ": " & many.join(" / "))
    for i in 0 ..< C:
      fs.add("c" & base36(i) & ": demo.p / demo.q / demo.r")
    result.add(request(fs))
  of "callstep":
    # [IMPL-DECISION G1073 item 12] Fable's v0.1.14 review: two choices that
    # use up the set's budget, then C lists of `{x: uint8} / demo.l / demo.k`
    # over two enumerations of L literals, whose literal steps a call builds.
    let (L, C) = (a[0], a[1])
    result =
      Head & enumeration("l", "l", L) & enumeration("k", "k", L) &
      enumeration("e", "e", 2_850)
    for (name, f) in [("b", "t"), ("b2", "u")]:
      var arms: seq[string]
      for i in 0 ..< 1_400:
        arms.add("{f: demo.e, " & f & ": " & $i & "}")
      arms.add("{" & f & ": 9999}")
      result.add("demo." & name & " = " & arms.join(" / ") & "\n")
    var fs = @["a: [* demo.b]", "a2: [* demo.b2]"]
    for i in 0 ..< C:
      fs.add("c" & base36(i) & ": [* {x" & base36(i) & ": uint8} / demo.l / demo.k]")
    result.add(request(fs))
  else:
    raiseAssert "no shape " & kind

proc shapeHeld(source: string): (int, Held, PlannedSet) =
  ## What preparing `source`'s set adds to the occupied memory (0 where the
  ## allocator is malloc), what its selectors hold, and the set.
  let c = acceptDocument(source, pinnedContext())
  doAssert c.isOk, c.error
  let s = schemaSetFor(c.get.model, pinnedContext())
  GC_fullCollect()
  let before = getOccupiedMem()
  let p = planned(s)
  GC_fullCollect()
  (getOccupiedMem() - before, p.held, p)

const peaks = declared(getMaxMem) and not deviceTarget
  ## The peak is measured in a process of its own: not on a phone, where an
  ## app starts no other process, nor where the allocator is malloc (the
  ## sanitizers), where Nim keeps no peak.

when peaks:
  # A run with `--item11-shape:<kind>:<numbers>` prepares that shape alone and
  # prints its peak: the tests below measure the peak in a process of its own.
  if paramCount() >= 1 and paramStr(1).startsWith("--item11-shape:"):
    let parts = paramStr(1)["--item11-shape:".len .. ^1].split(":")
    let (held, _, _) =
      shapeHeld(item11Shape(parts[0], parts[1].split(",").mapIt(parseInt(it))))
    echo "held ", held, " peak ", getMaxMem()
    quit 0

  proc peakOf(kind, numbers: string): int =
    ## The peak memory of preparing a shape, in a process of its own.
    let (output, code) = execCmdEx(
      quoteShell(getAppFilename()) & " --item11-shape:" & kind & ":" & numbers
    )
    doAssert code == 0, output
    for line in output.splitLines:
      if line.startsWith("held "):
        return parseInt(line.split(" ")[3])
    raiseAssert output

let unit = block:
  ## [IMPL] The unit of every time bound below: the least of three processor
  ## times to accept `referenceShape(1_000)`, measured in the same run. It
  ## was 0.04 s on the Mac in release, 0.10 s in debug, 0.26 to 0.44 s in
  ## debug under refc and 0.43 to 0.96 s under the sanitizers: a bound in
  ## seconds that holds in all of them, and on a loaded CI runner, would not
  ## tell the old code apart. In units, a test's time stays within a few
  ## times of itself, though a loaded machine slows a large document more
  ## than the reference. Each bound is at least three times the most its
  ## test took in units over twenty runs (on the Mac in release and debug,
  ## under orc and refc; on two Linux machines under orc and refc, loaded and
  ## not; under asan, msan and tsan), and at least three times the single
  ## time the CI's arm runner took in release beside other builds, which
  ## slowed large documents most (common CI on v0.1.14's 4e1cc99). The
  ## comments give that most and what the code before a fix took, in release
  ## on the Mac unless they say otherwise.
  let source = referenceShape(1_000)
  var least = Inf
  for _ in 0 ..< 3:
    let t0 = cpuTime()
    let c = acceptContractSet(source)
    let took = seconds(t0)
    doAssert c.isOk
    least = min(least, took)
  echo "the time unit: ", least.formatFloat(ffDecimal, 3), " s"
  least

proc refusedWithin(source: string, error: string, limit: float) =
  ## `source` refused with `error`, within `limit` units.
  check source.len <= MaxDocumentBytes
  let t0 = cpuTime()
  let set = acceptContractSet(source)
  let refused = seconds(t0)
  check set.isErr
  if set.isErr:
    checkpoint set.error
    check error in set.error
  echo "  ", source.len, " bytes: refused in ", refused.formatFloat(ffDecimal, 3), " s"
  check refused < limit * unit

proc atLimits(
    source: string, values: openArray[CborValue], choice: string, limit: float
) =
  ## `source` accepted, its validator prepared, each of `values` validated and
  ## the description refused, naming the choice at `choice`, all within `limit`
  ## units.
  check source.len <= MaxDocumentBytes
  let t0 = cpuTime()
  let set = acceptContractSet(source)
  let accepted = seconds(t0)
  if set.isErr:
    checkpoint set.error
  require set.isOk
  check set.get.primary.model.nodesOf.len <= MaxNodes
  let t1 = cpuTime()
  let v = set.get.validator
  let prepared = seconds(t1)
  let t2 = cpuTime()
  for x in values:
    let r = v.checkParams("go", deterministic(x))
    if r.isErr:
      checkpoint toDiag(x) & ": " & r.error.msg
    check r.isOk
  let validated = seconds(t2)
  let t3 = cpuTime()
  let d = described(set.get).describe
  let refused = seconds(t3)
  # [IMPL-DECISION G1073] the plan tree has more than 4,096 nodes.
  check d.isErr
  if d.isErr:
    checkpoint d.error
    check (
      "the choice at " & choice &
      ": its selection plan has more than 4096 nodes, the description format's limit"
    ) in d.error
    check "The contract is valid" in d.error
  echo "  ",
    source.len,
    " bytes, ",
    set.get.primary.model.nodesOf.len,
    " nodes: accepted in ",
    accepted.formatFloat(ffDecimal, 3),
    " s, prepared in ",
    prepared.formatFloat(ffDecimal, 3),
    " s, ",
    values.len,
    " values in ",
    validated.formatFloat(ffDecimal, 3),
    " s, description refused in ",
    refused.formatFloat(ffDecimal, 3),
    " s"
  check accepted + prepared + validated + refused < limit * unit

suite "commitment: choices at the INTERFACE §5.3 limits (DECISIONS G1073)":
  test "[IMPL-DECISION G1073] audit 430's CM-02 contract, 51 arms: the most one group holds in 65,536 nodes":
    let src = scanShape(1, 51)
    var values: seq[CborValue]
    for arm in [0, 1, 25, 50]:
      values.add(scanValue(1, 51, 0, arm))
    # 72 units at most; the plan tree took 43 s at 18 arms, twice as long for
    # each further arm.
    atLimits(src, values, "demo.go_request []", 300.0)

  test "[IMPL-DECISION G1073] audit 430's CM-02 contract, 64 arms in two groups of 32":
    let src = scanShape(2, 32)
    var values: seq[CborValue]
    for g in 0 .. 1:
      for arm in [0, 17, 31]:
        values.add(scanValue(2, 32, g, arm))
    # 39 units at most.
    atLimits(src, values, "demo.go_request []", 120.0)

  test "[IMPL-DECISION G1073] a choice of 30,000 text literals":
    let values =
      [cborMap(@[(cbor("c"), cbor("l0"))]), cborMap(@[(cbor("c"), cbor("l29999"))])]
    # 20 units at most.
    atLimits(literalShape(30_000), values, "demo.color []", 60.0)

  test "[IMPL-DECISION G1073] a choice of 5,000 maps with a kind literal":
    # 85 units at most.
    atLimits(
      kindShape(5_000),
      [kindValue(0), kindValue(2_500), kindValue(4_999)],
      "demo.go_request []",
      260.0,
    )

  test "[IMPL-DECISION G1073] the rare shape in audit 430's CM-02 contract: refused past 65,536 arm sets":
    # 97 units at most.
    refusedWithin(rareShape(50), "needs more than " & searchBounds, 300.0)
    # Without the rare shape the same order of tests is decided pair by pair.
    let plain = acceptContractSet(scanShape(1, 51, paired = true))
    if plain.isErr:
      checkpoint plain.error
    check plain.isOk

  test "[IMPL-DECISION G1073] a rare shape whose every step is costly: refused past 2^27 units of search work":
    let source = workShape(4_600)
    # Within the §5.3 limits: a node per field and per map, and the choice.
    check source.count(':') + source.count('{') + 1 < MaxNodes
    # 52 units at most.
    refusedWithin(source, "needs more than " & searchBounds, 160.0)

  test "[IMPL-DECISION G1073] a message picking the last of 32,000 one-field arms: the walk keeps nothing":
    # Each step drops one arm, so the path has 31,999 steps, and the steps
    # built ahead cover a few thousand arms at most. Built per call as a step
    # each, the path cost about 5 x 10^8 arm visits and kept about 4 GB until
    # the call returned (Fable §4 item 1); the walk looks at each arm's field
    # about once and keeps nothing.
    #
    # Acceptance is timed too. The C mapping's component walk copied a node's
    # successor list on every visit, and this choice's union has 32,000: on
    # the Mac in release, acceptance took 37 s, then 0.8 s.
    let source = chainShape(32_000)
    check source.len <= MaxDocumentBytes
    let t00 = cpuTime()
    let c = acceptContractSet(source)
    let accepted = seconds(t00)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let model = c.get.primary.model
    check model.nodesOf.len <= MaxNodes
    echo "  32,000 arms accepted in ", accepted.formatFloat(ffDecimal, 3), " s"
    # 36 units at most; the old component walk took 820 in release (about
    # 510 had it slowed the unit too, as it would), and in this test 785 to
    # 930 in debug and 560 under refc.
    check accepted < 120.0 * unit
    let p = planned(c.get.schemaSet)
    let body = model.find("demo.go_request").get.body
    let before = getTotalMem()
    let t0 = cpuTime()
    # A field no arm has leads, absent at every step, to the last arm, which
    # then refuses it.
    for (field, arm) in [(31_999, 31_999), (16_000, 16_000), (0, 0), (32_000, 31_999)]:
      let x = cborMap(@[(cbor("f" & intToStr(field, 5)), cbor(7'u64))])
      check p.selectArm(0, body, x) == Opt.some(arm)
      check p.validatePath(0, body, x).isOk == (field == arm)
    let walked = seconds(t0)
    let grown = getTotalMem() - before
    echo "  four messages walked in ",
      walked.formatFloat(ffDecimal, 3), " s, memory grew by ", grown div 1024, " KiB"
    # 1.8 units at most; at 8,000 arms one message took 19 before.
    check walked < 6.0 * unit
    check grown < 64 * 1024 * 1024

  test "[IMPL-DECISION G1073] a list whose elements take different paths: what a call keeps stays within its limit":
    # Each element past the steps built ahead built one step of some 6,000
    # arms: a thousand of them kept about seven million (Fable §4 item 2).
    # A call now keeps a path of map-field steps once, as a spine; whatever it
    # keeps, steps or spines, stays within its limit, and past the limit the
    # walk keeps nothing.
    let source = chainShape(8_000)
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let p = planned(schemaSetFor(c.get.model, ctx))
    let choice = c.get.model.find("demo.go_request").get.body
    let sel = p.selectorOf(0, choice)
    require sel.isSome
    var values: seq[(CborValue, int)]
    for k in 0 ..< 1_000:
      let arm = 7_999 - k
      values.add((cborMap(@[(cbor("f" & intToStr(arm, 5)), cbor(7'u64))]), arm))
    var kept = initWalkCache()
    var small = initWalkCache(maxKept = 1_000)
    var none = initWalkCache(maxKept = 0)
    let t0 = cpuTime()
    for (x, arm) in values:
      check sel.get.select(x, kept) == Opt.some(arm)
    let elapsed = seconds(t0)
    for (x, arm) in values[0 ..< 100]:
      check sel.get.select(x, small) == Opt.some(arm)
      check sel.get.select(x, none) == Opt.some(arm)
    echo "  1,000 elements in ",
      elapsed.formatFloat(ffDecimal, 3),
      " s, ",
      kept.keptArms,
      " kept; ",
      small.keptArms,
      " and ",
      none.keptArms,
      " under limits of 1,000 and 0"
    check kept.keptArms > 0
    check kept.keptArms <= MaxKeptArms
    check small.keptArms <= 1_000
    check none.keptArms == 0
    # 0.15 units at most.
    check elapsed < 5.0 * unit

  test "[IMPL-DECISION G1073] a list whose elements each walk the 32,000-arm chain: the path is built once per call":
    # Each element past the steps built ahead walked the rest of the chain
    # again: on the Mac in release, some 7.6 ms an element, so a 10 KB request
    # took seconds and a 100 KB one more than a minute. A call now keeps the
    # path a map without the fields takes (a spine), and each element leaves
    # it at its own field.
    let source = chainListShape(32_000)
    check source.len <= MaxDocumentBytes
    let set = acceptContractSet(source)
    if set.isErr:
      checkpoint set.error
    require set.isOk
    let v = set.get.validator
    let p = plannedNow(schemaSet(set.get))
    for count in [1_100, 11_000]:
      var items: seq[CborValue]
      for i in 0 ..< count:
        items.add(cborMap(@[(cbor("f" & intToStr(31_999 - i, 5)), cbor(7'u64))]))
      let x = encodeCbor(cborMap(@[(cbor("v"), cborArray(items))]))
      let before = getTotalMem()
      let t0 = cpuTime()
      check v.checkParams("go", x).isOk
      let validated = seconds(t0)
      let t1 = cpuTime()
      check p.normalizeBytes(0, "demo.go_request", x).isOk
      let committed = seconds(t1)
      let grown = getTotalMem() - before
      echo "  ",
        count,
        " elements, ",
        x.len,
        " bytes: validated in ",
        validated.formatFloat(ffDecimal, 3),
        " s, committed in ",
        committed.formatFloat(ffDecimal, 3),
        " s, memory grew by ",
        grown div 1024,
        " KiB"
      # 0.75 and 2.6 units at most; each 1,100 elements took 360 before.
      check validated + committed < 3.0 * unit * float(count) / 1_100
      check grown < 64 * 1024 * 1024
    # Off the path: a field no arm has leads to the last arm, which refuses
    # it; a value not a map is refused at the first step.
    for bad in [
      cborMap(@[(cbor("f99999"), cbor(7'u64))]),
      cbor(7'u64),
      cborMap(@[(cbor("f00007"), cbor("seven"))]),
    ]:
      let x = encodeCbor(
        cborMap(
          @[(cbor("v"), cborArray(@[cborMap(@[(cbor("f00003"), cbor(7'u64))]), bad]))]
        )
      )
      check v.checkParams("go", x).isErr

  test "[IMPL-DECISION G1073] a list of 1,000 values through a chain of 40,000 aliases":
    # Validation compared each reference with every earlier one since the
    # last container, and commitment followed the chain for every node: on
    # the Mac in release, 10 values took 5.3 s to validate (Fable §4 item 6).
    # The prepared set records where each chain ends.
    let source = aliasShape(40_000)
    check source.len <= MaxDocumentBytes
    let set = acceptContractSet(source)
    if set.isErr:
      checkpoint set.error
    require set.isOk
    check set.get.primary.model.nodesOf.len <= MaxNodes
    let v = set.get.validator
    let p = plannedNow(schemaSet(set.get))
    var items: seq[CborValue]
    for i in 0 ..< 1_000:
      items.add(cbor(uint64(i)))
    let x = encodeCbor(cborMap(@[(cbor("v"), cborArray(items))]))
    let t0 = cpuTime()
    check v.checkParams("go", x).isOk
    let validated = seconds(t0)
    let t1 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", x).isOk
    let committed = seconds(t1)
    echo "  ",
      source.len,
      " bytes: 1,000 values validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # 0.02 units at most; some 12,000 before.
    check validated + committed < 2.0 * unit

  # [IMPL-DECISION G1073] One budget for a document's whole choice analysis
  # (Fable's addendum A3.1): valid shapes within §5.3 held gigabytes or took
  # minutes to an hour to accept when only the rare search was bounded.

  test "[IMPL-DECISION G1073] 16,000 arms with a field of 33,500 literals each: accepted, and a list walks it once":
    # Every field's literals over every arm were built ahead (5.4 x 10^8 ids):
    # on the Mac in release, acceptance took 48.8 s and 6.0 GiB. They are built
    # now only when a rare pair asks, and refinement reads a field's literals
    # only where two arms have it. Each element of a list paid for the
    # enumeration at every step of its path; the path's steps now keep no
    # literals, so the call keeps the path once. The C mapping is the next
    # test's.
    let source = enumFieldShape(16_000, 33_500)
    check source.len <= MaxDocumentBytes
    let ctx = pinnedContext()
    let before = getTotalMem()
    let t0 = cpuTime()
    let c = acceptDocument(source, ctx)
    let accepted = seconds(t0)
    let grown = getTotalMem() - before
    if c.isErr:
      checkpoint c.error
    require c.isOk
    check c.get.model.nodesOf.len <= MaxNodes
    echo "  ",
      source.len,
      " bytes accepted in ",
      accepted.formatFloat(ffDecimal, 3),
      " s, memory grew by ",
      grown div 1024,
      " KiB"
    # 8.6 units at most, and 12.6 on the CI's arm runner in release; 1,080
    # before.
    check accepted < 40.0 * unit
    check grown < 256 * 1024 * 1024
    let p = plannedNow(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    var items: seq[CborValue]
    for i in 0 ..< 1_100:
      items.add(cborMap(@[(cbor("f" & intToStr(15_999 - i, 5)), cbor(uint64(i)))]))
    let x = cborMap(@[(cbor("v"), cborArray(items))])
    let t1 = cpuTime()
    check p.validates(0, body, x)
    let validated = seconds(t1)
    let t2 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", encodeCbor(x)).isOk
    let committed = seconds(t2)
    echo "  1,100 elements validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # 0.5 units at most.
    check validated + committed < 3.0 * unit
    let bad = cborMap(
      @[(cbor("v"), cborArray(@[cborMap(@[(cbor("f00009"), cbor(40_000'u64))])]))]
    )
    check not p.validates(0, body, bad)

  test "[IMPL-DECISION G1073] the same 16,000 arms as a contract set, its C mapping included: accepted":
    # Found with Fable's addendum A3.1's first shape, older than G1073: the C
    # mapping's ordering copied a definition for each member that names it,
    # and each of the 16,000 arms names the 33,500-literal choice. On the Mac
    # in release a contract set took 45 s to accept; the ordering now reads
    # which definitions have forward typedefs from a set built once.
    let source = enumFieldShape(16_000, 33_500)
    let before = getTotalMem()
    let t0 = cpuTime()
    let c = acceptContractSet(source)
    let accepted = seconds(t0)
    let grown = getTotalMem() - before
    if c.isErr:
      checkpoint c.error
    require c.isOk
    echo "  ",
      source.len,
      " bytes accepted with the C mapping in ",
      accepted.formatFloat(ffDecimal, 3),
      " s, memory grew by ",
      grown div 1024,
      " KiB"
    # 27 units at most, and 44.1 on the CI's arm runner in release; the old
    # ordering took 1,000 in release, and in this test 632 to 1,810 in debug
    # and 830 under refc.
    check accepted < 140.0 * unit
    check grown < 512 * 1024 * 1024

  test "[IMPL-DECISION G1073] 10,900 arms that share a 21,900-literal enumeration: refused within the budget":
    # 5.9 x 10^7 pairs each merged the enumeration's list, and refinement held
    # every arm's keys for it: on the Mac in release, a quarter of the shape
    # took 70 s and the whole one more than 300 s and 3.7 GiB.
    let source = sharedEnumShape(10_900, 21_900)
    check source.count(':') + source.count('{') + 21_900 < MaxNodes
    let before = getTotalMem()
    # 56 units at most; a quarter of the shape took 1,560 before.
    refusedWithin(source, "needs more than " & searchBounds, 180.0)
    let grown = getTotalMem() - before
    echo "  memory grew by ", grown div 1024, " KiB"
    check grown < 512 * 1024 * 1024

  test "[IMPL-DECISION G1073] a chain of 16,000 declarations, each a choice of the next and a map: refused within the budget":
    # Each choice's first arm reaches every later map, so the closures list
    # 1.3 x 10^8 maps: on the Mac in release, a quarter of the chain took
    # 18 s to accept, half of it 79 s and 855 MiB, the whole more than 300 s.
    let source = declChainShape(16_000)
    check source.len <= MaxDocumentBytes
    let before = getTotalMem()
    # 237 units at most, and 299 on the CI's arm runner in release; half the
    # chain took 1,760 before, the whole more than 6,700.
    refusedWithin(source, "needs more than " & searchBounds, 900.0)
    let grown = getTotalMem() - before
    echo "  memory grew by ", grown div 1024, " KiB"
    check grown < 256 * 1024 * 1024

  test "[IMPL-DECISION G1073] the document whose two loose arms tie 13,000 arms into one block: still accepted":
    # 8.4 x 10^7 pairs, each a unit of work: about two thirds of the budget.
    # The arms' required fields are looked up first, so a pair of a loose arm
    # and another is one lookup, not a walk over 13,000 fields.
    var source =
      "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
    for i in 0 ..< 13_000:
      source.add(if i == 0: "  {" else: "  / {")
      source.add(" f" & intToStr(i, 5) & ": uint8, ? z: bool }\n")
    for (z, own, other) in [("true", "y", "w"), ("false", "w", "y")]:
      source.add("  / { z: " & z & ", " & own & ": uint8, ? " & other & ": uint8")
      for i in 0 ..< 13_000:
        source.add(", ? f" & intToStr(i, 5) & ": uint8")
      source.add(" }\n")
    check source.len <= MaxDocumentBytes
    let t0 = cpuTime()
    let set = acceptContractSet(source)
    let accepted = seconds(t0)
    if set.isErr:
      checkpoint set.error
    check set.isOk
    echo "  ",
      source.len, " bytes accepted in ", accepted.formatFloat(ffDecimal, 3), " s"
    # 213 units at most, and 303 on the CI's arm runner in release. The guard
    # against a pair walk without the lookup of required fields is the
    # budget, not this bound: each of the 26,000 pairs with a loose arm would
    # walk some 13,000 fields at a unit each, about 3.4 x 10^8 units against
    # 2^27, and the document would be refused on any machine. The bound is a
    # ceiling; it does not tell apart a walk that charges nothing, as the old
    # one did (G1073 item 3: 460 units of time in release, 4.6 times what this
    # document takes now).
    check accepted < 920.0 * unit

  test "[IMPL-DECISION G1073] a list whose elements each take their own chain of small spines: what a call keeps stays within its limit in memory too":
    # A spine of a few arms takes about 2 KB but counted a few units, so a
    # call could keep half a million of them (Fable's addendum A3.2). On the
    # Mac in release, this list of 0.9 MB kept 76 MB; each kept step and spine
    # now counts `KeptOverhead` units besides its lists.
    let ctx = pinnedContext()
    let c = acceptDocument(spineShape(14), ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let s = schemaSetFor(c.get.model, ctx)
    let choice = c.get.model.find("demo.go_request").get.body
    # As for a choice no planned set prepared: only the first step built.
    var a = initAnalyzer()
    var work = 0
    let sel = a.prepare(s, 0, choice, work, 0)
    require sel.verdict == vValid
    var r = initRand(430)
    var values: seq[CborValue]
    var bytes = 0
    for _ in 0 ..< 42_000:
      var es: seq[CborEntry]
      for k in 0 ..< 14:
        if r.rand(3) == 0:
          es.add((cbor("y" & intToStr(k, 2)), cbor(uint64(r.rand(1)))))
      es.add((cbor("z"), cbor(uint64(r.rand(14)))))
      let v = cborMap(es)
      bytes += encodeCbor(v).len
      values.add(v)
    let before = getOccupiedMem()
    let t0 = cpuTime()
    var cache = initWalkCache()
    var found = 0
    for v in values:
      if sel.select(v, cache).isSome:
        inc found
    let elapsed = seconds(t0)
    let grown = getOccupiedMem() - before
    echo "  ",
      values.len,
      " values (",
      bytes,
      " bytes) in ",
      elapsed.formatFloat(ffDecimal, 3),
      " s: ",
      found,
      " selected, ",
      cache.keptArms,
      " kept, the cache holds ",
      grown div 1024,
      " KiB"
    check bytes > 900_000
    check cache.keptArms <= MaxKeptArms
    check grown < 32 * 1024 * 1024
    # 12 units at most.
    check elapsed < 36.0 * unit
    # The arm with `z: 103` for a value with y03, and the one with `z: 14` for
    # a value with z alone.
    proc armWith(z: uint64): int =
      for i, arm in choice.arms:
        for f in arm.fields:
          if f.name == "z" and
              encodeCbor(literalValue(f.node.literal)) == encodeCbor(cbor(z)):
            return i
      -1

    check sel.select(
      cborMap(@[(cbor("y03"), cbor(1'u64)), (cbor("z"), cbor(103'u64))]), cache
    ) == Opt.some(armWith(103))
    check sel.select(cborMap(@[(cbor("z"), cbor(14'u64))]), cache) ==
      Opt.some(armWith(14))

  test "[IMPL-DECISION G1073] a chain of 1,500 declarations, each a choice of the next and a map: the prepared set keeps no analysis":
    # Each selector kept its choice's whole analysis for the steps past those
    # built ahead, though every step of a two-arm choice is built ahead: on
    # the Mac in release, 321 MiB for this 69 KB document (Fable's addendum
    # A3.3). A selector whose steps are all built ahead drops it. The bound is
    # checked under orc: refc scans the stack conservatively, so what it frees
    # depends on what the stack still holds (2.6 MiB on the Mac, 34 MiB on
    # Linux, debug).
    let source = declChainShape(1_500)
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let s = schemaSetFor(c.get.model, ctx)
    GC_fullCollect()
    let before = getOccupiedMem()
    let p = planned(s)
    GC_fullCollect()
    let grown = getOccupiedMem() - before
    echo "  ", source.len, " bytes: the prepared set holds ", grown div 1024, " KiB"
    when defined(gcDestructors):
      check grown < 32 * 1024 * 1024
    for (field, ok) in [("f01499", true), ("f00000", true), ("g", true), ("h", false)]:
      let x =
        encodeCbor(cborMap(@[(cbor("v"), cborMap(@[(cbor(field), cbor(7'u64))]))]))
      check p.normalizeBytes(0, "demo.go_request", x).isOk == ok

  test "[IMPL-DECISION G1073] a union of 200 tagged maps, an arm of 500 choices: accepted":
    # Each choice merged a field's values over the union's maps one map at a
    # time and held every union: a field of 200 maps cost 20,000 entries, and
    # each `tstr` was listed once per map. From 205 choices (21 KB) the
    # document was refused (Fable's second addendum B2). A field's values are
    # now gathered once, and a closure lists one `tstr`.
    let source = taggedUnionShape(200, 500)
    let ctx = pinnedContext()
    let t0 = cpuTime()
    let c = acceptDocument(source, ctx)
    let accepted = seconds(t0)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    echo "  ",
      source.len, " bytes accepted in ", accepted.formatFloat(ffDecimal, 3), " s"
    # 4.9 units at most.
    check accepted < 15.0 * unit
    let p = planned(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    var es: seq[CborEntry]
    for i in 0 ..< 500:
      let v =
        if i mod 2 == 0:
          cborMap(
            @[
              (cbor("kind"), cbor("k" & $(i mod 200))),
              (cbor("p0"), cbor("a")),
              (cbor("p1"), cbor("b")),
              (cbor("p2"), cbor("c")),
            ]
          )
        else:
          cborMap(@[(cbor("status"), cbor("unavailable")), (cbor("code"), cbor("x"))])
      es.add((cbor("f" & intToStr(i, 5)), v))
    check p.validates(0, body, cborMap(es))
    es[0][1] = cborMap(@[(cbor("kind"), cbor("k200")), (cbor("p0"), cbor("a"))])
    check not p.validates(0, body, cborMap(es))
    es[0][1] = cborMap(@[(cbor("status"), cbor("unavailable"))])
    check not p.validates(0, body, cborMap(es))

  test "[IMPL-DECISION G1073] a list of values outside a 33,500-literal enumeration with one arm open: the other outcome is collected once":
    # A kept path stores no literals of its steps (Fable's addendum A3.1), so
    # each element that is none of them collected every arm's literals again
    # where an arm is open: 1.6 x 10^7 for each element of this list, 0.37 s
    # on the Mac in release (Fable's second addendum B3; 0.2 s an element
    # when the arms name `demo.e` itself, whose closure is now read once).
    # The arms the other outcome keeps are stored with the step the first
    # time.
    let source = openArmShape(1_800, 490, 33_500)
    check source.len <= MaxDocumentBytes
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let p = plannedNow(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    var items: seq[CborValue]
    for i in 0 ..< 1_000:
      items.add(
        cborMap(@[(cbor("b"), cbor("zzz")), (cbor("g"), cbor(uint64(i mod 256)))])
      )
    let x = cborMap(@[(cbor("v"), cborArray(items))])
    let t0 = cpuTime()
    check p.validates(0, body, x)
    let validated = seconds(t0)
    let t1 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", encodeCbor(x)).isOk
    let committed = seconds(t1)
    echo "  1,000 elements validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # 26 units at most; 100 elements took 450 before.
    check validated + committed < 80.0 * unit
    for (v, ok) in [
      (cborMap(@[(cbor("b"), cbor(33_499'u64)), (cbor("f00489"), cbor(1'u64))]), true),
      (cborMap(@[(cbor("b"), cbor(7'u64)), (cbor("h"), cbor(1'u64))]), true),
      (cborMap(@[(cbor("b"), cbor("zzz")), (cbor("h"), cbor(1'u64))]), false),
      (cborMap(@[(cbor("b"), cbor(33_500'u64)), (cbor("f00489"), cbor(1'u64))]), false),
    ]:
      check p.validates(0, body, cborMap(@[(cbor("v"), cborArray(@[v]))])) == ok

  test "[IMPL-DECISION G1073] a list whose choice has only its major-type root built ahead: a call walks the map-field steps below it, it never builds them":
    # Past the root, a call built the map-field step at `f` for each element
    # and dropped it again, too large for its cache: it lists every text arm
    # for every literal. In Fable's item 11 review (18,400 literals and 4,600
    # text arms), a 6-byte element took 3.4 s and four took 14.1 s, with some
    # 2.4 GB at the peak. A call now walks the map fields, as it already did
    # below a map-field step.
    let source = anyTextShape(3_000, 1_000)
    check source.len <= MaxDocumentBytes
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let p = plannedNow(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    let elements = @[
      cborMap(@[(cbor("f"), cbor("e7"))]),
      cborMap(@[(cbor("f"), cbor("g1499"))]),
      cborMap(@[(cbor("f"), cbor("free")), (cbor("g"), cbor("k0999"))]),
      cborMap(@[(cbor("f"), cbor("e0")), (cbor("g"), cbor("k0000"))]),
      cbor(7'u64),
      cborMap(@[(cbor("f"), cbor("g3")), (cbor("g"), cbor("k0500"))]),
      cborMap(@[(cbor("f"), cbor("g0"))]),
      cborMap(@[(cbor("f"), cbor("e1")), (cbor("g"), cbor("k0001"))]),
    ]
    let x = cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(elements))])
    let t0 = cpuTime()
    check p.validates(0, body, x)
    let validated = seconds(t0)
    let t1 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", encodeCbor(x)).isOk
    let committed = seconds(t1)
    echo "  8 elements validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # Each element took some 0.1 s before (about 3 units); now well under one.
    check validated + committed < 2.0 * unit
    # A literal neither enumeration has, with no `g`; a `g` no arm has; a
    # value of no arm's type.
    for (v, ok) in [
      (cborMap(@[(cbor("f"), cbor("other"))]), false),
      (cborMap(@[(cbor("f"), cbor("e7")), (cbor("g"), cbor("k5000"))]), false),
      (cbor("e7"), false),
      (cborMap(@[(cbor("f"), cbor("e2999"))]), false),
      (cborMap(@[(cbor("f"), cbor("e1499"))]), true),
    ]:
      check p.validates(
        0, body, cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(@[v]))])
      ) == ok

  test "[IMPL-DECISION G1073] 1,300 maps with their own text sizes against 4,500 text literals: refused within the budget":
    # The budget counted the literals two arms' values were asked about, not
    # the primitives each was tried against: this 443 KB document was
    # accepted within it after 6.4 x 10^10 checks, 440 s on the Mac in
    # release (Fable's second addendum B4). Each literal now counts one unit
    # for each primitive too.
    let source = primitiveShape(4_500, 1_299, 2_200)
    check source.len <= MaxDocumentBytes
    let before = getTotalMem()
    # 74 units at most; accepted after 9,800 before.
    refusedWithin(source, "needs more than " & searchBounds, 230.0)
    let grown = getTotalMem() - before
    echo "  memory grew by ", grown div 1024, " KiB"
    check grown < 512 * 1024 * 1024

  test "[IMPL-DECISION G1073 item 11] a prepared set past its budget keeps a large root compact: B6's shape and scalar roots":
    # Each root had an outcome for each of 32,000 literals: B6's 300 choices
    # (field roots) held 1,140 MiB per copy, and 200 scalar roots 760 MiB
    # (Fable's second addendum B6; 4,150 and 515 of them, 15,795 and 1,964
    # MiB, now 33.6 and 33.1). Past `PrepareBudget`, a root over `RootRatio`
    # entries an arm keeps its arms and no table. Now about 30 and 34 MiB
    # under orc, 40 and 45 under refc: the tables inside the budget.
    let b6 = item11Shape("b6", [16_000, 300])
    let (grown, h, p) = shapeHeld(b6)
    echo "  B6, 300 choices (", b6.len, " bytes): ", grown div 1024, " KiB, ", h
    check grown < 64 * 1024 * 1024
    check h.compactRoots > 250
    check h.analyses <= h.compactRoots
    # Through a compact root: a literal of `demo.e` with `b`, of `demo.g`
    # with `c`, not the other way round, and no literal of neither.
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    proc value(at: int, x: CborValue): CborValue =
      var es: seq[CborEntry]
      for i in 0 ..< 300:
        es.add(
          (
            cbor("c" & base36(i)),
            (
              if i == at: x
              else: cborMap(@[(cbor("a"), cbor("e0")), (cbor("b"), cbor(true))])
            ),
          )
        )
      cborMap(es)

    let last = base36(15_999)
    let e = cborMap(@[(cbor("a"), cbor("e" & last)), (cbor("b"), cbor(true))])
    let g = cborMap(@[(cbor("a"), cbor("g" & last)), (cbor("c"), cbor(false))])
    let wrong = cborMap(@[(cbor("a"), cbor("g" & last)), (cbor("b"), cbor(true))])
    let neither = cborMap(@[(cbor("a"), cbor("x")), (cbor("b"), cbor(true))])
    for at in [0, 299]:
      check p.validates(0, body, value(at, e))
      check p.validates(0, body, value(at, g))
      check not p.validates(0, body, value(at, wrong))
      check not p.validates(0, body, value(at, neither))
    check p.normalize(0, "demo.go_request", value(299, g)).isOk
    let scalar = item11Shape("scalar", [16_000, 200])
    let (grown2, h2, _) = shapeHeld(scalar)
    echo "  scalar roots, 200 choices (",
      scalar.len, " bytes): ", grown2 div 1024, " KiB, ", h2
    check grown2 < 64 * 1024 * 1024
    check h2.compactRoots > 150

  test "[IMPL-DECISION G1073 item 11] arms that take any text, with or without a major-type root: no root or step past the budget holds arms x literals":
    # Fable's review of item 11's plan, shapes 1 and 2: 18,400 literals and
    # 4,600 arms `{f: tstr, g: "<n>"}`, so each literal keeps 4,601 arms.
    # Seven such choices (685 KB) held 4,568 MiB per copy, 9.3 GiB at the
    # peak; one under a major-type root, 660 MiB, 2.9 GiB at the peak. Now
    # 17 and 11 MiB.
    for (kind, numbers) in [
      ("wide", @[18_400, 4_600, 7]), ("widechild", @[18_400, 4_600, 1])
    ]:
      let source = item11Shape(kind, numbers)
      check source.len <= MaxDocumentBytes
      let (grown, h, p) = shapeHeld(source)
      echo "  ", kind, " (", source.len, " bytes): ", grown div 1024, " KiB, ", h
      check grown < 48 * 1024 * 1024
      check h.kept < 1_000_000
      let body = p.schemaSet.docs[0].find("demo.go_request").get.body
      let choices = numbers[2]
      proc value(x: CborValue): CborValue =
        var es: seq[CborEntry]
        for i in 0 ..< choices:
          es.add((cbor("c" & base36(i)), x))
        cborMap(es)

      check p.validates(0, body, value(cborMap(@[(cbor("f"), cbor("e0"))])))
      check p.validates(
        0, body, value(cborMap(@[(cbor("f"), cbor("g" & base36(9_199)))]))
      )
      check p.validates(
        0,
        body,
        value(cborMap(@[(cbor("f"), cbor("any")), (cbor("g"), cbor(base36(4_599)))])),
      )
      check not p.validates(0, body, value(cborMap(@[(cbor("f"), cbor(5'u64))])))
      check not p.validates(
        0, body, value(cborMap(@[(cbor("f"), cbor("any")), (cbor("g"), cbor("zzz"))]))
      )
      check p.validates(0, body, value(cbor(7'u64))) == (kind == "widechild")
      when peaks:
        let peak = peakOf(kind, numbers.mapIt($it).join(","))
        echo "  its peak, in a process of its own: ", peak div (1024 * 1024), " MiB"
        check peak < 256 * 1024 * 1024

  test "[IMPL-DECISION G1073 item 11] 14,400 choices of 209 tuple lengths: a large length root is compact too":
    # Fable's review of item 11's plan, shape 3: 392 MiB per copy, now 38 MiB,
    # most of it the tables inside the budget.
    let source = item11Shape("tuple", [209, 14_400])
    check source.len <= MaxDocumentBytes
    let (grown, h, p) = shapeHeld(source)
    echo "  tuples (", source.len, " bytes): ", grown div 1024, " KiB, ", h
    check grown < 64 * 1024 * 1024
    check h.compactRoots > 10_000
    # Each value against the first and the last choice alone.
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    for at in [0, 14_399]:
      var node: SchemaNode
      for f in body.fields:
        if f.name == "c" & base36(at):
          node = f.node
      require not node.isNil
      for (n, ok) in [(1, true), (208, true), (209, true), (210, false), (0, false)]:
        check p.validates(0, node, cborArray(newSeqWith(n, cbor(true)))) == ok
      check not p.validates(0, node, cbor(true))

  test "[IMPL-DECISION G1073 item 11] kept analyses: each holds only what selection reads, and none is kept where its steps are smaller":
    # Fable's review of item 11's plan, shape 4 and change 4: 1,000 choices of
    # 24 arms by reference held 1,238 MiB per copy, now 213 MiB; 5,000 small
    # choices after 40 costly ones hold 5 MiB as before (draft 1 of the plan,
    # charging steps, kept their analyses: 418 MiB for 14,000).
    let source = item11Shape("prof2", [200, 5_000, 40])
    check source.len <= MaxDocumentBytes
    let (grown, h, _) = shapeHeld(source)
    echo "  small choices (", source.len, " bytes): ", grown div 1024, " KiB, ", h
    check grown < 12 * 1024 * 1024
    check h.analyses < 100
    # No small root is compact, past the budget either: as draft 2 of the plan
    # had it, 283 of the 504 choices in our own contracts were, each with its
    # analysis kept (Fable's check of draft 2, point 1).
    check h.compactRoots == 0
    # Kept analyses without the lists only the verdict reads: 29 MiB (30 under
    # refc), and 40 with them.
    let scan = item11Shape("scan", [24, 120])
    let (grown2, h2, _) = shapeHeld(scan)
    echo "  24 arms by reference, 120 choices (",
      scan.len, " bytes): ", grown2 div 1024, " KiB, ", h2
    check grown2 < 35 * 1024 * 1024
    check h2.analyses > 100
    check h2.compactRoots == 0
    # Each arm a choice of two maps (Fable's shape 4b): a field's value over
    # both is merged once per arm, not once per choice that names it: 21 MiB
    # (22 under refc), 82 merged per choice and 28 with the verdict's lists
    # (Fable's check of draft 2, point 2; 512 choices held 649 MiB before, 111
    # now).
    let scan2 = item11Shape("scan2", [24, 80, 2])
    let (grown3, h3, _) = shapeHeld(scan2)
    echo "  24 arms of two maps, 80 choices (",
      scan2.len, " bytes): ", grown3 div 1024, " KiB, ", h3
    check grown3 < 26 * 1024 * 1024
    check h3.analyses > 60

  test "[IMPL-DECISION G1073 item 11] choices past the budget: the steps built past it and taken out again stop at `PrepareBudget`":
    # Each choice past the budget built steps up to what its analysis would
    # hold, found them not enough and took them out again: 434 choices of 32
    # arms took 21 s to prepare in Fable's sketch of draft 2, 6.3 s with the
    # allowance stopped (Fable's check of draft 2, point 3). Here 120 choices:
    # 4.3 million of such work, 15.1 million without the stop, which took some
    # 1.5 times as long. The time: 22 to 51 units, and 80.6 on the CI's arm
    # runner in release. The work counted, not the time, tells the stop
    # missing; the time bound is a ceiling.
    let source = item11Shape("scan", [32, 120])
    check source.len <= MaxDocumentBytes
    let c = acceptDocument(source, pinnedContext())
    require c.isOk
    let s = schemaSetFor(c.get.model, pinnedContext())
    let t0 = cpuTime()
    let p = planned(s)
    let took = seconds(t0)
    let h = p.held
    echo "  prepared in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 1),
      " units), ",
      h
    check h.wasted < 2 * PrepareBudget
    check took < 250.0 * unit

  test "[IMPL-DECISION G1073 item 12] a list of 20,000 elements through 4,000 one-literal arms: each element looks its arm up once":
    # The walk that replaced building a map-field step per call (item 12)
    # looked for another test, then collected the arms' values, at every
    # element: 100,000 elements over 12,000 arms took 52 s, against 1.4 s in
    # v0.1.13 (Fable's check of item 11's draft 2, point 4). A call now looks
    # for its spine first and keeps each literal's arms: each element costs a
    # lookup, and the first element of each literal a pass over the arms. Here
    # 500 of the literals, each in 40 elements.
    #
    # Each time is the least of three, and the bound is in a reference of the
    # test's own: the same 20,000 elements, 500 literals too, through a choice
    # of 1,000 such arms, which the old walk never took (1.6 units in release
    # with the fix and before it). A machine slows that walk with this one.
    # In units of the suite's reference a single time moved far more: from
    # 1.6 to 13.8 on the Mac, its iOS simulator and x86 Linux, and 16.6 on
    # the CI's arm runner in release, beside a build. Against the reference,
    # on x86 Linux, it takes 2.4 to 2.7 times it in release, 2.8 to 3.0 in
    # debug, 1.6 under refc, 2.7 to 2.8 under asan, 3.8 under tsan and 2.6
    # under msan; the old walk took 126 times it in release (179 units), and
    # each half of the fix alone 56 to 63 times (without the spine first, or
    # without the literals kept). The bound, 15, holds even if the arm runner
    # had slowed only the pass over the arms, which would put it near 12. The
    # bound in units, three times the arm runner's 16.6, fails the test if
    # the reference were ever slow too. The reference's choices are built
    # ahead within the set's budget, the test's are walked per call, and
    # `held` keeps it so: a reference walked too would follow the walk
    # (Fable's review of this bound).
    proc tagList(arms, stride: int): (PlannedSet, SchemaNode, CborValue) =
      ## The shape of `arms` arms and a list of 20,000 elements: every 50th a
      ## number, the rest 500 literals `stride` arms apart.
      let c = acceptDocument(item11Shape("tag", [arms]), pinnedContext())
      doAssert c.isOk
      let p = planned(schemaSetFor(c.get.model, pinnedContext()))
      var es: seq[CborValue]
      for i in 0 ..< 20_000:
        es.add(
          if i mod 50 == 49:
            cbor(7'u64)
          else:
            cborMap(@[(cbor("f"), cbor("b" & base36((i * 7919) mod 500 * stride)))])
        )
      # The node identities a first normalization fills are not this test's.
      doAssert p.normalize(
        0,
        "demo.go_request",
        cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray())]),
      ).isOk
      (
        p,
        p.schemaSet.docs[0].find("demo.go_request").get.body,
        cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(es))]),
      )

    proc leastOfThree(p: PlannedSet, body: SchemaNode, x: CborValue): float =
      ## The least of three processor times to validate `x` and normalize its
      ## encoding.
      let bytes = encodeCbor(x)
      result = Inf
      for _ in 0 ..< 3:
        let t0 = cpuTime()
        let ok =
          p.validates(0, body, x) and p.normalizeBytes(0, "demo.go_request", bytes).isOk
        let took = seconds(t0)
        doAssert ok
        result = min(result, took)

    let (p, body, x) = tagList(4_000, 8)
    check p.held.analyses > 0
    let took = leastOfThree(p, body, x)
    let reference = block:
      let (q, qbody, y) = tagList(1_000, 2)
      check q.held.analyses == 0
      leastOfThree(q, qbody, y)
    echo "  ",
      encodeCbor(x).len,
      " bytes validated and normalized in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 1),
      " units), ",
      (took / reference).formatFloat(ffDecimal, 2),
      " times the reference (",
      reference.formatFloat(ffDecimal, 3),
      " s)"
    check took < 15.0 * reference
    check took < 50.0 * unit
    # A literal no arm has, and one of the other choice's.
    for (e, ok) in [
      (cborMap(@[(cbor("f"), cbor("b" & base36(3_999)))]), true),
      (cborMap(@[(cbor("f"), cbor("b" & base36(4_000)))]), false),
      (cborMap(@[(cbor("f"), cbor("a0"))]), false),
    ]:
      check p.validates(
        0, body, cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(@[e, e]))])
      ) == ok

  test "[IMPL-DECISION G1073 item 12] a literal step a call builds past its limit is kept: 1,000 elements in the 30th list":
    # A step a call built was kept only while its tables fitted the call's
    # limit, which charges 16 entries an outcome since item 12's follow-up;
    # past it, each element of a list built the step again (Fable's v0.1.14
    # review): 1,000 elements took 1.4 s here and 8.1 s over 10,000
    # literals, against 49 ms and 53 ms in v0.1.13 (the Mac, release). A
    # call now keeps every step it builds, compact past its limit, as a root.
    # Here 35.5 units before; now at most 0.76, and 1.52 on the CI's arm
    # runner in release (a single time, beside a build). The least of three
    # is bound at five.
    let source = item11Shape("callstep", [2_000, 30])
    let c = acceptDocument(source, pinnedContext())
    require c.isOk
    let p = planned(schemaSetFor(c.get.model, pinnedContext()))
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    proc value(last: openArray[CborValue]): CborValue =
      var es = @[(cbor("a"), cborArray()), (cbor("a2"), cborArray())]
      for i in 0 ..< 29:
        es.add((cbor("c" & base36(i)), cborArray(@[cbor("l0")])))
      es.add((cbor("ct"), cborArray(@last)))
      cborMap(es)

    var xs: seq[CborValue]
    for i in 0 ..< 1_000:
      xs.add(cbor("l" & base36((i * 37) mod 2_000)))
    let x = value(xs)
    check p.normalize(0, "demo.go_request", value([])).isOk # identities filled
    var took = Inf
    for _ in 0 ..< 3:
      let t0 = cpuTime()
      check p.validates(0, body, x)
      took = min(took, seconds(t0))
    echo "  ",
      encodeCbor(x).len,
      " bytes validated in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 2),
      " units)"
    check took < 5.0 * unit
    # Each arm of the last list's choice, and a literal neither enumeration has.
    for (e, ok) in [
      (cbor("l" & base36(1_999)), true),
      (cbor("k" & base36(1_999)), true),
      (cborMap(@[(cbor("xt"), cbor(7'u64))]), true),
      (cbor("l" & base36(2_000)), false),
      (cbor("k0x"), false),
    ]:
      check p.validates(0, body, value([cbor("l1"), e, cbor("k1")])) == ok

  test "[IMPL-DECISION G1073 item 13] a map of 14,400 fields: each key of a value is looked up once":
    # Validation looked each field up among the value's entries, and each
    # entry among the schema's fields: 14,400 fields took 3.5 s to validate and
    # 60,000 68 s, as many units as a field's square (Fable's answer on the
    # tuple shape). Each key is now looked up by halves, once. Here 283 units
    # before; now at most 0.82, and 2.22 on the CI's arm runner in release (a
    # single time, beside a build). The least of three is bound at seven.
    var fs: seq[string]
    for i in 0 ..< 14_400:
      fs.add("c" & base36(i) & ": bool")
    let source = Head & request(fs)
    check source.len <= MaxDocumentBytes
    let c = acceptDocument(source, pinnedContext())
    require c.isOk
    let p = planned(schemaSetFor(c.get.model, pinnedContext()))
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    proc value(extra: openArray[CborEntry] = [], skip = -1): CborValue =
      var es: seq[CborEntry]
      for i in 0 ..< 14_400:
        if i != skip:
          es.add((cbor("c" & base36(i)), cbor(i mod 2 == 0)))
      es.add(@extra)
      cborMap(es)

    let x = value()
    let bytes = encodeCbor(x)
    check p.normalize(0, "demo.go_request", cborMap()).isErr # identities filled
    var took = Inf
    for _ in 0 ..< 3:
      let t0 = cpuTime()
      check p.validates(0, body, x)
      check p.normalizeBytes(0, "demo.go_request", bytes).isOk
      # A key the map does not have, after all of its own; a required field
      # missing, the last one.
      check not p.validates(0, body, value([(cbor("zz"), cbor(true))]))
      check not p.validates(0, body, value(skip = 14_399))
      check p.normalize(0, "demo.go_request", value(skip = 14_399)).isErr
      took = min(took, seconds(t0))
    echo "  ",
      bytes.len,
      " bytes, validated and normalized in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 2),
      " units)"
    check took < 7.0 * unit

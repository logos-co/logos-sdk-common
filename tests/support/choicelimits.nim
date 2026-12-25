## [IMPL-DECISION G1073] The contracts and the time unit of the four suites that
## hold choices at the INTERFACE §5.3 limits (a 1 MiB document, 65,536 schema
## nodes) to a time limit: `test_choice_limits.nim` and its `_budget`, `_calls`
## and `_prepared`. They were one suite until its MemorySanitizer check alone
## took 134 minutes on a slow x86_64 CI runner; apart, a runner's other build
## slots take them too. Each suite measures the unit for itself. The two limits
## are this file's own, from the spec: a suite that names `MaxDocumentBytes`
## imports `iface/accept` or `payload` without the library's.

import std/[algorithm, os, osproc, sequtils, strutils, times]
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/codegen/describe
import logos_sdk_common/iface/[accept, payload]
import logos_sdk_common/testing/hosttools

const
  MaxDocumentBytes* = 1 shl 20 ## INTERFACE §5.3
  MaxNodes* = 65_536 ## INTERFACE §5.3

func base36*(k: int): string =
  const digits = "0123456789abcdefghijklmnopqrstuvwxyz"
  var k = k
  while true:
    result.insert($digits[k mod 36], 0)
    k = k div 36
    if k == 0:
      break

func pairName*(a, b, arms: int, paired = false): string =
  ## With `paired`, the fields of the pairs (1, 2), (3, 4) ... come first in
  ## canonical order.
  if paired and a mod 2 == 1 and b == a + 1:
    "a" & base36(a)
  else:
    "p" & base36(a * arms + b)

func scanShape*(groups, perGroup: int, paired = false): string =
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

func rareShape*(perGroup: int): string =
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

func workArm*(fields: string, at = -1, value = 0): string =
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

func workShape*(textArms: int): string =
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

func scanValue*(groups, perGroup, group, arm: int): CborValue =
  ## A value of arm `arm` of group `group`: its required fields only.
  var es: seq[CborEntry]
  if groups > 1:
    es.add((cbor("g"), cbor(uint64(group))))
  for a in 0 ..< arm:
    es.add((cbor(pairName(a, arm, perGroup)), cbor(true)))
  cborMap(es)

func literalShape*(n: int): string =
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { c: demo.color }\n\ndemo.color =\n")
  for i in 0 ..< n:
    result.add(if i == 0: "  \"l" else: "  / \"l")
    result.add($i & "\"\n")

func kindShape*(n: int): string =
  ## `n` maps, each with a `kind` literal and eleven more fields.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
  for i in 0 ..< n:
    result.add(if i == 0: "  { kind: \"k" else: "  / { kind: \"k")
    result.add($i & "\"")
    for f in "abcdefghijk":
      result.add(", " & f & ": uint8")
    result.add(" }\n")

func kindValue*(i: int): CborValue =
  var es = @[(cbor("kind"), cbor("k" & $i))]
  for f in "abcdefghijk":
    es.add((cbor($f), cbor(uint64(i mod 256))))
  cborMap(es)

func chainShape*(n: int): string =
  ## Fable's shape (the review of G1073, §4 item 1): `n` arms of one field
  ## each, `{ f00000: uint8 } / { f00001: uint8 } / ...`. Each step of the
  ## construction drops one arm.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
  for i in 0 ..< n:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" f" & intToStr(i, 5) & ": uint8 }\n")

func chainListShape*(n: int): string =
  ## A list of `chainShape(n)`'s choice: `{ v: [* demo.c] }`.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: [* demo.c] }\n\ndemo.c =\n")
  for i in 0 ..< n:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" f" & intToStr(i, 5) & ": uint8 }\n")

func aliasShape*(n: int): string =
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

func enumeration*(name: string, n: int): string =
  ## `name = 0 / 1 / ... / n-1`.
  result = name & " =\n"
  for i in 0 ..< n:
    result.add(if i == 0: "  " else: "  / ")
    result.add($i & "\n")
  result.add("\n")

func enumFieldShape*(arms, lits: int): string =
  ## Fable's addendum A3.1, first shape, as a list: `{ v: [* demo.c] }`, where
  ## `demo.c` has `arms` arms `{ fNNNNN: demo.e }` and `demo.e` `lits`
  ## literals.
  result = "_module = \"demo_module\"\n\ndemo.go_response = {}\n\n"
  result.add("demo.go_request = { v: [* demo.c] }\n\ndemo.c =\n")
  for i in 0 ..< arms:
    result.add(if i == 0: "  {" else: "  / {")
    result.add(" f" & intToStr(i, 5) & ": demo.e }\n")
  result.add("\n" & enumeration("demo.e", lits))

func sharedEnumShape*(arms, lits: int): string =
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

func declChainShape*(n: int): string =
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

func spineShape*(d: int): string =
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

func anyTextShape*(literals, textArms: int): string =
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

func taggedUnionShape*(variants, choices: int): string =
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

func openArmShape*(chain, arms, lits: int): string =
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

func primitiveShape*(lits, maps, arms: int): string =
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

func referenceShape*(n: int): string =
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

func deterministic*(v: CborValue): seq[byte] =
  ## `v` with its map keys in deterministic order (RFC 8949 §4.2.1).
  if v.kind != ckMap:
    return encodeCbor(v)
  var es = v.entries
  es.sort(
    proc(x, y: CborEntry): int =
      cmp(encodedKey(x[0]), encodedKey(y[0]))
  )
  encodeCbor(cborMap(es))

proc seconds*(t0: float): float =
  ## The processor time this thread took since `t0`, a `cpuTime()` reading
  ## (on Windows, where C's `clock` is the wall clock, the time since `t0`).
  ## Other processes on a loaded machine do not count.
  cpuTime() - t0

proc plannedNow*(s: SchemaSet): PlannedSet =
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

const Head* = "_module = \"demo_module\"\n\ndemo.go_response = {}\n"

func enumeration*(name, prefix: string, n: int): string =
  result = "demo." & name & " = "
  for i in 0 ..< n:
    result.add((if i > 0: " / " else: "") & "\"" & prefix & base36(i) & "\"")
  result.add("\n")

func request*(fields: openArray[string]): string =
  "demo.go_request = {" & fields.join(", ") & "}\n"

func item11Shape*(kind: string, a: openArray[int]): string =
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

proc shapeHeld*(source: string): (int, Held, PlannedSet) =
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

const peaks* = declared(getMaxMem) and not deviceTarget
  ## The peak is measured in a process of its own: not on a phone, where an
  ## app starts no other process, nor where the allocator is malloc (the
  ## sanitizers), where Nim keeps no peak.

when peaks:
  # A run with `--item11-shape:<kind>:<numbers>` prepares that shape alone and
  # prints its peak: the tests measure the peak in a process of its own.
  if paramCount() >= 1 and paramStr(1).startsWith("--item11-shape:"):
    let parts = paramStr(1)["--item11-shape:".len .. ^1].split(":")
    let (held, _, _) =
      shapeHeld(item11Shape(parts[0], parts[1].split(",").mapIt(parseInt(it))))
    echo "held ", held, " peak ", getMaxMem()
    quit 0

  proc peakOf*(kind, numbers: string): int =
    ## The peak memory of preparing a shape, in a process of its own.
    let (output, code) = execCmdEx(
      quoteShell(getAppFilename()) & " --item11-shape:" & kind & ":" & numbers
    )
    doAssert code == 0, output
    for line in output.splitLines:
      if line.startsWith("held "):
        return parseInt(line.split(" ")[3])
    raiseAssert output

let unit* = block:
  ## [IMPL] The unit of these suites' time bounds: the least of three processor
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

proc refusedWithin*(source: string, error: string, limit: float) =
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

proc atLimits*(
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

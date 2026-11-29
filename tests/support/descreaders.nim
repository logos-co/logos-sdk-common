## Two readers of a binding description, for SDK-1's tests (DECISIONS G601;
## I180; Fable's format review §3.3). Each is written against
## sdk/src/logos_sdk_common/codegen/description.cddl alone, in describeh's style, and
## imports the CBOR value type only, so what it finds is what the format says
## and never what the library derives:
## - the plan reader walks a choice's `plan` over a value and names the arm it
##   reaches;
## - the role reader holds every C struct and half against the schema node at
##   its path: each member's role, raw name and path agree with the node, and
##   every field of a map node is covered once, in order;
## - the stem reader (Fable's F8) holds every def's and half's `local_stem`
##   against its type name and its owner's, and every body declaration of a
##   document the header declares against its one named def or half.

{.push raises: [].}

import std/[hashes, sequtils, strutils, tables]
import logos_sdk_common/cbor

func field(v: CborValue, key: string): CborValue =
  v.lookup(key).get(nil)

func text(v: CborValue, key: string): string =
  let x = v.field(key)
  if x.isNil or x.kind != ckText: "" else: x.text

func uintOf(v: CborValue, key: string): uint64 =
  let x = v.field(key)
  if x.isNil or x.kind != ckUint: 0 else: x.uint

func items(v: CborValue, key: string): seq[CborValue] =
  let x = v.field(key)
  if x.isNil or x.kind != ckArray:
    @[]
  else:
    x.items

func has(v: CborValue, key: string): bool =
  v.lookup(key).isSome

func isTrue(v: CborValue, key: string): bool =
  let x = v.field(key)
  not x.isNil and x.kind == ckSimple and x.simple == SimpleTrue

# The plan reader ------------------------------------------------------------------

func major(v: CborValue): uint64 =
  case v.kind
  of ckUint: 0
  of ckNint: 1
  of ckBytes: 2
  of ckText: 3
  of ckArray: 4
  of ckMap: 5
  of ckTag: 6
  of ckSimple, ckFloat: 7

func scalar(v: CborValue): bool =
  v.kind notin {ckArray, ckMap, ckTag}

func literalIs(v, lit: CborValue): bool =
  ## Whether `v` is the `lcn.description.plan_literal` `lit`.
  case lit.text("cbor")
  of "bool":
    v.kind == ckSimple and
      v.simple == (if lit.isTrue("value_bool"): SimpleTrue else: SimpleFalse)
  of "uint":
    v.kind == ckUint and v.uint == lit.uintOf("value_unsigned")
  of "nint":
    v.kind == ckNint and v.nint == lit.uintOf("value_negative")
  of "tstr":
    v.kind == ckText and v.text == lit.text("value_text")
  else:
    false

func member(v: CborValue, name: string): CborValue =
  for (k, x) in v.entries:
    if k.kind == ckText and k.text == name:
      return x
  nil

func falls(test, name: string, v, o: CborValue): bool =
  ## Whether `v` falls in the listed outcome `o` of `test`, `other` apart.
  let kind = o.text("outcome")
  case test
  of "major type":
    kind == "major" and major(v) == o.uintOf("major")
  of "scalar literal":
    case kind
    of "literal":
      v.scalar and v.literalIs(o.field("literal"))
    of "not-applicable":
      not v.scalar
    else:
      false
  of "tuple length":
    case kind
    of "length":
      v.kind == ckArray and uint64(v.items.len) == o.uintOf("length")
    of "not-applicable":
      v.kind != ckArray
    else:
      false
  of "map-field literal":
    if v.kind != ckMap:
      return kind == "not-applicable"
    let x = v.member(name)
    case kind
    of "absent":
      x.isNil
    of "literal":
      not x.isNil and x.literalIs(o.field("literal"))
    else:
      false
  else:
    false

func observed(test, name: string, v: CborValue): bool =
  ## Whether `test` observes anything of `v`: the values `other` can take.
  case test
  of "scalar literal":
    v.scalar
  of "tuple length":
    v.kind == ckArray
  of "map-field literal":
    v.kind == ckMap and not v.member(name).isNil
  else:
    false

func planArm*(plan, v: CborValue): int =
  ## The canonical arm index the `lcn.description.plan` `plan` leads `v` to,
  ## or -1 where the outcome `v` falls in keeps no candidate.
  var p = plan
  while p.text("plan") == "test":
    let (test, name) = (p.text("test"), p.text("field"))
    var next: CborValue = nil
    var taken = false
    for b in p.items("branches"):
      let o = b.field("outcome")
      if o.text("outcome") != "other" and falls(test, name, v, o):
        (next, taken) = (b.field("next"), true)
        break
    if not taken and observed(test, name, v):
      for b in p.items("branches"):
        if b.field("outcome").text("outcome") == "other":
          next = b.field("next")
    if next.isNil:
      return -1
    p = next
  if p.text("plan") == "leaf":
    int(p.uintOf("arm"))
  else:
    -1

# The role reader ------------------------------------------------------------------

func step(n, s: CborValue): CborValue =
  ## The node one `lcn.description.segment` below `n`, or nil.
  if n.isNil:
    return nil
  case s.text("segment")
  of "field":
    for f in n.items("fields"):
      if f.text("name") == s.text("field"):
        return f.field("node")
    nil
  of "list-element":
    n.field("element")
  of "tuple-position", "choice-arm":
    let xs = n.items(if s.text("segment") == "tuple-position": "items" else: "arms")
    let i = int(s.uintOf("index"))
    if i < xs.len:
      xs[i]
    else:
      nil
  else:
    nil

func walk(n: CborValue, path: openArray[CborValue]): CborValue =
  result = n
  for s in path:
    result = result.step(s)

func body(v: CborValue, doc: int, name: string): CborValue =
  let docs = v.items("documents")
  if doc >= docs.len:
    return nil
  for d in docs[doc].items("declarations"):
    if d.text("name") == name:
      return d.field("body")
  nil

func shown(path: openArray[CborValue]): string =
  ## A path as text, for a finding.
  var parts: seq[string]
  for s in path:
    case s.text("segment")
    of "field":
      parts.add("." & s.text("field"))
    of "list-element":
      parts.add("[*]")
    else:
      parts.add("[" & s.text("segment") & " " & $s.uintOf("index") & "]")
  parts.join("")

func samePath(a, b: openArray[CborValue]): bool =
  if a.len != b.len:
    return false
  for i in 0 ..< a.len:
    if a[i] != b[i]:
      return false
  true

func fieldSegment(name: string): CborValue =
  cborMap((cbor("segment"), cbor("field")), (cbor("field"), cbor(name)))

func indexSegment(kind: string, i: int): CborValue =
  cborMap((cbor("segment"), cbor(kind)), (cbor("index"), cbor(uint64(i))))

func exact(n: CborValue): int =
  ## A byte string's exact size, or -1.
  let s = n.field("size")
  if s.isNil or s.uintOf("min") != s.uintOf("max"):
    -1
  else:
    int(s.uintOf("min"))

func isBstr(n: CborValue): bool =
  n.text("node") == "primitive" and n.text("scalar") == "bstr"

type RoleReader = object
  v: CborValue
  defs: seq[CborValue]
  found: seq[string]

func defOf(r: RoleReader, key: string): CborValue =
  for d in r.defs:
    if d.text("key") == key:
      return d
  nil

func note(r: var RoleReader, where, what: string) =
  r.found.add(where & ": " & what)

proc embeds(
    r: var RoleReader, where: string, m: CborValue, at: seq[CborValue], x: CborValue
) =
  ## A `value` member standing for the node `x` at absolute path `at`: an
  ## inline composite is a def of the same owner at exactly that path, an
  ## empty tuple or `bstr .size 0` is one of the shared empty values, and
  ## anything else embeds no inline def.
  let kind = x.text("node")
  let inline =
    kind in ["map", "choice", "list"] or (kind == "tuple" and x.items("items").len > 0) or
    (x.isBstr and x.exact != 0)
  if not inline:
    if m.has("target") and '#' in m.text("target"):
      r.note(where, "embeds an inline def, but its node is a " & kind)
    return
  if not m.has("target"):
    r.note(where, "a " & kind & " node with no def")
    return
  let d = r.defOf(m.text("target"))
  if d.isNil:
    r.note(where, "embeds " & m.text("target") & ", which is no def")
  elif not samePath(d.items("path"), at):
    r.note(where, "embeds " & m.text("target") & ", which stands for another node")

proc expect(
    r: var RoleReader,
    where: string,
    ms: seq[CborValue],
    i: var int,
    role, raw: string,
    path: seq[CborValue],
): CborValue =
  ## The member at `i`, which must have `role`, `raw` and `path`; advances `i`.
  if i >= ms.len:
    r.note(where, "no member " & raw & " (" & role & ")")
    return nil
  let m = ms[i]
  inc i
  let w = where & " " & m.text("name")
  if m.text("role") != role:
    r.note(w, "role " & m.text("role") & ", the node needs " & role)
  if m.text("raw") != raw:
    r.note(w, "raw " & m.text("raw") & ", the node names it " & raw)
  if not samePath(m.items("path"), path):
    r.note(w, "path " & shown(m.items("path")) & ", the node is at " & shown(path))
  m

proc checkMembers(
    r: var RoleReader,
    where: string,
    n: CborValue,
    base: seq[CborValue],
    ms: seq[CborValue],
    half = false,
) =
  ## The members of a struct or half whose node is `n`, at absolute path
  ## `base`. Struct members follow INTERFACE §2.2-§2.3's shapes; a half's are a
  ## map's, and an empty half has none: `_empty` is a struct's.
  var i = 0
  proc value(r: var RoleReader, raw: string, path: seq[CborValue], x: CborValue) =
    let m = r.expect(where, ms, i, "value", raw, path)
    if not m.isNil:
      r.embeds(where & " " & m.text("name"), m, base & path, x)

  proc pair(r: var RoleReader, first, second, a, b: string, path: seq[CborValue]) =
    discard r.expect(where, ms, i, first, a, path)
    discard r.expect(where, ms, i, second, b, path)

  case n.text("node")
  of "map":
    let fields = n.items("fields")
    if fields.len == 0 and not half:
      discard r.expect(where, ms, i, "empty", "_empty", @[])
    for f in fields:
      let name = f.text("name")
      let path = @[fieldSegment(name)]
      let x = f.field("node")
      if f.isTrue("optional"):
        discard r.expect(where, ms, i, "presence", "has_" & name, path)
      if x.isBstr and x.exact < 0:
        r.pair("bytes", "len", name, name & "_len", path)
      elif x.isBstr and x.exact > 0:
        let m = r.expect(where, ms, i, "array", name, path)
        if not m.isNil and m.uintOf("array_size") != uint64(x.exact):
          r.note(where & " " & name, "array_size is not the byte string's size")
      elif x.text("node") == "list":
        r.pair("list", "count", name, name & "_count", path)
      elif x.text("node") == "tuple" and x.items("items").len > 0:
        for j, item in x.items("items"):
          r.value(name & "_" & $j, path & indexSegment("tuple-position", j), item)
      else:
        r.value(name, path, x)
  of "list":
    r.pair("list", "count", "items", "count", @[])
  of "tuple":
    let xs = n.items("items")
    if xs.len == 0:
      discard r.expect(where, ms, i, "empty", "_empty", @[])
    for j, item in xs:
      r.value("item_" & $j, @[indexSegment("tuple-position", j)], item)
  of "primitive":
    if not n.isBstr:
      r.note(where, "a struct for a " & n.text("scalar"))
    elif n.exact < 0:
      r.pair("bytes", "len", "data", "len", @[])
    elif n.exact > 0:
      let m = r.expect(where, ms, i, "array", "data", @[])
      if not m.isNil and m.uintOf("array_size") != uint64(n.exact):
        r.note(where & " data", "array_size is not the byte string's size")
    else:
      discard r.expect(where, ms, i, "empty", "_empty", @[])
  else:
    r.note(where, "a struct for a " & n.text("node") & " node")
  if i < ms.len:
    r.note(where, $(ms.len - i) & " member(s) no part of the node stands for")

func indexed(label: string): bool =
  label.len > 0 and label.allCharsInSet(Digits)

func worded(label: string): bool =
  ## A capitalized atom or token, or a reference arm's `<namespace>_<Type>`:
  ## it starts with a letter, so it is never all digits.
  label.len > 0 and label[0] in Letters

proc checkChoice(r: var RoleReader, where: string, n: CborValue, d: CborValue) =
  ## A choice's arms: one `value` member per arm that is not a direct literal,
  ## in its cases' order. Every case has a word or every case its arm's index
  ## as its label, and the labels are distinct. A derived choice's constants
  ## and members are named by the label; the common document's by the arm's
  ## index, whatever its labels (description.cddl, `c_case`).
  if n.text("node") != "choice":
    r.note(where, "a choice def for a " & n.text("node") & " node")
    return
  let (arms, ms) = (n.items("arms"), d.items("members"))
  let docs = r.v.items("documents")
  let doc = int(d.uintOf("doc"))
  let common = doc < docs.len and docs[doc].text("role") == "common"
  let cases = d.items("cases")
  let labels = cases.mapIt(it.text("label"))
  if not (labels.allIt(it.indexed) or labels.allIt(it.worded)):
    r.note(where, "its labels mix words and indices: " & labels.join(", "))
  if labels.deduplicate.len != labels.len:
    r.note(where, "two cases share a label")
  var i = 0
  for c in cases:
    let (label, arm) = (c.text("label"), int(c.uintOf("arm")))
    if label.indexed and label != $arm:
      r.note(where & " " & c.text("name"), "its index label is not its arm " & $arm)
    let spelled = (if common: $arm else: label)
    if not c.text("name").endsWith(spelled):
      r.note(where & " " & c.text("name"), "is not named by " & spelled)
    if arm >= arms.len:
      r.note(where & " " & c.text("name"), "selects no arm")
      continue
    if arms[arm].text("node") == "literal":
      continue
    let path = @[indexSegment("choice-arm", arm)]
    let m = r.expect(where, ms, i, "value", "arm_" & spelled, path)
    if not m.isNil:
      r.embeds(where & " " & m.text("name"), m, d.items("path") & path, arms[arm])
  if i < ms.len:
    r.note(where, $(ms.len - i) & " member(s) no arm stands for")

proc checkEnum(r: var RoleReader, where: string, n: CborValue, d: CborValue) =
  ## A status enum's cases: each arm of its choice is a `uint64` literal,
  ## selected by exactly one case, whose value is the literal and whose label
  ## no other case has. An enum has no members.
  if n.text("node") != "choice":
    r.note(where, "an enum def for a " & n.text("node") & " node")
    return
  let arms = n.items("arms")
  var seen = newSeq[bool](arms.len)
  var labels: seq[string]
  for c in d.items("cases"):
    let (name, arm) = (c.text("name"), int(c.uintOf("arm")))
    let w = where & " " & name
    if arm >= arms.len:
      r.note(w, "selects no arm")
      continue
    if seen[arm]:
      r.note(w, "selects an arm another case selects")
    seen[arm] = true
    let a = arms[arm]
    if a.text("node") != "literal" or a.field("literal").text("scalar") != "uint64" or
        a.field("literal").uintOf("value_unsigned") != c.uintOf("value"):
      r.note(w, "its value is not its arm's literal")
    let label = c.text("label")
    if label.len == 0 or label in labels:
      r.note(w, "has no label of its own")
    labels.add(label)
  for i, s in seen:
    if not s:
      r.note(where, "arm " & $i & " has no case")
  if d.items("members").len > 0:
    r.note(where, "an enum with members")

proc choicesUnder(n: CborValue, path: seq[CborValue], res: var seq[seq[CborValue]]) =
  ## The paths of the choice nodes at or below `n`, which is at `path`.
  if n.isNil:
    return
  case n.text("node")
  of "choice":
    res.add(path)
    for i, a in n.items("arms"):
      choicesUnder(a, path & indexSegment("choice-arm", i), res)
  of "map":
    for f in n.items("fields"):
      choicesUnder(f.field("node"), path & fieldSegment(f.text("name")), res)
  of "list":
    choicesUnder(
      n.field("element"), path & cborMap((cbor("segment"), cbor("list-element"))), res
    )
  of "tuple":
    for i, x in n.items("items"):
      choicesUnder(x, path & indexSegment("tuple-position", i), res)
  else:
    discard

proc roleFindings*(v: CborValue): seq[string] =
  ## Every disagreement between the C layout of the description `v` and its
  ## schema nodes; none for a description whose layout is the schema's.
  let c = v.field("c")
  var r = RoleReader(v: v, defs: c.items("defs"))
  for d in r.defs:
    let kind = d.text("def")
    if kind == "alias":
      continue
    let key = d.text("key")
    let node = v.body(int(d.uintOf("doc")), key.split('#')[0]).walk(d.items("path"))
    if node.isNil:
      r.note(key, "its path leads to no node")
    elif kind == "choice":
      r.checkChoice(key, node, d)
    elif kind == "enum":
      r.checkEnum(key, node, d)
    else:
      r.checkMembers(key, node, d.items("path"), d.items("members"))
  # Every choice node of a document the header declares (not an earlier
  # contract's) has a choice or enum def: the names of its arms.
  for i, doc in v.items("documents"):
    if doc.text("place") == "extends":
      continue
    for decl in doc.items("declarations"):
      if decl.text("kind") == "method":
        continue
      let owner = decl.text("name")
      var paths: seq[seq[CborValue]]
      choicesUnder(decl.field("body"), @[], paths)
      for p in paths:
        let named = r.defs.anyIt(
          it.text("def") in ["choice", "enum"] and int(it.uintOf("doc")) == i and
            it.text("key").split('#')[0] == owner and samePath(it.items("path"), p)
        )
        if not named:
          r.note(owner & shown(p), "a choice node with no choice or enum def")
  for h in c.items("halves"):
    let name = h.text("name")
    let node = v.body(int(h.uintOf("doc")), name)
    if node.isNil:
      r.note(name, "names no declaration")
    elif node.text("node") != "map":
      r.note(name, "a half of a " & node.text("node") & " declaration")
    else:
      r.checkMembers(name, node, @[], h.items("members"), half = true)
  r.found

func membersRead*(v: CborValue): int =
  ## How many struct, choice and half members the description `v` has: what
  ## the role reader held against the schema.
  let c = v.field("c")
  for d in c.items("defs"):
    result += d.items("members").len
  for h in c.items("halves"):
    result += h.items("members").len

type StemOwners* = object
  ## How many inline defs the stem reader held against a named def's stem, and
  ## how many against a half's.
  byDef*, byHalf*: int

proc stemFindings*(v: CborValue, owners: var StemOwners): seq[string] =
  ## Every disagreement between a def's or half's `local_stem` and the format's
  ## rules (description.cddl, `c_def`): `type_name` is
  ## `logos_<c_namespace>_<local_stem>_t`, or `logos_<local_stem>_t` in a
  ## document of role `common`; an inline def's stem extends its owner's, the
  ## named def or half its key names; and every body declaration of a document
  ## the header declares has exactly one named def or half. Methods are not
  ## counted, nor the common document's method request and response, which have
  ## no C declaration (INTERFACE §2.1). The metadata rules (`_module`,
  ## `_interface`, `_implements`, `_sensitive`) are not declarations of a
  ## description at all.
  let c = v.field("c")
  let docs = v.items("documents")
  var found: seq[string]
  var stems: Table[(int, string), (string, bool)] # its stem, and whether a half
  var count: Table[(int, string), int]
  for d in c.items("defs"):
    let (key, i, stem) = (d.text("key"), int(d.uintOf("doc")), d.text("local_stem"))
    if i >= docs.len:
      found.add(key & ": names no document")
      continue
    let want =
      if docs[i].text("role") == "common":
        "logos_" & stem & "_t"
      else:
        "logos_" & docs[i].text("c_namespace") & "_" & stem & "_t"
    if stem.len == 0 or d.text("type_name") != want:
      found.add(
        key & ": local_stem \"" & stem & "\" does not spell its type name " &
          d.text("type_name")
      )
    if '#' notin key:
      stems[(i, key)] = (stem, false)
      count.mgetOrPut((i, key), 0).inc
  for h in c.items("halves"):
    let (name, i, stem) = (h.text("name"), int(h.uintOf("doc")), h.text("local_stem"))
    if stem.len == 0:
      found.add(name & ": a half with no local_stem")
    stems[(i, name)] = (stem, true)
    count.mgetOrPut((i, name), 0).inc
  for d in c.items("defs"):
    let key = d.text("key")
    if '#' notin key:
      continue
    let i = int(d.uintOf("doc"))
    let owner = key.split('#')[0]
    if (i, owner) notin stems:
      found.add(key & ": an inline def whose owner has no named def or half")
      continue
    let (stem, half) = stems.getOrDefault((i, owner))
    if not d.text("local_stem").startsWith(stem & "_"):
      found.add(key & ": local_stem does not extend its owner's, " & stem)
    elif half:
      inc owners.byHalf
    else:
      inc owners.byDef
  for i, doc in docs:
    if doc.text("place") == "extends":
      continue
    let common = doc.text("role") == "common"
    for decl in doc.items("declarations"):
      let kind = decl.text("kind")
      if kind == "method" or (common and kind in ["method-request", "method-response"]):
        continue
      let name = decl.text("name")
      let n = count.getOrDefault((i, name))
      if n != 1:
        found.add(name & ": " & $n & " named defs and halves, not one")
  found

proc stemFindings*(v: CborValue): seq[string] =
  var owners: StemOwners
  stemFindings(v, owners)

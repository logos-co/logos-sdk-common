## [IMPL] (DECISIONS G1072) The refused names' fixtures: one binding description
## for each rule of `codegen/descnames.nim` that refuses a text, which every
## description reader must refuse for the field it names (A428-SR-01,
## A429-SC-01, A430-CM-06).
##
## Each is `coverage_module.lcnbd` with one text changed (`stem.lcnbd` also has
## the header names that follow from its stem), and with every root and
## subtree root that text feeds computed again, wherever the description
## carries it (the call-surface descriptor's schema root included). So a
## reader that checks roots before names still reaches the name, and the name
## is what it refuses. `bad_names.tsv` beside them lists each file, its rule and
## the path of the field it changes, from the description's root.
##
## `tools/regen_common.nim` writes them under `testing/generated/bad_names/`;
## tests/test_describe.nim checks that they are current and that the common
## reader refuses each for its field.

import std/[os, strutils, tables]
import results
import logos_sdk_common/[cbor, hash]
import logos_sdk_common/commitment
import logos_sdk_common/codegen/[describe, descnames]
import ./[fixturegen_common, testdirs]

export descnames

type BadName* = object
  file*: string ## the fixture's file name
  rule*: TextRule ## the rule the changed text breaks
  field*: string ## the changed field's path, from the description's root

template badNamesDir*(): string =
  generatedDir / "bad_names"

const badNamesManifest* = "bad_names.tsv"

func field(v: CborValue, key: string): CborValue =
  v.lookup(key).get(nil)

func list(v: CborValue, key: string): seq[CborValue] =
  let x = v.field(key)
  if x.isNil or x.kind != ckArray:
    @[]
  else:
    x.items

func text(v: CborValue, key: string): string =
  let x = v.field(key)
  if x.isNil or x.kind != ckText: "" else: x.text

proc put(v: CborValue, key: string, x: CborValue) =
  for e in v.entries.mitems:
    if e.key.kind == ckText and e.key.text == key:
      e.value = x
      return
  raiseAssert "no field " & key

proc indexOf(xs: seq[CborValue], key, value: string): int =
  for i, x in xs:
    if x.text(key) == value:
      return i
  raiseAssert "no item with " & key & " " & value

proc digestOf(v: CborValue): Digest =
  doAssert v.kind == ckBytes and v.bytes.len == DigestLen
  for i in 0 ..< DigestLen:
    result[i] = v.bytes[i]

proc swapDigests(v: CborValue, swaps: Table[Digest, Digest]) =
  ## Every 32-byte string of `v` that `swaps` names, replaced.
  var work = @[v]
  while work.len > 0:
    let x = work.pop()
    case x.kind
    of ckMap:
      for e in x.entries.mitems:
        if e.value.kind == ckBytes and e.value.bytes.len == DigestLen and
            e.value.digestOf in swaps:
          e.value = cbor(swaps[e.value.digestOf])
        else:
          work.add(e.value)
    of ckArray:
      for item in x.items.mitems:
        if item.kind == ckBytes and item.bytes.len == DigestLen and
            item.digestOf in swaps:
          item = cbor(swaps[item.digestOf])
        else:
          work.add(item)
    else:
      discard

proc recomputeRoots(v: CborValue): Result[void, string] =
  ## The root and the declarations' subtree roots of each document of `v`
  ## computed again from its model, and each one that changed replaced
  ## wherever `v` carries it, the call-surface descriptor included.
  var swaps: Table[Digest, Digest]
  for doc in v.list("documents"):
    let m = ?documentModel(doc)
    if schemaRoot(m) != doc.field("root").digestOf:
      swaps[doc.field("root").digestOf] = schemaRoot(m)
    for j, d in doc.list("declarations"):
      let now = declarationRoot(m, m.declarations[j])
      if now != d.field("subtree").digestOf:
        swaps[d.field("subtree").digestOf] = now
  if swaps.len == 0:
    return ok()
  v.swapDigests(swaps)
  let b = v.field("binding")
  if not b.isNil and not b.field("call_surface").isNil:
    let surface = decodeCbor(b.field("call_surface").bytes).valueOr:
      return err($error)
    surface.swapDigests(swaps)
    b.put("call_surface", cbor(encodeCbor(surface)))
  ok()

const injected = "; } int injected(void); struct z {"

proc edit(name: string, v: CborValue): (TextRule, string) =
  ## Changes the text of fixture `name` in `v`: its rule and the field's path.
  let doc = v.list("documents")[0]
  let decls = doc.list("declarations")
  let c = v.field("c")
  let defs = c.list("defs")
  case name
  of "field_name":
    let d = decls.indexOf("name", "coverage.widths")
    let fields = decls[d].field("body").list("fields")
    let f = fields.indexOf("name", "small")
    fields[f].put("name", cbor("small" & injected))
    (trFieldName, "documents[0].declarations[" & $d & "].body.fields[" & $f & "].name")
  of "qualified_name":
    let d = decls.indexOf("name", "coverage.widths")
    decls[d].put("name", cbor("coverage.widths" & injected))
    (trQualifiedName, "documents[0].declarations[" & $d & "].name")
  of "bounded_name":
    let calls = v.field("surface").list("methods")
    let m = calls.indexOf("bare", "mark")
    calls[m].put("bare", cbor("mark" & 'x'.repeat(125)))
    (trBoundedName, "surface.methods[" & $m & "].bare")
  of "module_name":
    v.field("binding").put("module", cbor("coverage_module\nextra_argument"))
    (trModuleName, "binding.module")
  of "document_module_name":
    doc.put("module_name", cbor("coverage_module" & injected))
    (trModuleName, "documents[0].module_name")
  of "c_identifier":
    let d = defs.indexOf("key", "coverage.widths")
    let members = defs[d].list("members")
    let m = members.indexOf("name", "small")
    members[m].put("name", cbor("small" & injected))
    (trCIdentifier, "c.defs[" & $d & "].members[" & $m & "].name")
  of "stem":
    c.put("stem", cbor("../coverage_module"))
    c.put(
      "headers", cborArray(cbor("../coverage_module_types.h"), cbor("logos_types.h"))
    )
    (trCIdentifier, "c.stem")
  of "c_type":
    let d = defs.indexOf("key", "coverage.widths")
    let members = defs[d].list("members")
    let m = members.indexOf("name", "small")
    members[m].put("ctype", cbor("uint8_t" & injected & " uint8_t"))
    (trCType, "c.defs[" & $d & "].members[" & $m & "].ctype")
  of "def_key":
    let d = defs.indexOf("key", "coverage.widths")
    defs[d].put("key", cbor("coverage.widths */ int injected(void); /*"))
    (trDefKey, "c.defs[" & $d & "].key")
  of "case_label":
    let d = defs.indexOf("key", "coverage.flag")
    let cases = defs[d].list("cases")
    cases[0].put("label", cbor(cases[0].text("label") & " */ int injected(void); /*"))
    (trCaseLabel, "c.defs[" & $d & "].cases[0].label")
  of "headers":
    c.put(
      "headers", cborArray(cbor("coverage_module_types.h"), cbor("../logos_types.h"))
    )
    (trHeaders, "c.headers")
  of "model_id":
    # [SPEC BCP §5.5] No `logos.` id of our own, even here: an assigned one in
    # the wrong field, the hash profile's.
    doc.put("model_id", cbor(SpecProfile.profileId))
    (trModelId, "documents[0].model_id")
  of "pin":
    v.field("context").put("hash_suite", cbor(SpecProfile.profileId))
    (trPin, "context.hash_suite")
  else:
    raiseAssert "no refused-name fixture " & name

const badNameFiles* = [
  "field_name", "qualified_name", "bounded_name", "module_name", "document_module_name",
  "c_identifier", "stem", "c_type", "def_key", "case_label", "headers", "model_id",
  "pin",
]

proc baseDescription(): Result[seq[byte], string] =
  ## `coverage_module.lcnbd`, as `lcn-common describe` writes it now.
  let f = DescriptionFixture(
    file: "coverage_module.lcnbd", primary: fixtureDir / "coverage_module.cddl"
  )
  describe(?f.described)

proc edited*(edit: proc(v: CborValue)): Result[seq[byte], string] =
  ## `coverage_module.lcnbd` changed by `edit`, with the roots its change
  ## feeds computed again, for a test of a rule beyond the table.
  let v = decodeCbor(?baseDescription()).valueOr:
    return err($error)
  edit(v)
  ?recomputeRoots(v)
  ok(encodeCbor(v))

proc badName*(name: string): Result[(BadName, seq[byte]), string] =
  ## The fixture `name`: what it changes, and its bytes.
  let v = decodeCbor(?baseDescription()).valueOr:
    return err($error)
  let (rule, path) = edit(name, v)
  ?recomputeRoots(v)
  ok((BadName(file: name & ".lcnbd", rule: rule, field: path), encodeCbor(v)))

proc badNames*(): Result[seq[(BadName, seq[byte])], string] =
  ## Every fixture, in `badNameFiles` order.
  var all: seq[(BadName, seq[byte])]
  for name in badNameFiles:
    all.add(?badName(name))
  ok(all)

proc manifest*(all: openArray[(BadName, seq[byte])]): string =
  ## `bad_names.tsv`: file, rule, field path, one fixture per line.
  result = "# file\trule\tfield (DECISIONS G1072; written by `nimble regen`)\n"
  for (b, _) in all:
    result.add(b.file & "\t" & $b.rule & "\t" & b.field & "\n")

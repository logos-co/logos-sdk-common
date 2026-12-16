## The schema documents a value's references reach, and what a primitive or
## literal node accepts: the base that choice validity, arm selection and
## validation share (`selection.nim`, `choice.nim`).

{.push raises: [].}

import std/tables
import ../cbor
import ../hash/hashinput
import ../base/hex
import ./schema

type SchemaSet* = object
  ## The schema documents a model's references reach. `docs[0]` is the model
  ## itself; imported references resolve by their (schema root, subtree root).
  docs*: seq[SchemaModel]
  imported: Table[string, (int, string)]

const
  MaxCapacity* = high(uint64) ## "more values than any schema names"
  Utf8OneByte = 127'u64 ## U+0001..U+007F; Logos text excludes NUL

func importKey(i: SchemaImport): string =
  toHex(i.root) & toHex(i.subtree)

func addDocument*(
    s: var SchemaSet, m: SchemaModel, root: Digest, roots: seq[(string, Digest)]
) =
  ## Adds a dependency document; `roots` maps each declaration it exports to the
  ## subtree root that imported references to it carry.
  let idx = s.docs.len
  s.docs.add(m)
  for (name, subtree) in roots:
    s.imported[importKey(SchemaImport(root: root, subtree: subtree))] = (idx, name)

func schemaSet*(m: SchemaModel): SchemaSet =
  SchemaSet(docs: @[m])

func resolveRef*(s: SchemaSet, doc: int, n: SchemaNode): Opt[(int, Declaration)] =
  ## The document and type declaration the reference node `n` of `s.docs[doc]`
  ## names; none when it names nothing or a method.
  let (d, name) =
    if n.kind == snLocalRef:
      (doc, n.target)
    else:
      s.imported.getOrDefault(importKey(n.imported), (-1, ""))
  if d < 0:
    return Opt.none((int, Declaration))
  let decl = s.docs[d].find(name)
  if decl.isNone or decl.get.kind == dkMethod:
    return Opt.none((int, Declaration))
  Opt.some((d, decl.get))

func resolveImport*(s: SchemaSet, i: SchemaImport): Opt[(int, Declaration)] =
  ## [SPEC COMMITMENT §9.1] The one named type declaration an imported reference
  ## names: its schema root must be a supplied document's and its subtree root
  ## that of one of the document's named types.
  s.resolveRef(0, SchemaNode(kind: snImportedRef, imported: i)).filter(
    proc(t: (int, Declaration)): bool =
      t[1].kind == dkType
  )

# Scalars -------------------------------------------------------------------------

func literalValue*(s: ScalarData): CborValue =
  ## A literal's value as decoded CBOR, the form outcomes compare by.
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

func encodedKey*(v: CborValue): string =
  ## `v`'s deterministic encoding as a string: the key literals are compared,
  ## sorted (bytewise, as `cmpBytes`) and looked up by. In the marked scope the
  ## encoding is zeroed once copied [DECISIONS G276]; the caller zeroes the
  ## string.
  var b = encodeCbor(v)
  result = newString(b.len)
  for i, x in b:
    result[i] = char(x)
  wipeIfMarked(b)

func matches*(v, literal: CborValue): bool =
  ## Whether the payload item `v` encodes as the schema's `literal`. In the
  ## marked scope the item's encoding is zeroed after the comparison
  ## [DECISIONS G276].
  var mine = encodeCbor(v)
  result = mine == encodeCbor(literal)
  wipeIfMarked(mine)

func majorOf*(v: CborValue): uint8 =
  case v.kind
  of ckUint: 0
  of ckNint: 1
  of ckBytes: 2
  of ckText: 3
  of ckArray: 4
  of ckMap: 5
  of ckTag: 6
  of ckSimple, ckFloat: 7

func isScalar*(v: CborValue): bool =
  v.kind notin {ckArray, ckMap, ckTag}

func sizeBounds(n: SchemaNode): (uint64, uint64) =
  if n.size.isSome:
    n.size.get
  else:
    (0'u64, high(uint64))

func primitiveAccepts*(n: SchemaNode, v: CborValue): bool =
  ## Whether the decoded scalar `v` is a valid value of the primitive node `n`
  ## [SPEC COMMITMENT §9.1; INTERFACE §1.3 ranges].
  let (lo, hi) = n.sizeBounds
  case n.scalar
  of skBool:
    v.kind == ckSimple and v.simple in {SimpleFalse, SimpleTrue}
  of skUint8 .. skUint64:
    let top =
      case n.scalar
      of skUint8:
        uint64(high(uint8))
      of skUint16:
        uint64(high(uint16))
      of skUint32:
        uint64(high(uint32))
      else:
        high(uint64)
    v.kind == ckUint and v.uint <= top
  of skInt8 .. skInt64:
    let top =
      case n.scalar
      of skInt8:
        uint64(high(int8))
      of skInt16:
        uint64(high(int16))
      of skInt32:
        uint64(high(int32))
      else:
        uint64(high(int64))
    (v.kind == ckUint and v.uint <= top) or (v.kind == ckNint and v.nint <= top)
  of skTstr:
    v.kind == ckText and v.validUtf8 and '\0' notin v.text and
      uint64(v.text.len) in lo .. hi
  of skBstr:
    v.kind == ckBytes and uint64(v.bytes.len) in lo .. hi

func capacity*(n: SchemaNode): uint64 =
  ## How many distinct values the primitive accepts, saturating at `MaxCapacity`.
  case n.scalar
  of skBool:
    2
  of skUint8, skInt8:
    256
  of skUint16, skInt16:
    65536
  of skUint32, skInt32:
    1'u64 shl 32
  of skUint64, skInt64:
    MaxCapacity
  of skTstr, skBstr:
    let (lo, hi) = n.sizeBounds
    if hi >= 2:
      return MaxCapacity
    var c = 0'u64
    if lo == 0:
      c += 1
    if hi >= 1:
      c += (if n.scalar == skTstr: Utf8OneByte else: 256)
    c

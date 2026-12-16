## [IMPL] (DECISIONS G1072) What a binding description's reader refuses: one
## rule for each text field of `description.cddl`, applied to a description
## before anything is derived or rendered from it (A428-SR-01, A429-SC-01,
## A430-CM-06).
##
## Format version 1 types every name as plain text, and its schema language has
## no patterns. Each rule here is the one under which `describe` writes that
## field, so no description `describe` writes is refused, and the format is
## unchanged byte for byte. The common reader applies this table
## (`checkTexts`), then the naming rules of contract acceptance on every model
## it rebuilds (`describe.readDescription`). The Rust and C++ readers apply the
## same table: docs/LCN-COMMON.md §3.5.1 prints it (`rulesListing`), and
## tests/test_describe.nim checks that every text field of `description.cddl`
## has a rule here and that the listing is this table.

{.push raises: [].}

import std/[strutils]
import results
import ../cbor
import ../pins
import ../base/utf8clip
import ../commitment
import ../iface/names

export results

type
  TextRule* = enum
    trFieldName = "field name" ## one segment: `[a-z](_?[a-z0-9])*` (INTERFACE l.268-269)
    trQualifiedName = "qualified name"
      ## field-name segments joined by `.` (INTERFACE l.270)
    trBoundedName = "qualified name of at most 128 bytes"
      ## a namespace, a bare method name, an event name (INTERFACE §1.3-§1.5)
    trModuleName = "module name"
      ## `[a-z][a-z0-9_]*`, at most 64 bytes, no `_call_` or `_publish_`
      ## (RUNTIME l.284-285); `logos_` only when `system` is true
    trCIdentifier = "C identifier" ## `[A-Za-z_][A-Za-z0-9_]*`
    trCType = "C type" ## `(const )?` C identifier `(\*| const\*)*`
    trDefKey = "def key" ## a qualified name, then optionally `#` and `[A-Za-z0-9_]+`
    trCaseLabel = "case label" ## a C identifier or decimal digits
    trHeaders = "header names"
      ## exactly `<stem>_types.h`, `logos_types.h`; for the common schema,
      ## `logos_types.h` alone
    trModelId = "model id" ## equal to the context's `commitment_model`
    trPin = "pin" ## equal to the reader's own pin of the same name
    trFreeText = "free text" ## any text: written only through the escaping writer
    trUnwritten = "not written"
      ## no generator writes it today; one that starts to must escape or
      ## re-derive it

  TextField* =
    tuple
      owner: string ## the declaration of description.cddl whose map holds it
      field: string
      rule: TextRule

const TextRules*: seq[TextField] = @[
  ("lcn.description.context", "spec_revision", trPin),
  ("lcn.description.context", "commitment_model", trPin),
  ("lcn.description.context", "hash_profile", trPin),
  ("lcn.description.context", "hash_suite", trPin),
  ("lcn.description.context", "c_context_markers", trCIdentifier),
  ("lcn.description.binding", "module", trModuleName),
  ("lcn.description.binding", "module_c", trCIdentifier),
  ("lcn.description.binding", "async_api", trCIdentifier),
  ("lcn.description.symbol", "name", trCIdentifier),
  ("lcn.description.document", "namespace", trBoundedName),
  ("lcn.description.document", "c_namespace", trCIdentifier),
  ("lcn.description.document", "module_name", trModuleName),
  ("lcn.description.document", "model_id", trModelId),
  ("lcn.description.document", "source", trFreeText),
  ("lcn.description.method_declaration", "name", trQualifiedName),
  ("lcn.description.method_declaration", "request", trQualifiedName),
  ("lcn.description.method_declaration", "response", trQualifiedName),
  ("lcn.description.body_declaration", "name", trQualifiedName),
  ("lcn.description.node", "target", trQualifiedName),
  ("lcn.description.text_literal", "value_text", trFreeText),
  ("lcn.description.field", "name", trFieldName),
  ("lcn.description.plan", "field", trFieldName),
  ("lcn.description.plan_literal", "value_text", trFreeText),
  ("lcn.description.configuration", "root", trQualifiedName),
  ("lcn.description.surface_call", "bare", trBoundedName),
  ("lcn.description.surface_call", "name", trQualifiedName),
  ("lcn.description.surface_call", "namespace", trBoundedName),
  ("lcn.description.surface_call", "request", trQualifiedName),
  ("lcn.description.surface_call", "response", trQualifiedName),
  ("lcn.description.surface_emit", "id", trBoundedName),
  ("lcn.description.surface_emit", "namespace", trBoundedName),
  ("lcn.description.c_layout", "stem", trCIdentifier),
  ("lcn.description.c_layout", "headers", trHeaders),
  ("lcn.description.c_macro", "name", trCIdentifier),
  ("lcn.description.c_macro", "value", trUnwritten),
  ("lcn.description.c_doc_macro", "name", trCIdentifier),
  ("lcn.description.c_doc_macro", "value", trUnwritten),
  ("lcn.description.c_constraint", "name", trCIdentifier),
  ("lcn.description.c_constraint", "aliased", trCType),
  ("lcn.description.c_def", "key", trDefKey),
  ("lcn.description.c_def", "type_name", trCIdentifier),
  ("lcn.description.c_def", "local_stem", trCIdentifier),
  ("lcn.description.c_def", "aliased", trCType),
  ("lcn.description.c_def", "needs", trDefKey),
  ("lcn.description.c_def", "tag", trCIdentifier),
  ("lcn.description.c_def", "kind_name", trCIdentifier),
  ("lcn.description.c_case", "name", trCIdentifier),
  ("lcn.description.c_case", "label", trCaseLabel),
  ("lcn.description.c_member", "name", trCIdentifier),
  ("lcn.description.c_member", "raw", trCIdentifier),
  ("lcn.description.c_member", "ctype", trCType),
  ("lcn.description.c_member", "element", trCType),
  ("lcn.description.c_member", "target", trDefKey),
  ("lcn.description.c_member", "list_target", trDefKey),
  ("lcn.description.segment", "field", trFieldName),
  ("lcn.description.c_half", "name", trQualifiedName),
  ("lcn.description.c_half", "local_stem", trCIdentifier),
  ("lcn.description.c_method", "component", trCIdentifier),
  ("lcn.description.c_method", "name", trQualifiedName),
  ("lcn.description.c_method", "bare", trBoundedName),
  ("lcn.description.c_method", "request", trQualifiedName),
  ("lcn.description.c_method", "response", trQualifiedName),
  ("lcn.description.c_method", "fn_typedef", trCIdentifier),
  ("lcn.description.c_method", "call", trCIdentifier),
  ("lcn.description.c_param", "name", trCIdentifier),
  ("lcn.description.c_param", "ctype", trCType),
]

func ruleOf*(owner, field: string): Opt[TextRule] =
  ## The rule of the text field `field` of `owner`'s map.
  for (o, f, r) in TextRules:
    if o == owner and f == field:
      return Opt.some(r)
  Opt.none(TextRule)

# The rules ------------------------------------------------------------------------

func isCIdentifier*(s: string): bool =
  ## `[A-Za-z_][A-Za-z0-9_]*`
  if s.len == 0 or s[0] notin {'A' .. 'Z', 'a' .. 'z', '_'}:
    return false
  for c in s:
    if c notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}:
      return false
  true

func isCType*(s: string): bool =
  ## `(const )?` C identifier `(\*| const\*)*`
  var rest = s
  if rest.startsWith("const "):
    rest = rest[6 .. ^1]
  var i = 0
  while i < rest.len and rest[i] in {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}:
    inc i
  if not rest[0 ..< i].isCIdentifier:
    return false
  while i < rest.len:
    if rest[i] == '*':
      inc i
    elif rest.continuesWith(" const*", i):
      i += 7
    else:
      return false
  true

func isDefKey*(s: string): bool =
  ## A qualified name, then optionally `#` and `[A-Za-z0-9_]+`.
  let hash = s.find('#')
  let name =
    if hash < 0:
      s
    else:
      s[0 ..< hash]
  if checkQualifiedName(name).isErr:
    return false
  if hash < 0:
    return true
  let path = s[hash + 1 .. ^1]
  if path.len == 0:
    return false
  for c in path:
    if c notin {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}:
      return false
  true

func isCaseLabel*(s: string): bool =
  ## A C identifier or decimal digits.
  if s.isCIdentifier:
    return true
  if s.len == 0:
    return false
  for c in s:
    if c notin {'0' .. '9'}:
      return false
  true

func shown*(s: string): string =
  ## A name as an error quotes it: at most 64 bytes, escaped.
  const most = 64
  let cut = clipUtf8(s, most)
  toDiag(cbor(cut)) & (if cut.len < s.len: "..." else: "")

func pinOf(field: string): string =
  case field
  of "spec_revision": SpecRevision
  of "commitment_model": CommitmentModelId
  of "hash_profile": HashProfileId
  of "hash_suite": HashSuiteId
  else: ""

type RuleContext* = object
  ## What a rule needs beyond the text it checks, read from the description.
  system*: bool ## the description's `system`
  common*: bool ## the pinned common schema's description: one document of role common
  commitmentModel*: string ## the context's `commitment_model`

func checkText*(
    rule: TextRule, field, text: string, ctx: RuleContext
): Result[void, string] =
  ## One text value of the field `field` under `rule`; the error says why.
  let fail = shown(text) & " is not a " & $rule
  case rule
  of trFieldName:
    if not text.isSchemaIdentifier:
      return err(fail)
  of trQualifiedName:
    if checkQualifiedName(text).isErr:
      return err(fail)
  of trBoundedName:
    if checkQualifiedName(text).isErr:
      return err(fail)
    if text.len > 128:
      return err(shown(text) & " is longer than 128 bytes")
  of trModuleName:
    if checkModuleName(text, ctx.system).isErr:
      return err(fail)
  of trCIdentifier:
    if not text.isCIdentifier:
      return err(fail)
  of trCType:
    if not text.isCType:
      return err(fail)
  of trDefKey:
    if not text.isDefKey:
      return err(fail)
  of trCaseLabel:
    if not text.isCaseLabel:
      return err(fail)
  of trModelId:
    if text != ctx.commitmentModel:
      return err(
        shown(text) & " is not the context's commitment_model " &
          shown(ctx.commitmentModel)
      )
  of trPin:
    if text != pinOf(field):
      return err(shown(text) & " is not this reader's pin " & shown(pinOf(field)))
  of trHeaders, trFreeText, trUnwritten:
    discard # headers are a list rule (`checkHeaders`); the others take any text
  ok()

func checkHeaders*(headers: openArray[string], stem: string, common: bool): bool =
  ## The `headers` list: `<stem>_types.h`, `logos_types.h`; the common schema's
  ## description `logos_types.h` alone.
  if common:
    headers == ["logos_types.h"]
  else:
    headers == [stem & "_types.h", "logos_types.h"]

# Reading the format --------------------------------------------------------------

type TextShape* = enum
  tsNone ## no text
  tsText ## one text
  tsTextList ## a list of texts
  tsMixed ## a choice with a text arm: the format has none

func resolved*(m: SchemaModel, n: SchemaNode): (SchemaNode, string) =
  ## `n` with local references followed, and the declaration it ends in ("" for
  ## none). The format's references form no cycle without a container.
  var (n, owner) = (n, "")
  var hops = 0
  while not n.isNil and n.kind == snLocalRef and hops < 64:
    let d = m.find(n.target)
    if d.isNone or d.get.kind == dkMethod:
      return (nil, "")
    owner = d.get.name
    n = d.get.body
    inc hops
  (n, owner)

func isText(m: SchemaModel, n: SchemaNode): bool =
  let (r, _) = m.resolved(n)
  not r.isNil and r.kind == snPrimitive and r.scalar == skTstr

func shapeOf*(m: SchemaModel, n: SchemaNode): TextShape =
  ## How a field of the format with schema node `n` holds text.
  let (r, _) = m.resolved(n)
  if r.isNil:
    return tsNone
  if m.isText(r):
    return tsText
  if r.kind == snList and m.isText(r.element):
    return tsTextList
  if r.kind == snChoice:
    for a in r.arms:
      if m.isText(a):
        return tsMixed
  tsNone

func literalIs(lit: ScalarData, v: CborValue): bool =
  case lit.kind
  of skTstr:
    v.kind == ckText and v.text == lit.text
  of skBool:
    v.kind == ckSimple and v.simple == (if lit.boolean: SimpleTrue else: SimpleFalse)
  of skUint8 .. skUint64:
    v.kind == ckUint and v.uint == lit.unsigned
  else:
    false

func admits(m: SchemaModel, n: SchemaNode, v: CborValue): bool =
  ## Whether the map arm `n` admits the map `v` by its literal fields alone:
  ## each required field present, each literal or choice of literals matched,
  ## and no key it does not name. Enough to tell the format's arms apart.
  if v.kind != ckMap:
    return false
  for (k, _) in v.entries:
    if k.kind != ckText:
      return false
    var named = false
    for f in n.fields:
      if f.name == k.text:
        named = true
    if not named:
      return false
  for f in n.fields:
    let x = v.lookup(f.name)
    if x.isNone:
      if not f.optional:
        return false
      continue
    let (r, _) = m.resolved(f.node)
    if r.isNil:
      continue
    if r.kind == snLiteral:
      if not r.literal.literalIs(x.get):
        return false
    elif r.kind == snChoice and r.arms.len > 0:
      var literals = true
      var one = false
      for a in r.arms:
        if a.kind != snLiteral:
          literals = false
        elif a.literal.literalIs(x.get):
          one = true
      if literals and not one:
        return false
  true

type Pending = object
  node: SchemaNode
  value: CborValue
  owner: string
  path: string

func below(path, field: string): string =
  if path.len == 0:
    field
  else:
    path & "." & field

proc checkTexts*(
    m: SchemaModel, root: string, v: CborValue, ctx: RuleContext
): Result[void, string] =
  ## [IMPL] (DECISIONS G1072) Every text of the description `v`, a value of the
  ## format declaration `root` of `m` that the format check has passed, checked
  ## against its field's rule. The error names the field by its path from the
  ## description's root. A text field with no rule is refused: the completeness
  ## test keeps there being none. The walk keeps its work list on the heap.
  let top = m.find(root)
  if top.isNone or top.get.kind == dkMethod:
    return err("the format has no " & root)
  var work = @[Pending(node: top.get.body, value: v, owner: root, path: "")]
  while work.len > 0:
    let p = work.pop()
    var (n, owner) = m.resolved(p.node)
    if owner.len == 0:
      owner = p.owner
    if n.isNil:
      return err(p.path & ": a reference the format does not declare")
    case n.kind
    of snChoice:
      var picked: seq[(SchemaNode, string)]
      for a in n.arms:
        let (arm, armOwner) = m.resolved(a)
        if arm.isNil:
          continue
        let o = if armOwner.len > 0: armOwner else: owner
        case arm.kind
        of snMap:
          if m.admits(arm, p.value):
            picked.add((arm, o))
        of snList, snTuple:
          if p.value.kind == ckArray:
            picked.add((arm, o))
        else:
          discard # a scalar arm holds no field
      if p.value.kind == ckMap and picked.len != 1:
        return err(p.path & ": the description's map matches no one arm of the format")
      for (arm, o) in picked:
        work.add(Pending(node: arm, value: p.value, owner: o, path: p.path))
    of snMap:
      if p.value.kind != ckMap:
        continue
      for f in n.fields:
        let x = p.value.lookup(f.name)
        if x.isNone:
          continue
        let path = p.path.below(f.name)
        let shape = m.shapeOf(f.node)
        if shape == tsNone:
          work.add(Pending(node: f.node, value: x.get, owner: owner, path: path))
          continue
        let rule = ruleOf(owner, f.name).valueOr:
          return err(path & ": a text field with no rule (DECISIONS G1072)")
        if rule == trHeaders:
          var texts: seq[string]
          if x.get.kind == ckArray:
            for t in x.get.items:
              if t.kind == ckText:
                texts.add(t.text)
          let stem = p.value.lookup("stem")
          let s = if stem.isSome and stem.get.kind == ckText: stem.get.text else: ""
          if not checkHeaders(texts, s, ctx.common):
            return err(path & ": not the header names of the stem " & shown(s))
          continue
        case x.get.kind
        of ckText:
          checkText(rule, f.name, x.get.text, ctx).isOkOr:
            return err(path & ": " & error)
        of ckArray:
          for i, t in x.get.items:
            if t.kind == ckText:
              checkText(rule, f.name, t.text, ctx).isOkOr:
                return err(path & "[" & $i & "]: " & error)
        else:
          discard
    of snList:
      if p.value.kind == ckArray:
        for i in countdown(p.value.items.high, 0):
          work.add(
            Pending(
              node: n.element,
              value: p.value.items[i],
              owner: owner,
              path: p.path & "[" & $i & "]",
            )
          )
    of snTuple:
      if p.value.kind == ckArray:
        for i in countdown(min(n.items.len, p.value.items.len) - 1, 0):
          work.add(
            Pending(
              node: n.items[i],
              value: p.value.items[i],
              owner: owner,
              path: p.path & "[" & $i & "]",
            )
          )
    else:
      discard
  ok()

# The listing in docs/LCN-COMMON.md -----------------------------------------------

func rulesListing*(): string =
  ## The table as docs/LCN-COMMON.md §3.5.1 prints it, one line per field.
  result = "| Declaration | Field | Rule |\n|---|---|---|\n"
  for (o, f, r) in TextRules:
    result.add("| `" & o & "` | `" & f & "` | " & $r & " |\n")

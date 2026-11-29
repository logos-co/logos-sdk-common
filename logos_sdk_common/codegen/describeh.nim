## [IMPL] (DECISIONS G601; I180) `<stem>_types.h` printed again from a binding
## description alone. This is SDK-1's first completeness check: the
## description holds every C declaration the header makes. It is a renderer of
## the description, written apart from `cmap`'s own printing. It reads names,
## types and their order and derives none of them; only the header's fixed
## frame and INTERFACE §2.6's fixed module declarations are its own text.

{.push raises: [].}

import std/[algorithm, sequtils, strutils]
import results
import ../cbor

export results

func field(v: CborValue, key: string): CborValue =
  v.lookup(key).get(nil)

func text(v: CborValue, key: string): string =
  let x = v.field(key)
  if x.isNil: "" else: x.text

func uintOf(v: CborValue, key: string): uint64 =
  let x = v.field(key)
  if x.isNil: 0 else: x.uint

func items(v: CborValue, key: string): seq[CborValue] =
  let x = v.field(key)
  if x.isNil:
    @[]
  else:
    x.items

func has(v: CborValue, key: string): bool =
  v.lookup(key).isSome

func isTrue(v: CborValue, key: string): bool =
  let x = v.field(key)
  not x.isNil and x.kind == ckSimple and x.simple == SimpleTrue

func member(m: CborValue): string =
  if m.isTrue("recursive"):
    "const " & m.text("ctype") & "* " & m.text("name") & ";"
  elif m.has("array_size"):
    m.text("ctype") & " " & m.text("name") & "[" & $m.uintOf("array_size") & "];"
  else:
    m.text("ctype") & " " & m.text("name") & ";"

func definition(d: CborValue): Result[string, string] =
  ## A def's declaration. A def kind the format does not name is an error,
  ## never printed as some other kind.
  let (tag, typeName) = (d.text("tag"), d.text("type_name"))
  case d.text("def")
  of "alias":
    ok("typedef " & d.text("aliased") & " " & typeName & ";")
  of "struct":
    let body = d.items("members").mapIt("    " & member(it)).join("\n")
    if d.isTrue("forward"):
      ok("struct " & tag & " {\n" & body & "\n};")
    else:
      ok("typedef struct " & tag & " {\n" & body & "\n} " & typeName & ";")
  of "enum":
    # [SPEC INTERFACE §5.2] as the listing prints `logos_error_code_t`: the
    # values aligned two columns after the longest enumerator
    let cases = d.items("cases")
    let width = cases.mapIt(it.text("name").len).foldl(max(a, b), 0) + 2
    ok(
      "typedef enum {\n" &
        cases
        .mapIt(
          "    " & it.text("name").alignLeft(width) & "= " & $it.uintOf("value") & ","
        )
        .join("\n") & "\n} " & typeName & ";"
    )
  of "choice":
    let kind = d.text("kind_name")
    var e = "typedef uint32_t " & kind & ";\n"
    for c in d.items("cases"):
      e.add("#define " & c.text("name") & " " & $c.uintOf("value") & "u\n")
    var body = "    " & kind & " kind;"
    let arms = d.items("members")
    if arms.len > 0:
      body.add(
        "\n    union {\n" & arms.mapIt("        " & member(it)).join("\n") &
          "\n    } value;"
      )
    if d.isTrue("forward"):
      ok(e & "\nstruct " & tag & " {\n" & body & "\n};")
    else:
      ok(e & "\ntypedef struct " & tag & " {\n" & body & "\n} " & typeName & ";")
  else:
    err("a C def of an unknown kind: \"" & d.text("def") & "\" (" & d.text("key") & ")")

func params(m: CborValue): string =
  var ps: seq[string]
  for p in m.items("params"):
    if p.has("array_size"):
      ps.add(
        p.text("ctype") & " (*" & p.text("name") & ")[" & $p.uintOf("array_size") & "]"
      )
    else:
      ps.add(p.text("ctype") & " " & p.text("name"))
  "(\n" & ps.mapIt("    " & it).join(",\n") & "\n)"

func moduleSymbol(kind, name: string): string =
  ## [SPEC INTERFACE §2.6] A module symbol's fixed declaration, by its kind.
  case kind
  of "name":
    "const char* " & name & "(void);"
  of "init":
    "logos_result_t " & name & "(\n    const logos_module_init_input_t* input,\n" &
      "    logos_module_context_t** out_context\n);"
  of "destroy":
    "void " & name & "(logos_module_context_t* module);"
  of "call_surface":
    "const uint8_t* " & name & "(size_t* out_len);"
  of "free":
    "void " & name & "(logos_module_context_t* module, void* ptr);"
  else:
    "logos_result_t " & name & "(\n    logos_module_context_t* module,\n" &
      "    const char* method,\n    const uint8_t* params_cbor,\n" &
      "    size_t params_len,\n    uint8_t** out_response_cbor,\n" &
      "    size_t* out_response_len\n);"

func rootMacros(cns: string, root: seq[byte]): seq[(string, string)] =
  ## [SPEC INTERFACE §3.2] Root bytes 8*i .. 8*i+7, most significant first.
  for i in 0 .. 3:
    var h = "0x"
    for b in root[8 * i ..< 8 * i + 8]:
      h.add(toHex(int(b), 2).toLowerAscii)
    result.add(("LOGOS_DOCUMENT_" & cns & "_ROOT_" & $i, h & "ULL"))

func layoutDeclarations*(v: CborValue): Result[seq[string], string] =
  ## [IMPL] (DECISIONS G601) Each declaration of a description's C layout, as a
  ## header prints it: the constraint typedefs, the defs and the literal
  ## macros. The common description's are the ones `logos_types.h` makes.
  let c = v.field("c")
  var r: seq[string]
  for k in c.items("constraints"):
    r.add("typedef " & k.text("aliased") & " " & k.text("name") & ";")
  for d in c.items("defs"):
    r.add(?definition(d))
  for m in c.items("macros"):
    r.add("#define " & m.text("name") & " " & m.text("value"))
  ok(r)

func renderTypesHeader*(v: CborValue): Result[string, string] =
  ## [SPEC INTERFACE §2, §3.2] The contract header a checked description
  ## describes, byte for byte what `lcn-gen types` writes.
  let c = v.field("c")
  if c.items("headers").len < 2:
    return err("the description describes no contract header")
  let name = c.text("stem")
  let ctx = v.field("context")
  var h =
    "/* " & name & "_types.h: generated by lcn-gen.\n" &
    " * INTERFACE §2.1-§2.6, §3.2: C types, method typedefs and, for a module\n" &
    " * binding, its provider functions and module symbols. Do not edit. */\n\n" &
    "#include \"logos_types.h\"\n" &
    "#if !defined(LOGOS_C_MAPPING_REVISION) || LOGOS_C_MAPPING_REVISION != " &
    $ctx.uintOf("c_mapping_revision") &
    "u\n#error \"Incompatible Logos C mapping\"\n#endif\n"
  for m in ctx.items("c_context_markers"):
    h.add(
      "#if !defined(" & m.text & ") || " & m.text & " != 1\n" &
        "#error \"Incompatible Logos commitment context\"\n#endif\n"
    )
  h.add("\n#ifdef __cplusplus\nextern \"C\" {\n#endif\n")
  let constraints = c.items("constraints")
  if constraints.len > 0:
    h.add(
      "\n" &
        constraints
        .mapIt("typedef " & it.text("aliased") & " " & it.text("name") & ";")
        .join("\n") & "\n"
    )
  let defs = c.items("defs")
  let methods = c.items("methods")
  # Supporting groups first, then interfaces, then the primary document: each
  # group uses only the ones before it. Earlier contracts are not in the header.
  let docs = v.items("documents")
  var order: seq[int]
  for i, d in docs:
    if d.text("place") != "extends":
      order.add(i)
  order.reverse()
  for i in order:
    let d = docs[i]
    let cns = d.text("c_namespace")
    let guard = "LOGOS_DOCUMENT_" & cns & "_DEFINED"
    let ms = rootMacros(cns, d.field("root").bytes)
    h.add("\n/* " & d.text("role") & " document " & d.text("namespace") & " */\n")
    h.add("#ifdef " & guard & "\n#if ")
    h.add(
      ms.mapIt("!defined(" & it[0] & ") || " & it[0] & " != " & it[1]).join(
        " || \\\n    "
      )
    )
    h.add(
      "\n#error \"Conflicting Logos schema document " & d.text("namespace") &
        "\"\n#endif\n#else\n"
    )
    h.add("#define " & guard & " 1\n")
    for (n, x) in ms:
      h.add("#define " & n & " " & x & "\n")
    var items: seq[string]
    for k in d.items("c_constants"):
      items.add("#define " & k.text("name") & " " & k.text("value"))
    for m in c.items("macros"):
      if m.uintOf("doc") == uint64(i):
        items.add("#define " & m.text("name") & " " & m.text("value"))
    var forwards = defs.filterIt(it.uintOf("doc") == uint64(i) and it.isTrue("forward"))
    forwards.sort(
      proc(a, b: CborValue): int =
        cmp(a.text("key"), b.text("key"))
    )
    for f in forwards:
      items.add("typedef struct " & f.text("tag") & " " & f.text("type_name") & ";")
    for x in defs:
      if x.uintOf("doc") == uint64(i):
        items.add(?definition(x))
    for m in methods:
      if m.uintOf("doc") == uint64(i):
        items.add(
          "typedef logos_result_t (*" & m.text("fn_typedef") & ")" & params(m) & ";"
        )
    if items.len > 0:
      h.add("\n" & items.join("\n\n") & "\n")
    h.add("#endif /* " & guard & " */\n")
  if v.has("binding"):
    h.add("\n/* module binding " & name & " */\n")
    for k in c.items("module_constants"):
      h.add("#define " & k.text("name") & " " & k.text("value") & "\n")
    for m in methods:
      if m.has("call"):
        h.add("\nlogos_result_t " & m.text("call") & params(m) & ";\n")
    for s in c.items("module_symbols"):
      h.add("\n" & moduleSymbol(s.text("kind"), s.text("name")) & "\n")
  h.add("\n#ifdef __cplusplus\n}\n#endif\n")
  ok(h)

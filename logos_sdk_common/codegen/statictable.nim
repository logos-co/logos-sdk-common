## `lcn-common static-table`: a module's linker export list as the symbol table a host
## registers for `direct_static` (LOADER §3 l.185-187; RUNTIME §13.3 l.3906-3919;
## mobile plan M2.1) [IMPL].
##
## A host that links a module library at build time (D11, G106) registers it with
## `logos_runtime_register_binding` and needs no `dlsym`: `<module>_static.c` declares
## each ABI symbol the module's linker list names and fills a
## `logos_runtime_native_symbol_t` table and a `logos_runtime_native_binding_t` with
## them, and `<module>_static.h` declares the two. The input is the list every SDK
## already writes beside a module (DECISIONS G341): an ld64 exported-symbols list
## (`.exports`, or `.exp` as the C++ SDK names it, one symbol a line with the C prefix
## `_`) or a GNU version script (`.map`), told apart by the file's extension. Both list
## the same symbols, so either serves on any host.
##
## The generator refuses what registration refuses (RUNTIME l.3915-3917: an empty table,
## a duplicate name, a malformed canonical name, a missing unconditional symbol) and,
## since it is told the module, any name outside that module's own symbol family
## `logos_<module-C>_MODULE_*` / `logos_<module-C>_CALL_*`: a Rust `ffi_*` symbol or
## another module's. What depends on the call surface stays with binding (RUNTIME
## l.3918). The binding identifier is deployment-local (LOADER l.186) and defaults to
## the module name. The names it generates begin with `lcn_`, never `logos_`.

{.push raises: [], gcsafe.}

import std/[os, strutils]
import results
import ../pins
import ../cbor/utf8
import ../iface/names
import ./exports

export exports.ExportListKind, results

const
  MaxStaticBindingBytes* = 128
    ## [SPEC LOADER §3] `static_binding.binding`: 1 to 128 bytes
  StaticModuleSuffixes* = [
    "name", "init", "apply_configuration", "destroy", "call_surface", "free",
    "dispatch", "async_api",
  ] ## [SPEC INTERFACE §2.6, §2.9] `logos_<module-C>_MODULE_<suffix>`
  StaticRequiredSuffixes* = ["name", "init", "destroy"]
    ## [SPEC INTERFACE §2.6; RUNTIME l.3916] every native module's unconditional symbols

type StaticTable* = object
  ## The two files `lcn-common static-table` writes for one module.
  module*: string ## the runtime module name
  binding*: string ## the deployment-local binding identifier
  symbols*: seq[string] ## the table's names, in the list's order
  headerName*, sourceName*: string ## `<module>_static.h`, `<module>_static.c`
  symbolsName*, bindingName*: string ## the C names of the table and the binding
  header*, source*: string ## the files' text

func linkerListKind*(path: string): Result[ExportListKind, string] =
  ## [IMPL] The list's kind by its file's extension: `.exports` and `.exp` are ld64
  ## lists, `.map` a GNU version script.
  case splitFile(path).ext
  of ".exports", ".exp":
    ok(elDarwin)
  of ".map":
    ok(elGnu)
  else:
    err(
      path &
        ": not a linker list by its extension (.exports or .exp for ld64, .map for a version script)"
    )

func isCIdentifier(s: string): bool =
  s.len > 0 and s[0] in {'a' .. 'z', 'A' .. 'Z', '_'} and
    s.allCharsInSet({'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'})

func entryName(entry, where: string): Result[string, string] =
  if entry.len > 0 and entry.contains({'*', '?', '['}):
    return err(where & entry & " is a pattern, not one symbol")
  if not isCIdentifier(entry):
    return err(where & entry & " is not a C identifier")
  ok(entry)

func parseDarwinList(text: string): Result[seq[string], string] =
  ## An ld64 `-exported_symbols_list`: `#` comment lines, blank lines, and one symbol
  ## a line with the C prefix `_`.
  var names: seq[string]
  var n = 0
  for raw in text.splitLines:
    inc n
    let line = raw.strip
    if line.len == 0 or line[0] == '#':
      continue
    let where = "line " & $n & ": "
    if line[0] != '_':
      return err(where & line & " lacks the C prefix _ an ld64 list gives a C symbol")
    names.add(?entryName(line[1 .. ^1], where))
  ok(names)

func versionScriptTokens(text: string): Result[seq[string], string] =
  ## A version script's tokens: `{`, `}`, `;`, `:` and words; `/* */` and `#` comments
  ## dropped.
  var tokens: seq[string]
  var i = 0
  while i < text.len:
    let c = text[i]
    if c in Whitespace:
      inc i
    elif c == '/' and i + 1 < text.len and text[i + 1] == '*':
      let close = text.find("*/", i + 2)
      if close < 0:
        return err("an unterminated /* comment")
      i = close + 2
    elif c == '#':
      while i < text.len and text[i] notin {'\n', '\r'}:
        inc i
    elif c in {'{', '}', ';', ':'}:
      tokens.add($c)
      inc i
    else:
      var j = i
      while j < text.len and text[j] notin Whitespace + {'{', '}', ';', ':', '#'} and
          not (text[j] == '/' and j + 1 < text.len and text[j + 1] == '*'):
        inc j
      tokens.add(text[i ..< j])
      i = j
  ok(tokens)

func parseGnuList(text: string): Result[seq[string], string] =
  ## A GNU ld, gold or lld version script with one version node, optionally tagged:
  ## `[TAG] { global: a; b; local: *; } [DEPS];`. Entries before a label are global;
  ## the only local entry taken is `*`, and a global one is one C symbol, never a
  ## pattern or an `extern` block.
  let t = ?versionScriptTokens(text)
  var i = 0
  if i < t.len and t[i] != "{":
    inc i # the version tag
  if i >= t.len or t[i] != "{":
    return err("no version node: a version script is [TAG] { global: ...; local: *; };")
  inc i
  var names: seq[string]
  var local = false
  while true:
    if i >= t.len:
      return err("the version node is not closed")
    let w = t[i]
    if w == "}":
      inc i
      break
    if i + 1 < t.len and t[i + 1] == ":":
      case w
      of "global":
        local = false
      of "local":
        local = true
      else:
        return err("a label " & w & " that is neither global nor local")
      i += 2
      continue
    if w == "extern":
      return err("an extern block: the list names C symbols only")
    if w in ["{", ";", ":"]:
      return err("a stray " & w & " in the version node")
    if i + 1 >= t.len or t[i + 1] != ";":
      return err("the entry " & w & " is not followed by ;")
    if local:
      if w != "*":
        return err("the local entry " & w & ": the only local entry taken is *")
    else:
      names.add(?entryName(w, ""))
    i += 2
  while i < t.len and t[i] != ";":
    if t[i] in ["{", "}", ":"]:
      return err("a second version node: the list has one")
    inc i # a version dependency
  if i >= t.len:
    return err("the version node does not end with ;")
  inc i
  if i < t.len:
    return err("a second version node: the list has one")
  ok(names)

func parseLinkerList*(text: string, kind: ExportListKind): Result[seq[string], string] =
  ## [DECISIONS G341] The C symbols a linker list exports, in its order.
  case kind
  of elDarwin:
    parseDarwinList(text)
  of elGnu:
    parseGnuList(text)

func moduleSymbol(family, suffix: string): string =
  "logos_" & family & "_MODULE_" & suffix

func checkFamilySymbol(module, family, name: string): Result[void, string] =
  ## [SPEC INTERFACE §2.1, §2.4, §2.6; RUNTIME l.3907, l.3916] `name` is a canonical
  ## symbol of the family `logos_<family>_MODULE_` / `logos_<family>_CALL_`. A
  ## `<module-C>` holds no capital letter but the `U` of `_U`, so the first `_MODULE_`
  ## or `_CALL_` ends it, and a prefix test is the canonical parse's.
  let
    m = "logos_" & family & "_MODULE_"
    c = "logos_" & family & "_CALL_"
  if name.startsWith(m):
    let suffix = name[m.len .. ^1]
    if suffix notin StaticModuleSuffixes:
      return err("symbol " & name & " names no module ABI symbol")
  elif name.startsWith(c):
    let call = name[c.len .. ^1]
    if call.len == 0 or call[0] notin {'a' .. 'z'} or
        not call.allCharsInSet({'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}) or
        "_" notin call:
      return err("symbol " & name & " has no <namespace>_<Method> component")
  else:
    return err(
      "symbol " & name & " is outside " & module & "'s symbol family (" & m & "* and " &
        c & "*)"
    )
  ok()

func checkStaticSymbols*(
    module: string, symbols: openArray[string], system = false
): Result[void, string] =
  ## [SPEC RUNTIME §13.3 l.3915-3917] The table's own properties, as registration
  ## checks them, for the module `module`: a valid module name, at least one symbol,
  ## no name twice, each a canonical symbol of `module`'s own family, and the
  ## unconditional `_MODULE_name`, `_MODULE_init` and `_MODULE_destroy`.
  ?checkModuleName(module, system)
  if symbols.len == 0:
    return err("the list names no symbol")
  let family = projectModule(module)
  for i, s in symbols:
    if s in symbols.toOpenArray(0, i - 1):
      return err("symbol " & s & " appears twice")
    ?checkFamilySymbol(module, family, s)
  for r in StaticRequiredSuffixes:
    if moduleSymbol(family, r) notin symbols:
      return err("the list lacks " & moduleSymbol(family, r))
  ok()

func checkStaticBinding*(binding: string): Result[void, string] =
  ## [SPEC LOADER §3 l.176-178, l.186; RUNTIME l.3906] A binding identifier of 1 to 128
  ## UTF-8 bytes; [IMPL] without U+0000, which a C string cannot carry.
  if binding.len == 0 or binding.len > MaxStaticBindingBytes:
    return err("the binding identifier must have 1 to 128 bytes")
  if not isValidUtf8(binding):
    return err("the binding identifier is not UTF-8")
  if '\0' in binding:
    return err("the binding identifier holds U+0000, which a C string cannot carry")
  ok()

func cStringLiteral(s: string): string =
  ## A C and C++ string literal of the bytes of `s`: printable ASCII as is, but `"`,
  ## `\` and `?` (no trigraph) escaped, and every other byte as a three-digit octal
  ## escape.
  result = "\""
  for ch in s:
    case ch
    of '"', '\\', '?':
      result.add('\\')
      result.add(ch)
    of ' ' .. '!', '#' .. '>', '@' .. '[', ']' .. '~':
      result.add(ch)
    else:
      let b = ord(ch)
      result.add('\\')
      result.add(char(ord('0') + ((b shr 6) and 7)))
      result.add(char(ord('0') + ((b shr 3) and 7)))
      result.add(char(ord('0') + (b and 7)))
  result.add('"')

func listLabel(listName: string): string =
  ## The list's file name for the stamp, when it is a plain name.
  if listName.len > 0 and
      listName.allCharsInSet({'a' .. 'z', 'A' .. 'Z', '0' .. '9', '.', '_', '-'}):
    listName
  else:
    "a linker list"

func staticTableNames*(module: string): tuple[header, source: string] =
  ## The files `lcn-common static-table` writes for `module`.
  (module & "_static.h", module & "_static.c")

func staticTable*(
    module: string,
    symbols: openArray[string],
    binding = "",
    listName = "",
    system = false,
): Result[StaticTable, string] =
  ## [SPEC RUNTIME §13.3; LOADER §3] [IMPL] `<module>_static.h` and `<module>_static.c`
  ## for the module `module` whose linker list names `symbols`, registered under
  ## `binding` (the module name when empty). `listName` is the list's file name, for
  ## the stamp.
  ?checkStaticSymbols(module, symbols, system)
  let id = if binding.len > 0: binding else: module
  ?checkStaticBinding(id)
  let
    family = projectModule(module)
    (headerName, sourceName) = staticTableNames(module)
    symbolsName = "lcn_" & family & "_static_symbols"
    bindingName = "lcn_" & family & "_static_binding"
    guard = "LCN_" & family & "_STATIC_H"
    count = $symbols.len
    stamp =
      ": generated by lcn-common static-table from " & listLabel(listName) &
      ".\n * PROVISIONAL (spec " & SpecRevision[0 .. 7] & "). Do not edit.\n"
  let header =
    "/* " & headerName & stamp & " *\n" & " * " & module &
    "'s symbol table, for a host that links the module and registers it as\n" &
    " * direct_static (LOADER §3; RUNTIME §13.3) without dlsym:\n" & " *\n" &
    " *   logos_runtime_register_binding(runtime, &" & bindingName & ");\n" & " *\n" &
    " * after logos_runtime_create and before logos_runtime_start. The configuration's\n" &
    " * direct_static record names the same binding identifier, " & bindingName &
    ".binding. */\n" & "#ifndef " & guard & "\n#define " & guard & "\n\n" &
    "#include \"logos_runtime.h\"\n\n" & "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n" &
    "extern const logos_runtime_native_symbol_t " & symbolsName & "[" & count & "];\n" &
    "extern const logos_runtime_native_binding_t " & bindingName & ";\n\n" &
    "#ifdef __cplusplus\n}\n#endif\n\n" & "#endif /* " & guard & " */\n"
  var source =
    "/* " & sourceName & stamp & " *\n" &
    " * Each symbol is declared as void(void) only so that its address can be taken\n" &
    " * without the module's own headers, which this file must not include. Nothing\n" &
    " * calls it through that declaration: the Runtime converts each address to the\n" &
    " * signature INTERFACE §2.4 and §2.6 give the symbol before it calls it\n" &
    " * (RUNTIME §13.3). */\n\n" & "#include \"" & headerName & "\"\n\n" &
    "#ifdef __cplusplus\nextern \"C\" {\n#endif\n\n"
  for s in symbols:
    source.add("void " & s & "(void);\n")
  source.add(
    "\nconst logos_runtime_native_symbol_t " & symbolsName & "[" & count & "] = {\n"
  )
  for s in symbols:
    source.add("    {\"" & s & "\", " & s & "},\n")
  source.add(
    "};\n\n" & "const logos_runtime_native_binding_t " & bindingName & " = {\n" &
      "    LOGOS_RUNTIME_HOST_ABI_VERSION,\n" &
      "    sizeof(logos_runtime_native_binding_t),\n" & "    " & cStringLiteral(id) &
      ",\n" & "    " & symbolsName & ",\n" & "    " & count & ",\n" & "};\n\n" &
      "#ifdef __cplusplus\n}\n#endif\n"
  )
  ok(
    StaticTable(
      module: module,
      binding: id,
      symbols: @symbols,
      headerName: headerName,
      sourceName: sourceName,
      symbolsName: symbolsName,
      bindingName: bindingName,
      header: header,
      source: source,
    )
  )

func staticTable*(
    module, listText: string,
    kind: ExportListKind,
    binding = "",
    listName = "",
    system = false,
): Result[StaticTable, string] =
  ## `staticTable` of the list text `listText` of `kind`.
  let symbols = ?parseLinkerList(listText, kind)
  staticTable(module, symbols, binding, listName, system)

{.pop.}

## lcn-common: the language-neutral Logos Core schema and ABI CLI (INTERFACE §2,
## §3, §5.2; RUNTIME §13; DECISIONS G321, G341, G464-G467, G600, G601).
##
## Commands:
## - `logos-types` / `logos-runtime`: canonical C ABI headers (`logos_types.h`, `logos_runtime.h`)
## - `types`: canonical C contract/module type header (`<stem>_types.h`)
## - `cddl`: reverse-map C headers to canonical CDDL (`INTERFACE §3`)
## - `describe`: Logos binding description format v1 (`<stem>.lcnbd`, `--check`)
## - `exports`: canonical linker export lists (`.exports`, `.map`) for a module binding
## - `static-table`: a module's linker list as a `direct_static` symbol table
##   (`<module>_static.h`, `<module>_static.c`; RUNTIME §13.3, LOADER §3)
## - `bridge`: what an app's bridge module needs from other modules
##   (`<module>.bridge`; DECISIONS G1420)
## - `lint-callbacks`: foreign-thread C-callback lint (DECISIONS G464-G467)

import std/[os, parseopt, strutils]
import results
import logos_sdk_common/base/hex
import logos_sdk_common/iface/[accept, cmap, rmap]
import
  logos_sdk_common/codegen/
    [bridge, cblint, describe, exports, hostgen, sdkroot, statictable]

const usage = """
Usage:
  lcn-common --version
  lcn-common logos-types [--out:DIR]
  lcn-common logos-runtime [--out:DIR]
  lcn-common types [--out:DIR] [--system] [--module:NAME] [PRIMARY.cddl]
                   [--interface:FILE]... [--supporting:FILE]...
  lcn-common cddl [--out:DIR] [--system] (--module:NAME | --subject:NS) [--header]
                  [LOGICAL=]HEADER...
  lcn-common describe [--out:DIR] [--system] [--module:NAME] [PRIMARY.cddl]
                      [--interface:FILE]... [--supporting:FILE]... [--extends:FILE]...
                      [--configuration:FILE --configuration-root:NAME [--live-reconfiguration]]
                      [--accepts-admission-reference]
  lcn-common describe --common [--out:DIR]
  lcn-common describe --check:FILE
  lcn-common exports [--out:DIR] [--system] [--module:NAME] [PRIMARY.cddl]
                     [--interface:FILE]... [--supporting:FILE]... [--extends:FILE]...
                     [--live-reconfiguration] [--async-api]
  lcn-common static-table [--out:DIR] [--system] --module:NAME [--binding:ID] LIST
      LIST is the module's linker export list: an ld64 list (.exports, or .exp as
      the C++ SDK names it) or a GNU version script (.map), told by its extension.
      Writes NAME_static.h and NAME_static.c. ID defaults to NAME.
  lcn-common bridge [--out:DIR] --module:NAME --bind:BINDING [--bind:BINDING]...
                    [--runtime-control:METHOD[,METHOD]...]
      BINDING is ALIAS=FILE.lcnbd[,reach=REACH][,methods=NAME,...][,events=NAME,...].
      REACH is local (the default), facade or open-admission. Without methods= or
      events= the binding takes all of them, and methods= alone takes none.
      Writes NAME.bridge.
  lcn-common lint-callbacks [--self-test] [PATH...]
"""

proc fail(msg: string): int =
  try:
    stderr.writeLine("lcn-common: " & msg)
  except IOError:
    discard
  1

proc writeOut(dir, name, text: string): int =
  let path = dir / name
  try:
    createDir(dir)
    writeFile(path, text)
    echo path
  except CatchableError as e:
    return fail("cannot write " & path & ": " & e.msg)
  0

proc writeAll(dir: string, outputs: seq[(string, string)]): int =
  var pending: seq[string]
  proc discardPending() =
    for p in pending:
      try:
        removeFile(p)
      except CatchableError:
        discard

  try:
    createDir(dir)
    for (name, text) in outputs:
      let tmp = dir / name & ".tmp"
      pending.add(tmp)
      writeFile(tmp, text)
    for (name, _) in outputs:
      moveFile(dir / name & ".tmp", dir / name)
      echo dir / name
  except CatchableError as e:
    discardPending()
    return fail("cannot write to " & dir & ": " & e.msg)
  0

proc headerSources(files: seq[string]): Result[seq[HeaderSource], string] =
  var res: seq[HeaderSource]
  var total = 0'i64
  for f in files:
    let eq = f.find('=')
    let (logical, path) =
      if eq >= 0:
        (f[0 ..< eq], f[eq + 1 .. ^1])
      else:
        (extractFilename(f), f)
    try:
      total += getFileSize(path)
      if total > MaxSetBytes:
        return
          err("[" & $rkLimit & "] " & logical & ": an input set larger than 16 MiB")
      res.add(HeaderSource(name: logical, text: readFile(path)))
    except CatchableError as e:
      return err("cannot read " & path & ": " & e.msg)
  ok(res)

proc reverse(files: seq[string], opts: RmapOptions, dir: string, header: bool): int =
  let sources = headerSources(files).valueOr:
    return fail(error)
  let r = reconstruct(sources, opts).valueOr:
    return fail($error)
  var docs: seq[RDocument]
  if r.primary.isSome:
    docs.add(r.primary.get)
  docs.add(r.interfaces)
  docs.add(r.supporting)
  var outputs: seq[(string, string)]
  for d in docs:
    outputs.add((d.namespace & ".cddl", d.cddl))
  if header:
    outputs.add((r.schemaSet.headerName & "_types.h", r.header))
  let code = writeAll(dir, outputs)
  if code != 0:
    return code
  if r.module.isSome:
    echo "module ", r.module.get
  if r.primary.isSome:
    let p = r.primary.get
    echo(if r.module.isSome: "primary " else: "subject ", p.namespace)
  for i in r.interfaces:
    echo "implements ", i.namespace, " ", toHex(i.contract.root)
  0

func asText(b: seq[byte]): string =
  result = newString(b.len)
  for i, x in b:
    result[i] = char(x)

proc describeCommand*(
    check: string,
    common: bool,
    primary, module: string,
    interfaces, supporting, extends: seq[string],
    configuration, configurationRoot: string,
    live, system: bool,
    outDir: string,
    acceptsAdmissionReference = false,
): int =
  ## [IMPL] (DECISIONS G601; I180) `lcn-common describe` / `lcn-gen describe`.
  if check.len > 0:
    if common or primary.len > 0 or module.len > 0 or interfaces.len > 0 or
        supporting.len > 0 or extends.len > 0 or configuration.len > 0 or
        acceptsAdmissionReference:
      return fail("describe --check takes the description alone\n" & usage)
    let data =
      try:
        readFile(check)
      except CatchableError as e:
        return fail(e.msg)
    recheckDescription(data.toOpenArrayByte(0, data.high)).isOkOr:
      return fail(check & ": " & error)
    echo check & ": the description is current"
    return 0
  if common:
    if primary.len > 0 or module.len > 0 or interfaces.len > 0 or supporting.len > 0 or
        extends.len > 0 or configuration.len > 0 or acceptsAdmissionReference:
      return fail("describe --common takes no documents\n" & usage)
    let bytes = describe(commonDescribed()).valueOr:
      return fail(error)
    return writeAll(
      outDir,
      @[
        ("logos_common" & DescriptionExt, bytes.asText),
        ("logos_types.h", logosTypesHeader()),
      ],
    )
  if primary.len == 0 and module.len == 0:
    return fail("no primary document\n" & usage)
  var primaryText = Opt.none(string)
  var ifaces, supp, earlier: seq[string]
  try:
    if primary.len > 0:
      primaryText = Opt.some(readFile(primary))
    for f in interfaces:
      ifaces.add(readFile(f))
    for f in supporting:
      supp.add(readFile(f))
    for f in extends:
      earlier.add(readFile(f))
  except CatchableError as e:
    return fail(e.msg)
  let aopts = AcceptOptions(system: system)
  var config = Opt.none(DescribedConfiguration)
  if configuration.len > 0:
    let text =
      try:
        readFile(configuration)
      except CatchableError as e:
        return fail(e.msg)
    let c = describedConfiguration(text, configurationRoot, live).valueOr:
      return fail(error)
    config = Opt.some(c)
  var d: Described
  if module.len > 0 or extends.len > 0:
    let name =
      if module.len > 0:
        module
      else:
        let set = acceptContractSet(primaryText.get, ifaces, supp, aopts).valueOr:
          return fail("the schema set is not accepted: " & error)
        let own = set.binding.valueOr:
          return fail(error)
        own.module
    var b = acceptBinding(name, primaryText, ifaces, supp, aopts, earlier).valueOr:
      return fail("the module binding is not accepted: " & error)
    b.acceptsAdmissionReference = acceptsAdmissionReference
    d = described(b, system, config)
  else:
    let set = acceptContractSet(primaryText.get, ifaces, supp, aopts).valueOr:
      return fail("the schema set is not accepted: " & error)
    if config.isSome and set.primary.model.role != srModule:
      return fail("--configuration needs a module binding\n" & usage)
    if acceptsAdmissionReference and set.primary.model.role != srModule:
      return
        fail("--accepts-admission-reference needs a provider module binding\n" & usage)
    d = described(set, system, config, acceptsAdmissionReference)
  let bytes = describe(d).valueOr:
    return fail(error)
  let stem = d.cSchemaSet.headerName
  let header = contractHeader(d.cSchemaSet).valueOr:
    return fail(error)
  writeAll(
    outDir,
    @[
      (stem & DescriptionExt, bytes.asText),
      (stem & "_types.h", header),
      ("logos_types.h", logosTypesHeader()),
    ],
  )

proc exportsCommand*(
    primary, module: string,
    interfaces, supporting, extends: seq[string],
    live, asyncApi, system: bool,
    outDir: string,
): int =
  ## [DECISIONS G341] Canonical `.exports` and `.map` linker lists for a module binding.
  if primary.len == 0 and module.len == 0:
    return fail("no primary document\n" & usage)
  var primaryText = Opt.none(string)
  var ifaces, supp, earlier: seq[string]
  try:
    if primary.len > 0:
      primaryText = Opt.some(readFile(primary))
    for f in interfaces:
      ifaces.add(readFile(f))
    for f in supporting:
      supp.add(readFile(f))
    for f in extends:
      earlier.add(readFile(f))
  except CatchableError as e:
    return fail(e.msg)
  let aopts = AcceptOptions(system: system)
  let name =
    if module.len > 0:
      module
    else:
      let set = acceptContractSet(primaryText.get, ifaces, supp, aopts).valueOr:
        return fail("the schema set is not accepted: " & error)
      let own = set.binding.valueOr:
        return fail(error)
      own.module
  let b = acceptBinding(name, primaryText, ifaces, supp, aopts, earlier).valueOr:
    return fail("the module binding is not accepted: " & error)
  let symbols = bindingSymbols(b, live = live, asyncApi = asyncApi).valueOr:
    return fail(error)
  var outputs: seq[(string, string)]
  for kind in ExportListKind:
    let fname = bindingExportListName(b, kind)
    outputs.add((fname, exportList(fname, symbols, kind)))
  writeAll(outDir, outputs)

proc staticTableCommand*(
    list, module, binding: string, system: bool, outDir: string
): int =
  ## [IMPL] (mobile plan M2.1; RUNTIME §13.3; LOADER §3) `lcn-common static-table`:
  ## `<module>_static.h` and `<module>_static.c` from the module's linker list.
  if module.len == 0:
    return fail("static-table needs --module\n" & usage)
  if list.len == 0:
    return fail("static-table needs the module's linker list\n" & usage)
  let kind = linkerListKind(list).valueOr:
    return fail(error)
  let text =
    try:
      readFile(list)
    except CatchableError as e:
      return fail(e.msg)
  let t = staticTable(module, text, kind, binding, extractFilename(list), system).valueOr:
    return fail(list & ": " & error)
  writeAll(outDir, @[(t.headerName, t.header), (t.sourceName, t.source)])

proc bridgeCommand*(
    module: string, binds, runtimeControl: seq[string], outDir: string
): int =
  ## [IMPL] (DECISIONS G1420, G1421) `lcn-common bridge`: `<module>.bridge` from the
  ## descriptions of the contracts an app uses.
  if module.len == 0:
    return fail("bridge needs --module\n" & usage)
  if binds.len == 0:
    return fail("bridge needs a --bind\n" & usage)
  var bindings: seq[BridgeBinding]
  var notes: seq[string]
  for text in binds:
    let r = parseBind(text).valueOr:
      return fail(error)
    let data =
      try:
        readFile(r.path)
      except CatchableError as e:
        return fail("cannot read " & r.path & ": " & e.msg)
    let (d, _) = readDescription(data.toOpenArrayByte(0, data.high)).valueOr:
      return fail(r.path & ": " & error)
    let (b, leftOut) = bindingOf(r, d).valueOr:
      return fail(error)
    bindings.add(b)
    for m in leftOut:
      notes.add(
        "left out of " & r.alias & ": " & m & ", which has a marked payload (reach " &
          $r.reach & ")"
      )
  let b = makeBridge(module, bindings, runtimeControl).valueOr:
    return fail(error)
  let bytes = encodeBridge(b).valueOr:
    return fail(error)
  let code = writeAll(outDir, @[(module & BridgeExt, bytes.asText)])
  if code == 0:
    for n in notes:
      echo n
  code

proc lintCallbacksCommand*(lintSelfTest: bool, paths: seq[string]): int =
  if lintSelfTest:
    let failed = selfTest()
    for f in failed:
      stderr.writeLine "lint-callbacks self-test: " & f
    if failed.len > 0:
      return 1
    echo "lint-callbacks self-test: every fixture's verdict holds"
  if paths.len == 0 and lintSelfTest:
    return 0
  var stats: Stats
  let found = lintPaths(
    if paths.len > 0:
      paths
    else:
      @["."],
    stats,
  )
  for f in found:
    echo f.path, ":", f.line, ": ", f.name, ": ", f.message
  echo "lint-callbacks: ",
    stats.files, " files, ", stats.callable, " C-callable procedures (", stats.marked,
    " marked, ", stats.entries, " entries, ", stats.noNimHeap, " lcnNoNimHeap, ",
    stats.ownRuntime, " lcnOwnRuntime), ", found.len, " findings"
  if found.len > 0: 1 else: 0

proc main(): int =
  var
    command = ""
    primary = ""
    module = ""
    subject = ""
    wantHeader = false
    headers: seq[string]
    outDir = "."
    opts = AcceptOptions()
    interfaces, supporting, extends: seq[string]
    configuration, configurationRoot = ""
    live = false
    acceptsAdmissionReference = false
    asyncApi = false
    lintSelfTest = false
    common = false
    check = ""
    binding = ""
    binds, runtimeControl: seq[string]
  for kind, key, val in getopt():
    case kind
    of cmdArgument:
      if command.len == 0:
        command = key
      elif command in ["cddl", "lint-callbacks"]:
        headers.add(key)
      elif primary.len == 0:
        primary = key
      else:
        return fail("unexpected argument " & key & "\n" & usage)
    of cmdLongOption, cmdShortOption:
      case key
      of "out":
        outDir = val
      of "module":
        module = val
      of "subject":
        subject = val
      of "header":
        wantHeader = true
      of "system":
        opts.system = true
      of "interface":
        interfaces.add(val)
      of "supporting":
        supporting.add(val)
      of "extends":
        extends.add(val)
      of "configuration":
        configuration = val
      of "configuration-root":
        configurationRoot = val
      of "live-reconfiguration":
        live = true
      of "accepts-admission-reference":
        acceptsAdmissionReference = true
      of "async-api":
        asyncApi = true
      of "self-test":
        lintSelfTest = true
      of "common":
        common = true
      of "check":
        check = val
      of "binding":
        binding = val
      of "bind":
        binds.add(val)
      of "runtime-control":
        runtimeControl.add(val.split(','))
      of "help", "h":
        echo usage
        return 0
      of "version":
        echo "lcn-common " & CommonVersion
        return 0
      else:
        return fail("unknown option " & key & "\n" & usage)
    of cmdEnd:
      discard
  if (configuration.len > 0 or configurationRoot.len > 0) and command != "describe":
    return fail("--configuration options apply to describe only\n" & usage)
  if live and command notin ["describe", "exports"]:
    return fail("--live-reconfiguration applies to describe and exports only\n" & usage)
  if acceptsAdmissionReference and command != "describe":
    return fail("--accepts-admission-reference applies to describe only\n" & usage)
  if asyncApi and command != "exports":
    return fail("--async-api applies to exports only\n" & usage)
  if extends.len > 0 and command notin ["describe", "exports"]:
    return fail("--extends applies to describe and exports only\n" & usage)
  if common and command != "describe":
    return fail("--common applies to describe only\n" & usage)
  if check.len > 0 and command != "describe":
    return fail("--check applies to describe only\n" & usage)
  if command == "describe" and (
    (configuration.len > 0) != (configurationRoot.len > 0) or
    (live and configuration.len == 0)
  ):
    return fail(
      "--configuration and --configuration-root go together, and " &
        "--live-reconfiguration needs them\n" & usage
    )
  if (subject.len > 0 or wantHeader) and command != "cddl":
    return fail("--subject and --header apply to cddl only\n" & usage)
  if lintSelfTest and command != "lint-callbacks":
    return fail("--self-test applies to lint-callbacks only\n" & usage)
  if binding.len > 0 and command != "static-table":
    return fail("--binding applies to static-table only\n" & usage)
  if (binds.len > 0 or runtimeControl.len > 0) and command != "bridge":
    return fail("--bind and --runtime-control apply to bridge only\n" & usage)
  if command == "bridge" and
      (primary.len > 0 or interfaces.len > 0 or supporting.len > 0 or opts.system):
    return fail("bridge takes its contracts with --bind\n" & usage)
  if command == "static-table" and (interfaces.len > 0 or supporting.len > 0):
    return fail(
      "static-table takes a linker list, not --interface or --supporting\n" & usage
    )
  case command
  of "cddl":
    if interfaces.len > 0 or supporting.len > 0:
      return fail("cddl takes headers, not --interface or --supporting\n" & usage)
    if module.len > 0 and subject.len > 0:
      return fail("--module and --subject exclude each other\n" & usage)
    if module.len == 0 and subject.len == 0:
      return fail("cddl needs --module or --subject\n" & usage)
    if headers.len == 0:
      return fail("no header\n" & usage)
    reverse(
      headers,
      RmapOptions(module: module, subject: subject, system: opts.system),
      outDir,
      wantHeader,
    )
  of "lint-callbacks":
    lintCallbacksCommand(lintSelfTest, headers)
  of "logos-types":
    writeOut(outDir, "logos_types.h", logosTypesHeader())
  of "logos-runtime":
    writeOut(outDir, "logos_runtime.h", logosRuntimeHeader())
  of "describe":
    describeCommand(
      check, common, primary, module, interfaces, supporting, extends, configuration,
      configurationRoot, live, opts.system, outDir, acceptsAdmissionReference,
    )
  of "static-table":
    staticTableCommand(primary, module, binding, opts.system, outDir)
  of "bridge":
    bridgeCommand(module, binds, runtimeControl, outDir)
  of "exports":
    exportsCommand(
      primary, module, interfaces, supporting, extends, live, asyncApi, opts.system,
      outDir,
    )
  of "types":
    if primary.len == 0 and module.len == 0:
      return fail("no primary document\n" & usage)
    var sources: seq[string]
    try:
      for f in (if primary.len > 0: @[primary] else: @[]) & interfaces & supporting:
        sources.add(readFile(f))
    except CatchableError as e:
      return fail(e.msg)
    let
      first = if primary.len > 0: 1 else: 0
      ifaceSources = sources[first ..< first + interfaces.len]
      suppSources = sources[first + interfaces.len .. ^1]
    if module.len > 0:
      let b = acceptBinding(
        module,
        if primary.len > 0:
          Opt.some(sources[0])
        else:
          Opt.none(string),
        ifaceSources,
        suppSources,
        opts,
      ).valueOr:
        return fail("the module binding is not accepted: " & error)
      let header = contractHeader(b.cSchemaSet).valueOr:
        return fail(error)
      return writeOut(outDir, b.cSchemaSet.headerName & "_types.h", header)
    let set = acceptContractSet(sources[0], ifaceSources, suppSources, opts).valueOr:
      return fail("the schema set is not accepted: " & error)
    let header = contractHeader(set.cSchemaSet).valueOr:
      return fail(error)
    writeOut(outDir, set.cSchemaSet.headerName & "_types.h", header)
  else:
    fail(usage.strip)

when isMainModule:
  quit(main())

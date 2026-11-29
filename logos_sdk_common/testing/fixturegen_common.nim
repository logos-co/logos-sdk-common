## Language-neutral committed fixture machinery [IMPL] (A1, A8): shared by
## `logos-sdk-common` (`genfixtures_common`) and downstream SDKs (`fixturegen`)
## without importing any Nim emitter (`kitgen`, `nimgen`, `callsgen`).

import std/[os, sequtils, strutils]
import results
import logos_sdk_common/iface/[accept, cmap]
import logos_sdk_common/codegen/[describe, exports, hostgen]
import ./testdirs

export testdirs

proc generatedHome*(file: string): string =
  ## The directory a generated common fixture file belongs to.
  if file.startsWith("demo") or file.startsWith("metrics_provider") or
      file.startsWith("quiet_module") or file.startsWith("recursive") or
      file.startsWith("metrics_only_module") or file.startsWith("gauge_module") or
      file.startsWith("tally_module") or file.startsWith("idle_module"):
    sdkGeneratedDir
  else:
    generatedDir

proc homeOf*(home, file: string): string =
  ## `home` when the fixture names one, else where `logos-sdk-common` keeps `file`.
  if home.len > 0:
    home
  else:
    generatedHome(file)

type HeaderFixture* = object
  header*: string ## the file's name
  home*: string ## its directory; none: `homeOf`
  primary*: string ## none: `logos_types.h`
  interfaces*, supporting*: seq[string]
  calls*: bool ## the call helpers' header (`callsHeader`)
  runtime*: bool ## `logos_runtime.h` (RUNTIME §13)

proc generated*(f: HeaderFixture): Result[string, string] =
  ## The C header `lcn-common` / `lcn-gen` makes for `f` now.
  if f.runtime:
    return ok(logosRuntimeHeader())
  if f.primary.len == 0:
    return ok(logosTypesHeader())
  try:
    let set = ?acceptContractSet(
      readFile(f.primary),
      f.interfaces.mapIt(readFile(it)),
      f.supporting.mapIt(readFile(it)),
      AcceptOptions(),
    )
    if f.calls:
      callsHeader(set.cSchemaSet)
    else:
      contractHeader(set.cSchemaSet)
  except IOError as e:
    err(e.msg)

proc fixturePath*(f: HeaderFixture): string =
  homeOf(f.home, f.header) / f.header

type DescriptionFixture* = object
  ## [DECISIONS G601] (I180) A committed binding description, `lcn-common
  ## describe`'s `<stem>.lcnbd`: one per test contract and system contract the
  ## SDK renderers read.
  file*: string ## the file's name
  home*: string ## its directory; none: `homeOf`
  common*: bool ## the pinned common schema's (`lcn-common describe --common`)
  primary*: string ## none: an interface-only binding or one with lifecycle only
  interfaces*, supporting*, extends*: seq[string]
  binding*: string ## the runtime module name of an explicit module binding
  configuration*, configurationRoot*: string
  live*, system*: bool

proc fixturePath*(f: DescriptionFixture): string =
  homeOf(f.home, f.file) / f.file

proc described*(f: DescriptionFixture): Result[Described, string] =
  ## What `f` describes, accepted as `lcn-common describe` accepts it.
  if f.common:
    return ok(commonDescribed())
  try:
    var config = Opt.none(DescribedConfiguration)
    if f.configuration.len > 0:
      config = Opt.some(
        ?describedConfiguration(readFile(f.configuration), f.configurationRoot, f.live)
      )
    let primary =
      if f.primary.len > 0:
        Opt.some(readFile(f.primary))
      else:
        Opt.none(string)
    let ifaces = f.interfaces.mapIt(readFile(it))
    let supp = f.supporting.mapIt(readFile(it))
    let opts = AcceptOptions(system: f.system)
    if f.binding.len > 0 or f.extends.len > 0:
      let name =
        if f.binding.len > 0:
          f.binding
        else:
          (?(?acceptContractSet(primary.get, ifaces, supp, opts)).binding).module
      let b =
        ?acceptBinding(name, primary, ifaces, supp, opts, f.extends.mapIt(readFile(it)))
      return ok(described(b, f.system, config))
    let set = ?acceptContractSet(primary.get, ifaces, supp, opts)
    ok(described(set, f.system, config))
  except IOError as e:
    err(e.msg)

func asText*(b: openArray[byte]): string =
  result = newString(b.len)
  for i, x in b:
    result[i] = char(x)

proc generated*(f: DescriptionFixture): Result[string, string] =
  ## The description `lcn-common describe` writes for `f` now, as file text.
  ok(asText(?describe(?f.described)))

type CommonExportFixture* = object
  ## [DECISIONS G341] Language-neutral canonical linker export list for a module
  ## binding described by a `DescriptionFixture` (no `_MODULE_async_api`).
  description*: string ## `DescriptionFixture.file`
  kind*: ExportListKind

proc fixtureName*(f: CommonExportFixture): string =
  f.description.changeFileExt(
    case f.kind
    of elDarwin: "exports"
    of elGnu: "map"
  )

proc generated*(
    f: CommonExportFixture, descriptions: openArray[DescriptionFixture]
): Result[string, string] =
  for d in descriptions:
    if d.file == f.description:
      let desc = ?d.described
      let b = ?desc.binding
      let name = bindingExportListName(b, f.kind)
      if name != f.fixtureName:
        return err("lcn-common names it " & name)
      let live = desc.configuration.isSome and desc.configuration.get.live
      return ok(exportList(name, ?bindingSymbols(b, live = live), f.kind))
  err("no description fixture " & f.description)

proc fixturePath*(
    f: CommonExportFixture, descriptions: openArray[DescriptionFixture]
): string =
  for d in descriptions:
    if d.file == f.description:
      return homeOf(d.home, f.fixtureName) / f.fixtureName
  homeOf("", f.fixtureName) / f.fixtureName

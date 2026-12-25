## `lcn-common bridge`: what a host-app bridge needs, format version 1
## (DECISIONS G1420, G1421) [IMPL].
##
## An app that contains the Runtime calls other modules through a small module of
## its own that only consumes, the bridge. Its code and the rules that permit its
## calls must name the same methods and events: a Runtime refuses a route that
## asks for one method more than the rules allow. So both are generated from one
## file, `<module>.bridge`, which this module writes from binding descriptions
## (`describe`) and reads: a value of `bridge.cddl`.
##
## `encodeBridge` and `readBridge` apply the same rules, and `decodeCbor` takes the
## deterministic encoding alone, so a file that reads is one this library could have
## written, byte for byte.

{.push raises: [].}

import std/[algorithm, sequtils, strutils]
import results
import ../cbor
import ../base/[hex, perthread]
import ../hash/hashinput
import ../commitment
import ../iface/[accept, names, surface]
import ./[describe, descnames]

export results, hashinput

const
  BridgeFormat* = "logos-host-bridge"
  BridgeVersion* = 1'u64
    ## [IMPL] (DECISIONS G1420) the format version this library writes and reads
  BridgeDocument* = staticRead("bridge.cddl")
  BridgeRoot* = "lcn.bridge.bridge"
  BridgeExt* = ".bridge"
  BridgeRouteMethods* = ["establish_route", "renew_route", "close_route"]
    ## [IMPL] (DECISIONS G1420) the Runtime Control methods every bridge calls for
    ## its routes. The app never calls them itself, and a file never lists them.
  RuntimeControlNamespace = "logos.runtime_control"
  RuntimeControlDescription = staticRead("../contracts/logos_runtime_control.lcnbd")

type
  BridgeReach* = enum
    ## [IMPL] (DECISIONS G1420) How far a binding's provider may be.
    reachLocal = "local" ## in this Runtime
    reachFacade = "facade" ## on another Runtime, behind this Runtime's facade
    reachOpenAdmission = "open-admission"
      ## on another Runtime, which admits the app without enrolling its Runtime

  BridgeBinding* = object ## One contract the app uses.
    alias*: string
    contract*: Digest ## the schema root, under the pinned commitment model
    reach*: BridgeReach
    methods*, events*: seq[Digest] ## declaration roots, ascending

  Bridge* = object ## What a `.bridge` file holds.
    module*: string
    bindings*: seq[BridgeBinding] ## by alias
    runtimeControl*: seq[string] ## bare names

  BindRequest* = object ## One `--bind`, as the command line gives it.
    alias*, path*: string
    reach*: BridgeReach
    methods*, events*: Opt[seq[string]] ## none: all of the contract's

type FormatSchema = object
  set: PlannedSet
  body: SchemaNode

proc loadFormat(): FormatSchema =
  let s = acceptContractSet(BridgeDocument, [], [], AcceptOptions(embedded: true))
  doAssert s.isOk, "bridge.cddl is not accepted: " & s.error
  let m = s.get.primary.model
  let d = m.find(BridgeRoot)
  doAssert d.isSome and d.get.kind == dkType, "bridge.cddl has no " & BridgeRoot
  FormatSchema(set: planned(schemaSetFor(m, s.get.context)), body: d.get.body)

perThread(formatSchema, FormatSchema, loadFormat())

proc checkFormat(v: CborValue): Result[void, string] =
  let f = formatSchema()
  f.set.validatePath(0, f.body, v).isOkOr:
    return err(
      "not a " & BridgeRoot & " value at [" & error.mapIt(toDiag(it)).join(", ") & "]"
    )
  ok()

# The rules ------------------------------------------------------------------------

func checkAlias*(alias: string): Result[void, string] =
  ## [IMPL] (DECISIONS G1420) `[a-z][a-z0-9]*(_[a-z0-9]+)*`, at most 64 bytes: the
  ## form of an identifier in every SDK's language. Nim takes no doubled or trailing
  ## underscore, and C++ reserves a doubled one. A keyword passes: each generator
  ## escapes it, as it does a method's name.
  const
    lower = {'a' .. 'z'}
    all = lower + {'0' .. '9', '_'}
  if alias.len notin 1 .. 64 or alias[0] notin lower or not alias.allCharsInSet(all) or
      alias.endsWith("_") or "__" in alias:
    return err(
      "the alias " & shown(alias) & " is not lowercase words joined by single " &
        "underscores, at most 64 bytes, starting with a letter"
    )
  ok()

func before(a, b: string): bool =
  ## By the deterministic-CBOR bytes of two texts.
  cmpBytes(encodeCbor(cbor(a)), encodeCbor(cbor(b))) < 0

func ascending(xs: seq[Digest]): bool =
  for i in 1 ..< xs.len:
    if cmpBytes(xs[i - 1], xs[i]) >= 0:
      return false
  true

func checkBridge*(b: Bridge): Result[void, string] =
  ## [IMPL] (DECISIONS G1420) The rules `bridge.cddl` cannot express.
  ?checkModuleName(b.module)
  if b.bindings.len == 0:
    return err("the bridge has no binding")
  for i, x in b.bindings:
    ?checkAlias(x.alias)
    if i > 0 and not before(b.bindings[i - 1].alias, x.alias):
      return err(
        if b.bindings[i - 1].alias == x.alias:
          "two bindings have the alias " & x.alias
        else:
          "the bindings are not in the order of their aliases"
      )
    for y in b.bindings[0 ..< i]:
      if y.alias.replace("_") == x.alias.replace("_"):
        # Nim reads both as one identifier.
        return err(
          "the aliases " & y.alias & " and " & x.alias & " differ only in underscores"
        )
      if y.contract == x.contract:
        return err(
          "the bindings " & y.alias & " and " & x.alias &
            " name one contract, and a bridge has one provider for each contract"
        )
    if x.methods.len + x.events.len == 0:
      return err("the binding " & x.alias & " has no method and no event")
    if not x.methods.ascending or not x.events.ascending:
      return err("a list of the binding " & x.alias & " is not strictly ascending")
  for i, m in b.runtimeControl:
    if m in BridgeRouteMethods:
      return err(
        "the bridge itself calls " & m & " for its routes, so the app does not name it"
      )
    if m.len == 0 or m[0] notin {'a' .. 'z'} or
        not m.allCharsInSet({'a' .. 'z', '0' .. '9', '_'}):
      return err(shown(m) & " is not the bare name of a method")
    if i > 0 and not before(b.runtimeControl[i - 1], m):
      return err(
        if b.runtimeControl[i - 1] == m:
          "the Runtime Control method " & m & " is named twice"
        else:
          "the Runtime Control methods are not in order"
      )
  ok()

# Writing ---------------------------------------------------------------------------

func entry(k: string, v: CborValue): CborEntry =
  (cbor(k), v)

func bridgeValue(b: Bridge): CborValue =
  func roots(xs: seq[Digest]): CborValue =
    cborArray(xs.mapIt(cbor(it)))

  cborMap(
    entry("format", cbor(BridgeFormat)),
    entry("version", cbor(BridgeVersion)),
    entry("module", cbor(b.module)),
    entry(
      "bindings",
      cborArray(
        b.bindings.mapIt(
          cborMap(
            entry("alias", cbor(it.alias)),
            entry("contract", schemaCommitment(it.contract)),
            entry("reach", cbor($it.reach)),
            entry("methods", roots(it.methods)),
            entry("events", roots(it.events)),
          )
        )
      ),
    ),
    entry("runtime_control", cborArray(b.runtimeControl.mapIt(cbor(it)))),
  )

proc encodeBridge*(b: Bridge): Result[seq[byte], string] =
  ## [IMPL] (DECISIONS G1420) The file `lcn-common bridge` writes for `b`, checked
  ## against `bridge.cddl` and its rules.
  ?checkBridge(b)
  let v = bridgeValue(b)
  ?checkFormat(v)
  ok(encodeCbor(v))

# Reading ---------------------------------------------------------------------------

proc readBridge*(data: openArray[byte]): Result[Bridge, string] =
  ## [IMPL] (DECISIONS G1420) What the file `data` says a bridge needs. The version
  ## is read before the schema check, so that another version is refused by name.
  let v = decodeCbor(data).valueOr:
    return err("not a bridge file: " & $error)
  func at(v: CborValue, key: string): CborValue =
    v.lookup(key).get(nil)

  if v.kind != ckMap:
    return err("not a bridge file")
  let format = v.at("format")
  if format.isNil or format.kind != ckText or format.text != BridgeFormat:
    return err("not a bridge file")
  let version = v.at("version")
  if version.isNil or version.kind != ckUint or version.uint != BridgeVersion:
    return err(
      "a bridge file of format version " &
        (if version.isNil or version.kind != ckUint: "?"
        else: $version.uint) & "; this library reads version " & $BridgeVersion
    )
  ?checkFormat(v)
  func roots(v: CborValue): seq[Digest] =
    for x in v.items:
      var d: Digest
      for i in 0 ..< min(DigestLen, x.bytes.len):
        d[i] = x.bytes[i]
      result.add(d)

  var b = Bridge(
    module: v.at("module").text,
    runtimeControl: v.at("runtime_control").items.mapIt(it.text),
  )
  for x in v.at("bindings").items:
    var reach = reachLocal
    for r in BridgeReach:
      if $r == x.at("reach").text:
        reach = r
    b.bindings.add(
      BridgeBinding(
        alias: x.at("alias").text,
        contract: roots(cborArray(x.at("contract").at("schema_root")))[0],
        reach: reach,
        methods: roots(x.at("methods")),
        events: roots(x.at("events")),
      )
    )
  ?checkBridge(b)
  ok(b)

# From the command line -------------------------------------------------------------

func parseBind*(text: string): Result[BindRequest, string] =
  ## [IMPL] (DECISIONS G1420) `ALIAS=FILE[,reach=REACH][,methods=A,B][,events=C]`.
  ## A list that is not given takes all of the contract; an empty one takes none.
  let eq = text.find('=')
  if eq < 0:
    return err("--bind takes ALIAS=FILE, not " & shown(text))
  var r = BindRequest(alias: text[0 ..< eq])
  ?checkAlias(r.alias)
  template refuse(why: string) =
    return err("the binding " & r.alias & ": " & why)

  const listNames = ["methods", "events"]
  var
    lists: array[2, Opt[seq[string]]]
    current = -1 # the list that a part without a key continues
    hasReach = false
  let parts = text[eq + 1 .. ^1].split(',')
  if parts[0].len == 0:
    refuse("it names no description")
  r.path = parts[0]
  for part in parts[1 .. ^1]:
    let at = part.find('=')
    var name = part
    if at >= 0:
      let key = part[0 ..< at]
      name = part[at + 1 .. ^1]
      current = listNames.find(key)
      if key == "reach":
        if hasReach:
          refuse("reach= is given twice")
        hasReach = true
        var known = false
        for x in BridgeReach:
          if $x == name:
            r.reach = x
            known = true
        if not known:
          refuse(
            "reach is one of " & BridgeReach.toSeq.mapIt($it).join(", ") & ", not " &
              shown(name)
          )
        continue
      if current < 0:
        refuse(shown(key) & " is not reach, methods or events")
      if lists[current].isSome:
        refuse(key & "= is given twice")
      lists[current] = Opt.some(newSeq[string]())
      if name.len == 0:
        current = -1 # none of them, so no name follows
        continue
    if current < 0 or name.len == 0:
      refuse(shown(part) & " belongs to no list")
    if name in lists[current].get:
      refuse(shown(name) & " is named twice")
    lists[current].get.add(name)
  r.methods = lists[0]
  r.events = lists[1]
  ok(r)

func known(names: seq[string]): string =
  if names.len == 0:
    "it has none"
  else:
    "it has " & names.join(", ")

proc bindingOf*(
    r: BindRequest, d: Described
): Result[tuple[binding: BridgeBinding, leftOut: seq[string]], string] =
  ## [IMPL] (DECISIONS G1420, G1421) What `r` asks of the contract `d` describes: its
  ## primary one alone, as a route to it carries that contract and no interface which
  ## it implements [SPEC RUNTIME l.878-886; DECISIONS G1425]. An interface is a
  ## binding of its own. A route to another Runtime carries no marked payload, so such
  ## a binding leaves out each method that has one and names it in `leftOut`; one that
  ## the request names is an error.
  template refuse(why: string) =
    return err("the binding " & r.alias & ": " & why)

  if d.primary.isNone:
    refuse(
      "the module of " & r.path & " has no contract of its own; " &
        "bind the description of the interface it implements"
    )
  if d.primary.get.model.namespace == RuntimeControlNamespace:
    refuse("the app names Runtime Control's methods with --runtime-control")
  let
    whole = callSurface(?d.contractSet)
    own = d.primary.get.root
    s = CallSurface(
      methods: whole.methods.filterIt(it.contract == own),
      events: whole.events.filterIt(it.contract == own),
    )
    docs = d.documents
  func ofInterface(what, name: string, contract: Digest): string =
    what & " " & shown(name) & " belongs to the interface " & toHex(contract) &
      ", which needs a binding of its own: bind the interface's description"

  proc root(name: string, doc: int): Result[Digest, string] =
    let x = docs[doc].model.find(name)
    if x.isNone:
      return err("the description of " & r.path & " has no declaration " & name)
    ok(declarationRoot(docs[doc].model, x.get))

  var b = BridgeBinding(alias: r.alias, contract: d.primary.get.root, reach: r.reach)
  var leftOut: seq[string]
  for name in r.methods.get(s.methods.mapIt(it.bare)):
    let m = s.findMethod(name).valueOr:
      let other = whole.findMethod(name)
      if other.isSome:
        refuse(ofInterface("the method", name, other.get.contract))
      refuse(
        "the contract has no method " & shown(name) & "; " &
          known(s.methods.mapIt(it.bare))
      )
    if r.reach != reachLocal and (m.sensitiveRequest or m.sensitiveResponse):
      if r.methods.isSome:
        refuse(
          name & " has a marked payload, which no route to another Runtime carries " &
            "(reach " & $r.reach & ")"
        )
      leftOut.add(name)
      continue
    b.methods.add(?root(m.name, m.doc))
  for id in r.events.get(s.events.mapIt(it.id)):
    let e = s.findEvent(id).valueOr:
      let other = whole.findEvent(id)
      if other.isSome:
        refuse(ofInterface("the event", id, other.get.contract))
      refuse(
        "the contract has no event " & shown(id) & "; " & known(s.events.mapIt(it.id))
      )
    b.events.add(?root(e.id, e.doc))
  if b.methods.len + b.events.len == 0:
    refuse(
      if leftOut.len > 0:
        "it has no event, and every method has a marked payload: " & leftOut.join(", ")
      else:
        "it takes no method and no event"
    )
  func order(x, y: Digest): int =
    cmpBytes(x, y)

  b.methods.sort(order)
  b.events.sort(order)
  ok((b, leftOut))

func runtimeControlMethods*(): Result[seq[string], string] =
  ## The bare names of Runtime Control's methods, from its packaged description.
  let v = decodeCbor(
    RuntimeControlDescription.toOpenArrayByte(0, RuntimeControlDescription.high)
  ).valueOr:
    return err("logos_runtime_control.lcnbd: " & $error)
  let surface = v.lookup("surface").valueOr:
    return err("logos_runtime_control.lcnbd has no surface")
  let methods = surface.lookup("methods").valueOr:
    return err("logos_runtime_control.lcnbd has no methods")
  var names: seq[string]
  for m in methods.items:
    names.add(m.lookup("bare").get(cbor("")).text)
  ok(names)

proc makeBridge*(
    module: string, bindings: seq[BridgeBinding], runtimeControl: seq[string]
): Result[Bridge, string] =
  ## [IMPL] (DECISIONS G1420) The bridge `module` with these, in the file's order.
  var b = Bridge(module: module, bindings: bindings, runtimeControl: runtimeControl)
  b.bindings.sort(
    proc(x, y: BridgeBinding): int =
      cmpBytes(encodeCbor(cbor(x.alias)), encodeCbor(cbor(y.alias)))
  )
  b.runtimeControl.sort(
    proc(x, y: string): int =
      cmpBytes(encodeCbor(cbor(x)), encodeCbor(cbor(y)))
  )
  if runtimeControl.len > 0:
    let all = ?runtimeControlMethods()
    for m in runtimeControl:
      if m notin all:
        return err(
          "Runtime Control has no method " & shown(m) & "; " &
            known(all.filterIt(it notin BridgeRouteMethods))
        )
  ?checkBridge(b)
  ok(b)

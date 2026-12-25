## `lcn-common bridge` (DECISIONS G1420, G1421): the file from which an app's bridge
## module and the rules that permit its calls are both generated. The committed file
## (`testing/generated/app_bridge.bridge`) is what each reader of the format reads in
## its own suite; here it is what the command writes, and what it holds is compared
## with the contracts' own CDDL.

import std/[os, osproc, sequtils, strutils]
import unittest2
import results
import logos_sdk_common/[cbor, commitment, pins]
import logos_sdk_common/base/hex
import logos_sdk_common/iface/accept
import logos_sdk_common/codegen/[bridge, describe]
import logos_sdk_common/hash/hashinput
import logos_sdk_common/testing/hosttools
import ./support/genfixtures_common

let
  golden = bridgeFixtures[0]
  goldenBytes = readFile(golden.fixturePath).mapIt(byte(it))
  meterCddl = "spec/mirrors/IFC/3.9.1.module.cddl"

proc contract(
    primary: string, interfaces: seq[string] = @[], supporting: seq[string] = @[]
): ContractSet =
  acceptContractSet(
    readFile(primary), interfaces.mapIt(readFile(it)), supporting.mapIt(readFile(it))
  ).tryGet

proc rootOf(c: Contract, name: string): Digest =
  declarationRoot(c.model, c.model.find(name).get)

proc descriptionOf(file: string): Described =
  ## A packaged description by its name, or one of this repository by its path.
  let data = readFile(
    if '/' in file:
      file
    else:
      generatedDir / file
  )
  readDescription(data.toOpenArrayByte(0, data.high)).tryGet[0]

proc bound(
    text: string
): Result[tuple[binding: BridgeBinding, leftOut: seq[string]], string] =
  ## `text` as `--bind` takes it, its file a packaged description.
  let r = ?parseBind(text)
  bindingOf(r, descriptionOf(r.path))

proc refusalOf[T](r: Result[T, string]): string =
  check r.isErr
  if r.isErr: r.error else: ""

proc sample(): Bridge =
  ## A bridge with two bindings, for the reader's rules.
  Bridge(
    module: "app_bridge",
    bindings: @[
      bound("meter=meter_module.lcnbd").tryGet.binding,
      bound("ledger=ledger_module.lcnbd").tryGet.binding,
    ],
    runtimeControl: @["get_self", "list_modules"],
  )

proc put(v: CborValue, key: string, x: CborValue) =
  for e in v.entries.mitems:
    if e.key.text == key:
      e.value = x
      return
  raiseAssert "no field " & key

proc changed(edit: proc(v: CborValue)): seq[byte] =
  ## The committed file with `edit` applied to its value.
  let v = decodeCbor(goldenBytes).tryGet
  edit(v)
  encodeCbor(v)

suite "bridge: the format (DECISIONS G1420)":
  test "bridge.cddl is a supporting schema this library accepts":
    let s = acceptContractSet(BridgeDocument, [], [], AcceptOptions(embedded: true))
    check s.isOk
    check s.get.primary.model.role == srSupporting
    check s.get.primary.model.find(BridgeRoot).isSome

  test "the committed file is the one written now, and reads back":
    check golden.generated.tryGet.mapIt(byte(it)) == goldenBytes
    let b = readBridge(goldenBytes).tryGet
    check encodeBridge(b).tryGet == goldenBytes

  test "it holds each contract's root and the declaration roots of what the app uses":
    let
      meter = contract(meterCddl).primary
      sensor = contract(
        "spec/mirrors/IFC/3.9.2.module.cddl",
        @[metricsInterface],
        @["spec/mirrors/IFC/3.9.2.supporting.cddl"],
      ).primary
      ledger = contract(ledgerDocument).primary
      beacon = contract(fixtureDir / "beacon_module.cddl").primary
      probe = contract(conformProbeDocument).primary
      b = readBridge(goldenBytes).tryGet
    check b.module == "app_bridge"
    # by the deterministic-CBOR bytes of the alias: the shorter first
    check b.bindings.mapIt(it.alias) ==
      @["meter", "probe", "ledger", "sensor", "far_beacon"]
    check b.runtimeControl == @["list_modules", "set_provider_export"]
    check b.bindings.mapIt(it.reach) ==
      @[reachLocal, reachLocal, reachFacade, reachLocal, reachOpenAdmission]
    check b.bindings.mapIt(it.contract) ==
      @[meter.root, probe.root, ledger.root, sensor.root, beacon.root]
    check b.bindings[0].methods == @[meter.rootOf("meter.read")]
    check b.bindings[0].events == @[meter.rootOf("meter.changed_event")]
    check b.bindings[1].methods == @[probe.rootOf("conform_probe.counts")]
    check b.bindings[1].events.len == 0
    # `seal` marks its payloads, and the route goes to another Runtime
    check b.bindings[2].methods.len == 3
    for m in ["ledger.post", "ledger.probe", "ledger.wait"]:
      check ledger.rootOf(m) in b.bindings[2].methods
    check ledger.rootOf("ledger.seal") notin b.bindings[2].methods
    check b.bindings[2].events == @[ledger.rootOf("ledger.posted_event")]
    # its own method, and not `snapshot`, which the interface it implements declares
    check b.bindings[3].methods == @[sensor.rootOf("sensor.control.configure")]
    check b.bindings[3].events.len == 0
    check b.bindings[4].methods.len == 0
    check b.bindings[4].events == @[beacon.rootOf("beacon.flashed_event")]

  test "a contract is named by its full commitment":
    let v = decodeCbor(goldenBytes).tryGet
    let c = v.lookup("bindings").get.items[0].lookup("contract").get
    check c.lookup("commitment_model").get.text == CommitmentModelId
    check c.lookup("hash_profile").get.text == HashProfileId
    check c.lookup("hash_suite").get.text == HashSuiteId

  test "the order of the command line does not matter":
    let forward = sample()
    let a = makeBridge(forward.module, forward.bindings, forward.runtimeControl).tryGet
    let b = makeBridge(
      forward.module,
      @[forward.bindings[1], forward.bindings[0]],
      @["list_modules", "get_self"],
    ).tryGet
    check encodeBridge(a).tryGet == encodeBridge(b).tryGet

suite "bridge: what a binding takes from its contract":
  test "without a list it takes all of the contract":
    let ledger = contract(ledgerDocument).primary
    let (b, leftOut) = bound("ledger=ledger_module.lcnbd").tryGet
    check leftOut.len == 0
    check b.reach == reachLocal
    check b.methods.len == 4
    check ledger.rootOf("ledger.seal") in b.methods
    check b.events.len == 1

  test "[DECISIONS G1425] it takes nothing of an interface that the module implements, which is bound by itself":
    const alert =
      "_interface = \"alert\"\n\nalert.clear_request = {}\nalert.clear_response = {}\n\n" &
      "alert.raised_event = {}\n"
    let
      root = acceptContractSet(alert).tryGet.primary.root
      set = acceptContractSet(
        "_module = \"siren\"\n_implements = [h'" & toHex(root) & "']\n\n" &
          "siren.test_request = {}\nsiren.test_response = {}\n",
        [alert],
      ).tryGet
      d = Described(
        module: Opt.some("siren"),
        primary: Opt.some(set.primary),
        interfaces: set.interfaces,
      )
      whole = bindingOf(BindRequest(alias: "s"), d).tryGet.binding
    check whole.contract == set.primary.root
    check whole.methods == @[set.primary.rootOf("siren.test")]
    check whole.events.len == 0
    # each by its name: the refusal says what to bind
    for r in [
      BindRequest(alias: "s", methods: Opt.some(@["clear"])),
      BindRequest(alias: "s", events: Opt.some(@["alert.raised_event"])),
    ]:
      let e = refusalOf(bindingOf(r, d))
      check "belongs to the interface " & toHex(root) in e
      check "bind the interface's description" in e

  test "each list narrows itself alone, and an empty one takes none":
    let one = bound("l=ledger_module.lcnbd,methods=wait,post").tryGet.binding
    check one.methods.len == 2
    check one.events.len == 1
    let quiet = bound("l=ledger_module.lcnbd,events=,methods=post").tryGet.binding
    check quiet.methods.len == 1
    check quiet.events.len == 0
    let deaf = bound("l=ledger_module.lcnbd,methods=").tryGet.binding
    check deaf.methods.len == 0
    check deaf.events.len == 1

  test "a method or an event that the contract does not have is refused, with what it has":
    let m = refusalOf(bound("l=ledger_module.lcnbd,methods=pots"))
    check "no method \"pots\"" in m and "it has post, probe, seal, wait" in m
    let e = refusalOf(bound("l=ledger_module.lcnbd,events=posted_event"))
    check "no event \"posted_event\"" in e and "it has ledger.posted_event" in e
    check "it has none" in refusalOf(bound("b=beacon_module.lcnbd,methods=flash"))

  test "[DECISIONS G1421] a remote binding leaves out each method with a marked payload, and names it":
    for reach in ["facade", "open-admission"]:
      checkpoint reach
      let (b, leftOut) = bound("l=ledger_module.lcnbd,reach=" & reach).tryGet
      check leftOut == @["seal"]
      check b.methods.len == 3

  test "[DECISIONS G1421] one marked payload of the two is enough":
    # coverage.mark marks its request alone; with nothing else, nothing is left
    let e = refusalOf(bound("c=coverage_module.lcnbd,reach=facade"))
    check "every method has a marked payload: mark" in e
    check bound("c=coverage_module.lcnbd").isOk

  test "[DECISIONS G1421] a marked method asked for by name on a remote binding is refused":
    for reach in ["facade", "open-admission"]:
      checkpoint reach
      let e =
        refusalOf(bound("l=ledger_module.lcnbd,reach=" & reach & ",methods=post,seal"))
      check "seal has a marked payload" in e and reach in e
    check bound("l=ledger_module.lcnbd,methods=post,seal").isOk

  test "a binding that takes nothing is refused":
    check "no method and no event" in
      refusalOf(bound("l=ledger_module.lcnbd,methods=,events="))
    check "no method and no event" in
      refusalOf(bound("q=" & sdkGeneratedDir & "/quiet_module.lcnbd"))

  test "a module without a contract of its own is bound by its interface":
    check "bind the description of the interface" in
      refusalOf(bound("p=conform_probe_module.lcnbd"))
    check bound("p=conform_probe.lcnbd").isOk

  test "Runtime Control is not a binding":
    let data = readFile(sdkContractDir / "logos_runtime_control.lcnbd")
    let d = readDescription(data.toOpenArrayByte(0, data.high)).tryGet[0]
    check "--runtime-control" in refusalOf(bindingOf(BindRequest(alias: "rc"), d))

suite "bridge: --bind as the command line gives it":
  test "its parts":
    let r = parseBind(
      "far_chain=C:\\gen\\chain.lcnbd,events=chain.tip_event,reach=open-admission,methods=tip,head"
    ).tryGet
    check r.alias == "far_chain"
    check r.path == "C:\\gen\\chain.lcnbd"
    check r.reach == reachOpenAdmission
    check r.methods == Opt.some(@["tip", "head"])
    check r.events == Opt.some(@["chain.tip_event"])
    let bare = parseBind("a=x.lcnbd").tryGet
    check bare.reach == reachLocal
    check bare.methods.isNone and bare.events.isNone
    check parseBind("a=x.lcnbd,methods=").tryGet.methods == Opt.some(newSeq[string]())

  test "what it refuses":
    for (text, why) in [
      ("counter.lcnbd", "ALIAS=FILE"),
      ("=x.lcnbd", "the alias"),
      ("a=", "names no description"),
      ("a=,methods=b", "names no description"),
      ("a=x,b", "belongs to no list"),
      ("a=x,reach=local,b", "belongs to no list"),
      ("a=x,methods=,b", "belongs to no list"),
      ("a=x,methods=b,", "belongs to no list"),
      ("a=x,methods=b,b", "named twice"),
      ("a=x,methods=b,methods=c", "given twice"),
      ("a=x,events=,events=", "given twice"),
      ("a=x,reach=local,reach=local", "given twice"),
      ("a=x,reach=remote", "local, facade, open-admission"),
      ("a=x,reach=", "local, facade, open-admission"),
      ("a=x,method=b", "not reach, methods or events"),
    ]:
      checkpoint text
      check why in refusalOf(parseBind(text))

  test "an alias is an identifier in every SDK's language":
    for good in ["a", "chain", "far_chain", "b2", "a_2b", repeat('a', 64)]:
      checkpoint good
      check checkAlias(good).isOk
    for bad in [
      "",
      "A",
      "farChain",
      "2b",
      "_a",
      "a_",
      "a__b",
      "a-b",
      "a.b",
      "é",
      "a b",
      repeat('a', 65),
    ]:
      checkpoint bad
      check checkAlias(bad).isErr

suite "bridge: what the whole must be, written or read":
  test "an alias, a contract and a method are named once":
    let s = sample()
    check encodeBridge(s).isOk
    let meter = s.bindings[0]
    var other = s.bindings[1]
    other.alias = "meter"
    check "two bindings have the alias meter" in
      refusalOf(makeBridge(s.module, @[meter, other], @[]))
    var again = meter
    again.alias = "meter_two"
    check "name one contract" in refusalOf(makeBridge(s.module, @[meter, again], @[]))
    # Nim reads these as one identifier
    var a = meter
    a.alias = "far_chain"
    other.alias = "farchain"
    check "differ only in underscores" in
      refusalOf(makeBridge(s.module, @[a, other], @[]))
    check "named twice" in
      refusalOf(makeBridge(s.module, @[meter], @["get_self", "get_self"]))

  test "Runtime Control's methods: known ones, and never the three of the routes":
    let meter = sample().bindings[0]
    for m in BridgeRouteMethods:
      checkpoint m
      check m in runtimeControlMethods().tryGet
      check "the bridge itself calls " & m in
        refusalOf(makeBridge("app_bridge", @[meter], @[m]))
    let e = refusalOf(makeBridge("app_bridge", @[meter], @["list_module"]))
    check "no method \"list_module\"" in e and "list_modules" in e
    check "establish_route" notin e
    check refusalOf(makeBridge("app_bridge", @[meter], @[""])).len > 0

  test "what is written is a value of the schema":
    var s = sample()
    s.runtimeControl = @[repeat('a', 129)] # the schema's bound, and no other rule's
    check BridgeRoot in refusalOf(encodeBridge(s))

  test "the module name and at least one binding":
    let meter = sample().bindings[0]
    check makeBridge("App", @[meter], @[]).isErr
    check "reserved" in refusalOf(makeBridge("logos_bridge", @[meter], @[]))
    check "no binding" in refusalOf(makeBridge("app_bridge", @[], @[]))

suite "bridge: what a reader refuses":
  test "another format version, by name, before anything else":
    let e = refusalOf(
      readBridge(
        changed(
          proc(v: CborValue) =
            v.put("version", cbor(2))
            v.put("bindings", cbor("another shape"))
        )
      )
    )
    check "format version 2" in e and "reads version 1" in e

  test "not a bridge file":
    check "not a bridge file" in refusalOf(readBridge([]))
    check "not a bridge file" in refusalOf(readBridge(encodeCbor(cbor(1))))
    check "not a bridge file" in
      refusalOf(
        readBridge(readFile(generatedDir / "meter_module.lcnbd").mapIt(byte(it)))
      )

  test "a value the schema does not admit":
    let e = refusalOf(
      readBridge(
        changed(
          proc(v: CborValue) =
            v.lookup("bindings").get.items[0].put("reach", cbor("remote"))
        )
      )
    )
    check BridgeRoot in e

  test "sets out of order":
    let lists = refusalOf(
      readBridge(
        changed(
          proc(v: CborValue) =
            let m = v.lookup("bindings").get.items[2].lookup("methods").get
            swap(m.items[0], m.items[1])
        )
      )
    )
    check "of the binding ledger is not strictly ascending" in lists
    let bindings = refusalOf(
      readBridge(
        changed(
          proc(v: CborValue) =
            let m = v.lookup("bindings").get
            swap(m.items[0], m.items[1])
        )
      )
    )
    check "not in the order of their aliases" in bindings
    let rc = refusalOf(
      readBridge(
        changed(
          proc(v: CborValue) =
            let m = v.lookup("runtime_control").get
            swap(m.items[0], m.items[1])
        )
      )
    )
    check "Runtime Control methods are not in order" in rc

  test "a rule of the writer that the schema does not express":
    for (edit, why) in [
      (
        proc(v: CborValue) =
          v.lookup("bindings").get.items[0].put("alias", cbor("a__b")),
        "the alias",
      ),
      (
        proc(v: CborValue) =
          v.put("runtime_control", cborArray(cbor("renew_route"))),
        "the bridge itself calls renew_route",
      ),
      (
        proc(v: CborValue) =
          v.put("bindings", cborArray()),
        "no binding",
      ),
      (
        proc(v: CborValue) =
          v.lookup("bindings").get.items[4].put("events", cborArray()),
        "no method and no event",
      ),
      (
        proc(v: CborValue) =
          v.put("module", cbor("App")),
        "module name",
      ),
    ]:
      checkpoint why
      check why in refusalOf(readBridge(changed(edit)))

  test "an encoding that is not deterministic":
    # the version's 1 written in two bytes
    var bytes = goldenBytes
    let key = encodeCbor(cbor("version"))
    for i in 0 .. bytes.len - key.len:
      if bytes[i ..< i + key.len] == key:
        bytes.insert(0x18'u8, i + key.len)
        break
    check bytes.len == goldenBytes.len + 1
    check readBridge(bytes).isErr

suite "bridge: the command line":
  let exe = "build/tools/lcn_common_bridge".addFileExt(ExeExt)
  setup:
    when not deviceTarget:
      if not fileExists(exe):
        let (built, code) = execCmdEx(
          quoteShellCommand(
            [
              getCurrentCompilerExe(),
              "c",
              "--hints:off",
              "--nimcache:build/nimcache/lcn_common_bridge",
              "-o:" & exe,
              "lcn_common.nim",
            ]
          )
        )
        checkpoint built
        require code == 0

  proc run(args: openArray[string]): (string, int) =
    result = execCmdEx(quoteShellCommand(@[exe] & @args), options = {poStdErrToStdOut})
    checkpoint result[0]

  test "it writes the committed file, and says what it left out":
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      let dir = "build/lcn_common_bridge"
      removeDir(dir)
      var args = @["bridge", "--module:" & golden.module, "--out:" & dir]
      for i in 0 ..< golden.binds.len:
        args.add("--bind:" & golden.bindArgument(i))
      args.add("--runtime-control:" & golden.runtimeControl.join(","))
      let (said, code) = run(args)
      check code == 0
      check readFile(dir / "app_bridge.bridge").mapIt(byte(it)) == goldenBytes
      check "left out of ledger: seal" in said

  test "it refuses what it cannot write, and then writes nothing":
    when deviceTarget:
      skipWithout "`nim`, which builds lcn-common"
    else:
      let dir = "build/lcn_common_bridge_bad"
      removeDir(dir)
      let
        meter = "--bind:meter=" & generatedDir / "meter_module.lcnbd"
        ledger = "--bind:l=" & generatedDir / "ledger_module.lcnbd"
        module = "--module:app_bridge"
      for (args, why) in [
        (@[meter], "needs --module"),
        (@[module], "needs a --bind"),
        (@[module, meter, meter], "two bindings have the alias meter"),
        (@[module, meter & ",methods=write"], "no method \"write\""),
        (@[module, ledger & ",reach=facade,methods=seal"], "marked payload"),
        (@[module, meter & "x"], "cannot read"),
        (@[module, "--bind:m=" & meterCddl], "not a binding description"),
        (@[module, meter, "--runtime-control:nothing"], "no method \"nothing\""),
        (@[module, meter, "--runtime-control:close_route"], "itself calls close_route"),
        (@[module, meter, "--system"], "with --bind"),
        (@[module, meter, meterCddl], "with --bind"),
      ]:
        checkpoint args.join(" ")
        let (said, code) = run(@["bridge", "--out:" & dir] & args)
        check code == 1
        check why in said
      let (said, code) = run(["describe", "--out:" & dir, meter, meterCddl])
      check code == 1 and "apply to bridge only" in said
      check not dirExists(dir)

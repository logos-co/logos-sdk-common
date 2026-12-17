## By-path conformance runner for `lcn-conform` (SDK-2b; stepSDK-plan §6.2) [IMPL].
##
## Drives any compiled Logos module library (`.so`/`.dylib`) purely through its
## exported C ABI symbols using `bypath`, `fakeprovider`, `freshthread`,
## `kitruntime`, `standin`, `vectors`, and `conform_typed.c`.

{.push raises: [], gcsafe.}

when defined(posix):
  import
    std/[atomics, dynlib, locks, monotimes, os, osproc, posix, sets, strutils, times]
  import results
  import ../../abi/[checks, cstatus, types]
  import ../../base/hex
  import ../../cbor
  import ../../codegen/[describe, exports]
  import ../../iface/[accept, outcome, payload, provider, surface]
  import
    ../[bypath, fakeprovider, freshthread, kitruntime, repopaths, routerefusal, standin]
  import ./[rowstatus, typed, vectors]

  export rowstatus

  const
    EnvLib* = "LCN_CONFORM_LIB"
    EnvModule* = "LCN_CONFORM_MODULE"
    EnvDesc* = "LCN_CONFORM_DESC"
    EnvConfig* = "LCN_CONFORM_CONFIG"
    EnvStateDir* = "LCN_CONFORM_STATE_DIR"
    EnvProvLib* = "LCN_CONFORM_PROV_LIB"
    EnvProvMod* = "LCN_CONFORM_PROV_MOD"
    EnvLib2* = "LCN_CONFORM_LIB2"
    EnvMod2* = "LCN_CONFORM_MOD2"
    EnvPreload* = "LCN_CONFORM_PRELOAD"
    EnvDeliveryBound* = "LCN_CONFORM_DELIVERY_BOUND"
    EnvHasAsync* = "LCN_CONFORM_HAS_ASYNC"
    EnvHasEvents* = "LCN_CONFORM_HAS_EVENTS"
    EnvMode* = "LCN_CONFORM_MODE"
    EnvProbes* = "LCN_CONFORM_PROBES"
    EnvLeaseRow* = "LCN_CONFORM_LEASE_ROW"
    EnvOneInstance* = "LCN_CONFORM_ONE_INSTANCE"
      ## "1": the module declares one live instance per process (`init` item 7)
    EnvRefusalCode* = "LCN_CONFORM_REFUSAL_CODE"
      ## `route_refusal`'s code: NOT_READY or NOT_AUTHORISED
    RefusalCodes* = ["NOT_READY", "NOT_AUTHORISED"]
      ## [Fable's conform-route-refusal decision §3] `route_refusal` runs once
      ## with each
    RefusedMarker = "LCN_CONFORM_ROUTE_REQUESTS_REFUSED="
      ## a row child's last line: the route requests `routerefusal` refused
    NoRouteMarker = "LCN_CONFORM_NO_ROUTE_REQUEST="
      ## `route_refusal`: the module had not asked by the end of the first
      ## wait; the rest of the line says why the row does not apply
    MethodsMarker = "LCN_CONFORM_REFUSAL_METHODS="
      ## `route_refusal`: `called/declared`, the methods checks 2 and 3
      ## called (those with a valid vector) of those declared
    SanitizerSlow = when defined(asan) or defined(tsan) or defined(msan): 4 else: 1
      ## how many times longer a sanitizer build waits for what will happen
      ## [IMPL]; a bound a check is about is never scaled
    FirstAskMs* = 2_000 * SanitizerSlow
      ## how long `route_refusal` waits for the module's first route request.
      ## A Nim kit module's first request from a new thread loads two Runtime
      ## Control schemas on that thread, its kit's and this row's binding's:
      ## about 50 ms in a debug build, 0.5 s in a sanitizer build on a fast
      ## host and past 2 s on CI runners. A sanitizer build waits
      ## `SanitizerSlow` times as long [IMPL].
    RefusalDestroyMs* = 2_000 ## `route_refusal` check 4: `_MODULE_destroy`'s bound
    LateAskMs* = 2_000
      ## `route_refusal` check 5: how long it watches for a request after
      ## `_MODULE_destroy`; a later one is not seen
    LeaseRows* = [
      "renew", "subscription", "reopen", "late_renewal", "retry", "no_extension",
      "transport_end",
    ] ## [docs/ROUTE-LEASE.md R10] `consumer --lease`'s cases
    LeaseConfinedRows* = ["confined"]
      ## [docs/ROUTE-LEASE.md R8, R10] `consumer --lease-confined`'s cases, for
      ## a consumer whose probe runs on its confined module thread
    LeaseValidityMs = 60_000'i64 ## the stand-in's route validity in those cases

  type
    RowResult* = object
      row*: string
      status*: RowStatus
      detail*: string
      refused*: int
        ## route requests the row's child refused (`routerefusal`); 0 when
        ## it ended early
      unchecked*: int
        ## `route_refusal`: declared methods checks 2 and 3 did not call, for
        ## want of a valid vector; none of them counts as passed

    CheckConfig* = object
      libPath*: string
      moduleName*: string
      descPath*: string
      configHex*: string
      stateDir*: string
      onlyRows*: seq[string]
      skipRows*: seq[string]
      deadlineMs*: int
      oneInstance*: bool
        ## [IMPL; Fable's chat-module-one-per-process decision N1] The module
        ## allows one live instance per process and refuses an init while one
        ## lives (`--one-instance`): the `init` row's item 7 then expects
        ## exactly one of its four inits to succeed.

    ProbeCaps* = object
      hasProbe*: bool
      mode*: string
      probes*: seq[string]
      asyncApi*: bool

  # Helpers -----------------------------------------------------------------------------

  proc decodeHexBytes(s: string): Result[seq[byte], string] =
    if s.len == 0:
      return ok(newSeq[byte]())
    try:
      let raw = parseHexStr(s.strip)
      var res = newSeq[byte](raw.len)
      for i, c in raw:
        res[i] = byte(c)
      ok(res)
    except ValueError as e:
      err(e.msg)

  proc readFileBytes(path: string): Result[seq[byte], string] =
    try:
      let s = readFile(path)
      var res = newSeq[byte](s.len)
      for i, c in s:
        res[i] = byte(c)
      ok(res)
    except CatchableError as e:
      err(e.msg)

  proc loadBindingFromDesc(
      descPath: string
  ): Result[(Described, ModuleBinding), string] =
    let bytes = ?readFileBytes(descPath)
    let (d, _) = ?readDescription(bytes)
    let b = ?d.binding
    ok((d, b))

  proc makeInitInput(
      cfg: seq[byte],
      stateDir: cstring = nil,
      publishFn: LogosPublishFn = nil,
      publishUser: pointer = nil,
      includePublish = true,
  ): LogosModuleInitInput =
    ## [Fable's conform-route-refusal decision B1] The module's Runtime
    ## Control binding refuses a route request (`routerefusal`) and aborts on
    ## every other call, as `kitruntime`'s does.
    result =
      refusingInput(publish = includePublish, stateDir = stateDir, configuration = cfg)
    if not publishFn.isNil:
      result.publish = publishFn
      result.publishUserData = publishUser

  proc loadLifecycleLib(
      path, module: string
  ): tuple[
    handle: LibHandle,
    name: NameFn,
    init: InitFn,
    destroy: DestroyFn,
    callSurface: CallSurfaceFn,
    free: FreeFn,
    dispatch: DispatchFn,
    asyncApi: AsyncApiFn,
  ] =
    let handle = cast[LibHandle](dlopen(cstring(path), LoadFlags))
    need(handle != nil, "dlopen failed for " & path)
    template sym(T: typedesc, suffix: string, req: bool): untyped =
      let p = handle.symAddr(cstring("logos_" & module & "_MODULE_" & suffix))
      if req:
        need(p != nil, "missing required symbol logos_" & module & "_MODULE_" & suffix)
      cast[T](p)

    result.handle = handle
    result.name = sym(NameFn, "name", true)
    result.init = sym(InitFn, "init", true)
    result.destroy = sym(DestroyFn, "destroy", true)
    result.callSurface = sym(CallSurfaceFn, "call_surface", false)
    result.free = sym(FreeFn, "free", false)
    result.dispatch = sym(DispatchFn, "dispatch", false)
    result.asyncApi = sym(AsyncApiFn, "async_api", false)

  proc hasContractSurface(lib: Library): bool =
    not lib.callSurface.isNil and not lib.dispatch.isNil and not lib.free.isNil

  # Publish capture harness for probe rows (shared C-safe state) ------------------------

  var
    pubLock: Lock
    pubHold: Atomic[bool]
    pubHolding: Atomic[bool]
    pubDelayMs: Atomic[int]
    pubReturnCode: Atomic[int32]
    pubCount: Atomic[int]
    pubScopedCount: Atomic[int]
    pubAfterDestroy: Atomic[int]
    pubDestroyed: Atomic[bool]
    pubBytesTotal: Atomic[int64]
  initLock(pubLock)

  proc resetPubHarness() =
    pubHold.store(false)
    pubHolding.store(false)
    pubDelayMs.store(0)
    pubReturnCode.store(0)
    pubCount.store(0)
    pubScopedCount.store(0)
    pubAfterDestroy.store(0)
    pubDestroyed.store(false)
    pubBytesTotal.store(0)

  proc conformPublishOp(
      userData: pointer,
      eventName: cstring,
      cborData: ptr UncheckedArray[uint8],
      cborDataLen: csize_t,
  ): CErrorCode {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "touches atomics only".} =
    if pubDestroyed.load:
      pubAfterDestroy += 1
    while pubHold.load:
      pubHolding.store(true)
      sleep(1)
    pubHolding.store(false)
    let d = pubDelayMs.load
    if d > 0:
      sleep(d)
    pubCount += 1
    pubBytesTotal += int64(cborDataLen)
    CErrorCode(pubReturnCode.load)

  proc conformScopedPublishOp(
      invocation: ptr LogosInvocationContext,
      eventName: cstring,
      cborData: ptr UncheckedArray[uint8],
      cborDataLen: csize_t,
  ): LogosResult {.cdecl, gcsafe, raises: [], lcnNoNimHeap: "touches atomics only".} =
    if pubDestroyed.load:
      pubAfterDestroy += 1
    let d = pubDelayMs.load
    if d > 0:
      sleep(d)
    pubScopedCount += 1
    LogosResult()

  # Exported dynamic symbol check (POSIX nm / readelf) ----------------------------------

  proc checkExportedSymbols(
      libPath: string, expected: HashSet[string]
  ): Result[void, string] =
    ## Uses `readelf --dyn-syms` on Linux or `nm -gU` on macOS to verify no
    ## non-ABI symbols (and on Linux no `UNIQUE` symbols) are exported.
    const boilerplate = [
      "_init", "_fini", "__bss_start", "_edata", "_end", "__end__", "_bss_end__",
      "__bss_start__", "__bss_end__", "__gmon_start__",
    ]
    when defined(linux):
      try:
        let (output, exitCode) =
          execCmdEx("readelf -W --dyn-syms " & quoteShell(libPath))
        if exitCode != 0:
          return ok() # tool not present in minimal env; dlsym check still enforced
        for line in output.splitLines():
          let cols = line.splitWhitespace()
          # readelf --dyn-syms: Num: Value Size Type Bind Vis Ndx Name
          if cols.len < 8 or not cols[0].endsWith(":"):
            continue
          let bindKind = cols[4]
          let ndx = cols[6]
          let rawName = cols[7]
          if ndx == "UND":
            continue
          if bindKind == "UNIQUE":
            return err("exported UNIQUE dynamic symbol: " & rawName)
          if bindKind notin ["GLOBAL", "WEAK"]:
            continue
          let sym = rawName.split('@')[0]
          if sym.len == 0 or sym in boilerplate or
              sym.startsWith("_Z") == false and sym.startsWith("__"):
            if sym in boilerplate:
              continue
          if sym notin expected:
            return err("unexpected exported dynamic symbol: " & sym)
        return ok()
      except CatchableError:
        return ok()
    elif defined(macosx):
      try:
        let (output, exitCode) = execCmdEx("nm -gU " & quoteShell(libPath))
        if exitCode != 0:
          return ok()
        for line in output.splitLines():
          let cols = line.splitWhitespace()
          if cols.len < 3:
            continue
          var sym = cols[^1]
          if sym.startsWith("_"):
            sym = sym[1 .. ^1]
          if sym in boilerplate:
            continue
          if sym notin expected:
            return err("unexpected exported dynamic symbol: " & sym)
        return ok()
      except CatchableError:
        return ok()
    else:
      ok()

  # Child cases for `lcn-conform check` -------------------------------------------------

  proc envCfg(): (string, string, string, seq[byte], string) =
    let libPath = getEnv(EnvLib)
    let modName = getEnv(EnvModule)
    let descPath = getEnv(EnvDesc)
    let cfgHex = getEnv(EnvConfig)
    let stateDir = getEnv(EnvStateDir)
    let cfg = decodeHexBytes(cfgHex).valueOr:
      failCase("invalid --config hex: " & error)
    (libPath, modName, descPath, cfg, stateDir)

  proc childProbeCaps() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let lc = loadLifecycleLib(libPath, modName)
    let hasAsync = not lc.asyncApi.isNil and not lc.asyncApi().isNil
    echo "ASYNC=" & (if hasAsync: "1" else: "0")
    if lc.callSurface.isNil or lc.dispatch.isNil or lc.free.isNil:
      echo "HAS_CONTRACT=0"
      echo "HAS_PROBE=0"
      return
    echo "HAS_CONTRACT=1"
    var n: csize_t = 0
    let p = lc.callSurface(addr n)
    var hasProbe = false
    var hasEvents = false
    if not p.isNil and n > 0:
      let bytes = @(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1))
      let b = acceptCallSurfaceDescriptor(bytes, modName)
      if b.isOk:
        hasEvents = b.get.callSurface.events.len > 0
        hasProbe = b.get.callSurface.findMethod("capabilities").isSome
    echo "HAS_EVENTS=" & (if hasEvents: "1" else: "0")
    if not hasProbe:
      echo "HAS_PROBE=0"
      return
    let lib = load(libPath, modName)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp = makeInitInput(cfg, sd, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("probe caps init failed: " & $error.code & " " & error.message.get(""))
    let res = inst.call("capabilities", encodeCbor(cborMap()))
    inst.stop()
    need(res.status.isOk, "capabilities call failed: " & $res.code & " " & res.message)
    let v = decodeCbor(res.response).valueOr:
      failCase("capabilities response invalid CBOR")
    let mode = v.lookup("mode").get(cbor("")).text
    var probes: seq[string]
    let pArr = v.lookup("probes")
    if pArr.isSome and pArr.get.kind == ckArray:
      for item in pArr.get.items:
        if item.kind == ckText:
          probes.add(item.text)
    let asyncField = v.lookup("async_api")
    let asyncFlag =
      asyncField.isSome and asyncField.get.kind == ckSimple and
      asyncField.get.simple == SimpleTrue
    echo "HAS_PROBE=1"
    echo "MODE=" & mode
    echo "PROBES=" & probes.join(",")
    echo "PROBE_ASYNC=" & (if asyncFlag: "1" else: "0")

  proc childRowExports() =
    let (libPath, modName, descPath, _, _) = envCfg()
    let lc = loadLifecycleLib(libPath, modName)
    need($lc.name() == modName, "name mismatch: " & $lc.name() & " != " & modName)
    let hasAsync = not lc.asyncApi.isNil and not lc.asyncApi().isNil
    var expected = initHashSet[string]()
    if descPath.len > 0:
      let (d, b) = loadBindingFromDesc(descPath).valueOr:
        failCase("cannot read description: " & error)
      let live = d.configuration.isSome and d.configuration.get.live
      let syms = bindingSymbols(b, live = live, asyncApi = hasAsync).valueOr:
        failCase("bindingSymbols failed: " & error)
      for s in syms:
        expected.incl(s)
        need(lc.handle.symAddr(cstring(s)) != nil, "missing exported symbol: " & s)
      # Verify leaked internal symbols are hidden
      for forbidden in ["blake3_hasher_init", "blake3_version", "NimMain"]:
        need(
          lc.handle.symAddr(cstring(forbidden)) == nil,
          "forbidden internal symbol exported: " & forbidden,
        )
      let symCheck = checkExportedSymbols(libPath, expected)
      if symCheck.isErr:
        failCase(symCheck.error)

  proc childRowCallSurface() =
    let (libPath, modName, descPath, _, _) = envCfg()
    let lc = loadLifecycleLib(libPath, modName)
    need($lc.name() == modName, "name mismatch: " & $lc.name())
    if lc.callSurface.isNil:
      # Lifecycle-only module (e.g. idle_module): verify desc has no contract
      if descPath.len > 0:
        let (_, b) = loadBindingFromDesc(descPath).valueOr:
          failCase("cannot read description: " & error)
        need(b.primary.isNone and b.interfaces.len == 0, "missing _MODULE_call_surface")
      return
    var n1, n2: csize_t = 0
    let p1 = lc.callSurface(addr n1)
    let p2 = lc.callSurface(addr n2)
    need(not p1.isNil and n1 > 0, "call_surface returned null or empty")
    need(n1 == n2, "call_surface length changed between calls")
    let b1 = @(cast[ptr UncheckedArray[uint8]](p1).toOpenArray(0, int(n1) - 1))
    let b2 = @(cast[ptr UncheckedArray[uint8]](p2).toOpenArray(0, int(n2) - 1))
    need(b1 == b2, "call_surface bytes changed between calls")
    let parsed = acceptCallSurfaceDescriptor(b1, modName)
    need(parsed.isOk, "call_surface rejected by acceptCallSurfaceDescriptor")
    if descPath.len > 0:
      let (_, b) = loadBindingFromDesc(descPath).valueOr:
        failCase("cannot read description: " & error)
      let want = callSurfaceDescriptor(b).valueOr:
        failCase("callSurfaceDescriptor failed: " & error)
      need(
        b1 == want, "call_surface bytes differ from description's canonical descriptor"
      )

  const InitMessageBytes = 256 ## how much of a refused init's message item 7 keeps

  type ConcurrentInitArg = object
    initFn: InitFn
    input: ptr LogosModuleInitInput
    ctx: ptr LogosModuleContext
    code: CErrorCode
    messageNil: bool
    message: array[InitMessageBytes + 1, char]
      ## copied on the thread that got it, cut at `InitMessageBytes`

  proc concurrentInitWorker(arg: pointer) {.cdecl, lcnNoNimHeap: "init worker".} =
    let a = cast[ptr ConcurrentInitArg](arg)
    var ctx: ptr LogosModuleContext = nil
    let r = a.initFn(a.input, addr ctx)
    a.ctx = ctx
    a.code = r.code
    a.messageNil = r.message.isNil
    var n = 0
    if not a.messageNil:
      while n < InitMessageBytes and r.message[n] != '\0':
        a.message[n] = r.message[n]
        inc n
    a.message[n] = '\0'

  proc liveAnswers(
      dispatch: ModuleDispatchFn,
      free: ModuleFreeFn,
      ctx: ptr LogosModuleContext,
      modName: string,
  ): string =
    ## [N1] One dispatch on the live context after the refused inits: a valid
    ## request vector's method, which must not answer INVALID_PARAMS or
    ## METHOD_NOT_FOUND, or with none an unknown method, which must answer
    ## METHOD_NOT_FOUND. What it called, for the report.
    let vecs = buildContractVectors(modName).valueOr:
      failCase("buildContractVectors failed: " & error)
    for vec in vecs:
      if vec.side == vsRequest and vec.expectedCode == ecOk:
        let o = call(dispatch, free, ctx, vec.meth, vec.cbor)
        need(
          o.code notin {ecInvalidParams, ecMethodNotFound},
          "item 7 (one instance): the live context answered " & $o.code &
            " to valid vector " & vec.name & " (" & vec.meth & ")",
        )
        return vec.meth & " (valid vector " & vec.name & ")"
    let o = call(dispatch, free, ctx, "__lcn_conform_nosuch__", encodeCbor(cborMap()))
    need(
      o.code == ecMethodNotFound,
      "item 7 (one instance): the live context answered " & $o.code &
        " to an unknown method, want METHOD_NOT_FOUND",
    )
    "an unknown method (no valid vector)"

  proc childRowInit() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let hasEvents = getEnv(EnvHasEvents) == "1"
    let lc = loadLifecycleLib(libPath, modName)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    # 1. Null input
    var ctx: ptr LogosModuleContext = cast[ptr LogosModuleContext](0x1)
    var r = lc.init(nil, addr ctx)
    need(r.code != CErrorCode(0), "init(NULL, &ctx) succeeded")
    need(ctx == nil, "init(NULL, &ctx) did not clear out_context")
    # 2. Null outContext
    var valid = makeInitInput(cfg, sd, includePublish = true)
    r = lc.init(addr valid, nil)
    need(r.code != CErrorCode(0), "init(&input, NULL) succeeded")
    # 3. Wrong ABI version
    var badVer = valid
    badVer.abiVersion = 99
    ctx = cast[ptr LogosModuleContext](0x1)
    r = lc.init(addr badVer, addr ctx)
    need(
      r.code == CErrorCode(ord(ecVersionMismatch)) or
        r.code == CErrorCode(ord(ecInvalidParams)),
      "init(bad abiVersion) unexpected code: " & $r.code,
    )
    need(ctx == nil, "init(bad abiVersion) did not leave ctx nil")
    # 4. Struct size too small
    var badSize = valid
    badSize.structSize = 4
    ctx = cast[ptr LogosModuleContext](0x1)
    r = lc.init(addr badSize, addr ctx)
    need(r.code != CErrorCode(0) and ctx == nil, "init(small structSize) succeeded")
    # 5. Missing publish when module declares events
    if hasEvents:
      var noPub = valid
      noPub.publish = nil
      ctx = cast[ptr LogosModuleContext](0x1)
      r = lc.init(addr noPub, addr ctx)
      need(
        r.code != CErrorCode(0) and ctx == nil,
        "init(no publish on event module) succeeded",
      )
    # 6. Borrowed input (wiped immediately after init returns)
    block:
      let heapInp =
        cast[ptr LogosModuleInitInput](allocShared0(sizeof(LogosModuleInitInput)))
      var cfgCopy: ptr UncheckedArray[uint8] = nil
      if cfg.len > 0:
        cfgCopy = cast[ptr UncheckedArray[uint8]](allocShared0(cfg.len))
        copyMem(cfgCopy, unsafeAddr cfg[0], cfg.len)
      heapInp[] = valid
      heapInp.configurationCbor = cfgCopy
      heapInp.configurationCborLen = csize_t(cfg.len)
      ctx = nil
      r = lc.init(heapInp, addr ctx)
      need(
        r.code == CErrorCode(0) and ctx != nil, "borrowed-input init failed: " & $r.code
      )
      zeroMem(heapInp, sizeof(LogosModuleInitInput))
      deallocShared(heapInp)
      if not cfgCopy.isNil:
        zeroMem(cfgCopy, cfg.len)
        deallocShared(cfgCopy)
      lc.destroy(ctx)
    # 7. Concurrent inits [SPEC INTERFACE l.1894-1896]: four fresh threads
    # released together, joined after (Fable's chat-module-one-per-process
    # decision N3). Each successful one is a distinct context.
    var args: array[4, ConcurrentInitArg]
    var argPtrs: array[4, pointer]
    for i in 0 ..< 4:
      args[i] = ConcurrentInitArg(initFn: lc.init, input: addr valid)
      argPtrs[i] = addr args[i]
    onFreshThreadsTogether(concurrentInitWorker, argPtrs)
    if getEnv(EnvOneInstance) != "1":
      for i in 0 ..< 4:
        need(
          args[i].code == CErrorCode(0) and args[i].ctx != nil,
          "concurrent init failed: " & $args[i].code & (
            if args[i].messageNil: ""
            else: " " & $cast[cstring](addr args[i].message[0])
          ),
        )
        for j in 0 ..< i:
          need(args[i].ctx != args[j].ctx, "concurrent init returned duplicate context")
      for i in 0 ..< 4:
        lc.destroy(args[i].ctx)
      echo "item 7: 4 inits started together, 4 distinct contexts"
    else:
      # [N1] The declared one-instance mode: exactly one succeeds; the others
      # are refused, each with a null context and a message; the live one
      # still answers; after its destroy one more init succeeds.
      var live = -1
      var said = ""
      for i in 0 ..< 4:
        if args[i].code == CErrorCode(0):
          need(
            args[i].ctx != nil,
            "item 7 (one instance): init " & $i &
              " answered LOGOS_OK with a null context",
          )
          need(
            live < 0,
            "item 7 (one instance): more than one of 4 concurrent inits succeeded, " &
              "but the module declares one live instance per process",
          )
          live = i
        else:
          need(
            args[i].ctx == nil,
            "item 7 (one instance): refused init " & $i & " (" & $args[i].code &
              ") left a non-null context",
          )
          need(
            not args[i].messageNil and args[i].message[0] != '\0',
            "item 7 (one instance): refused init " & $i & " (" & $args[i].code &
              ") has no message",
          )
          if said.len == 0:
            said = $args[i].code & " " & $cast[cstring](addr args[i].message[0])
      need(live >= 0, "item 7 (one instance): none of 4 concurrent inits succeeded")
      let answered =
        if lc.dispatch.isNil or lc.free.isNil:
          "nothing (a lifecycle-only module has no dispatch)"
        else:
          liveAnswers(lc.dispatch, lc.free, args[live].ctx, modName)
      lc.destroy(args[live].ctx)
      var again: ptr LogosModuleContext = nil
      let r2 = lc.init(addr valid, addr again)
      need(
        r2.code == CErrorCode(0) and again != nil,
        "item 7 (one instance): an init after the live instance's _MODULE_destroy " &
          "failed: " & $r2.code & (if r2.message.isNil: ""
        else: " " & $r2.message),
      )
      lc.destroy(again)
      echo "item 7 in the declared one-instance mode (--one-instance): 1 of 4 inits " &
        "started together succeeded; 3 refused, each with a null context and a " &
        "message (first: " & said & "); the live context answered " & answered &
        "; after its _MODULE_destroy one more init succeeded"

  proc childRowDispatch() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let lib = load(libPath, modName)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp = makeInitInput(cfg, sd, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("dispatch init failed: " & $error.code)
    defer:
      inst.stop()
    # 1. METHOD_NOT_FOUND for `schema` and unknown method
    for m in ["schema", "__lcn_conform_nosuch__"]:
      let o = inst.call(m, encodeCbor(cborMap()))
      need(
        o.code == ecMethodNotFound,
        "dispatch(" & m & ") got " & $o.code & ", want METHOD_NOT_FOUND",
      )
    # 2. Shared validation vectors for this contract (if known)
    let vecs = buildContractVectors(modName).valueOr:
      failCase("buildContractVectors failed: " & error)
    var ran = 0
    for vec in vecs:
      if vec.side != vsRequest:
        continue
      inc ran
      let o = inst.call(vec.meth, vec.cbor)
      if vec.expectedCode != ecOk:
        need(
          o.code == vec.expectedCode,
          "vector " & vec.name & " (" & vec.meth & "): got " & $o.code & ", want " &
            $vec.expectedCode,
        )
        need(
          o.detail == vec.expectedDetail,
          "vector " & vec.name & " (" & vec.meth & "): detail mismatch: got " &
            toHex(o.detail) & ", want " & toHex(vec.expectedDetail),
        )
      else:
        need(
          o.code != ecInvalidParams and o.code != ecMethodNotFound,
          "valid vector " & vec.name & " (" & vec.meth & ") rejected with " & $o.code &
            ": " & o.message,
        )
    # 3. Universal malformed/non-deterministic checks on first declared method
    var n: csize_t = 0
    let p = lib.callSurface(addr n)
    if not p.isNil and n > 0:
      let bytes = @(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1))
      let b = acceptCallSurfaceDescriptor(bytes, modName)
      if b.isOk and b.get.callSurface.methods.len > 0:
        let firstMethod = b.get.callSurface.methods[0].bare
        # Truncated CBOR map -> malformed-cbor on both dispatch and deferred surfaces
        let oTrunc = inst.call(firstMethod, @[0xA1'u8])
        need(
          oTrunc.code == ecInvalidParams, "truncated CBOR did not fail INVALID_PARAMS"
        )
        need(
          oTrunc.detail ==
            invalidParamsDetail(iprMalformedCbor, Opt.none(seq[CborValue])),
          "truncated CBOR detail mismatch",
        )
        # Indefinite map -> non-deterministic-cbor
        let oIndef = inst.call(firstMethod, @[0xBF'u8, 0xFF'u8])
        need(
          oIndef.code == ecInvalidParams, "indefinite map did not fail INVALID_PARAMS"
        )
        need(
          oIndef.detail ==
            invalidParamsDetail(iprNonDeterministicCbor, Opt.none(seq[CborValue])),
          "indefinite map detail mismatch",
        )
    echo "VECTORS_CHECKED=" & $ran

  type DiagWorkerArg = object
    lib: ptr Library
    ctx: ptr LogosModuleContext
    failures: ptr Atomic[int]

  proc diagWorker(arg: pointer) {.cdecl, lcnNoNimHeap: "diag worker".} =
    let a = cast[ptr DiagWorkerArg](arg)
    for _ in 0 ..< 16:
      var outBuf: ptr UncheckedArray[uint8] = nil
      var outLen: csize_t = 0
      var emptyMap: array[1, uint8] = [0xA0'u8]
      let r = a.lib.dispatch(
        a.ctx,
        cstring("__lcn_conform_diag__"),
        cast[ptr UncheckedArray[uint8]](addr emptyMap[0]),
        1,
        addr outBuf,
        addr outLen,
      )
      if r.code != CErrorCode(ord(ecMethodNotFound)) or not outBuf.isNil or outLen != 0:
        a.failures[] += 1
      # `_free(ctx, NULL)` must be a harmless no-op
      a.lib.free(a.ctx, nil)

  proc childRowDiagnostics() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    var lib = load(libPath, modName)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp = makeInitInput(cfg, sd, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("diagnostics init failed: " & $error.code)
    defer:
      inst.stop()
    # `_free(ctx, NULL)` harmless no-op
    lib.free(inst.context, nil)
    # Concurrent calls on one context from fresh threads
    var failures: Atomic[int]
    var arg = DiagWorkerArg(lib: addr lib, ctx: inst.context, failures: addr failures)
    for _ in 0 ..< 4:
      discard onFreshThread(diagWorker, addr arg)
    need(failures.load == 0, "concurrent diagnostic/free checks had failures")

  proc childRowTyped() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let lib = load(libPath, modName)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp = makeInitInput(cfg, sd, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("typed init failed: " & $error.code)
    let (ok, msg) = runTypedSuite(lib.handle, modName, inst.context)
    inst.stop()
    need(ok, msg)

  proc childRowAsyncProvider() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let lib = load(libPath, modName)
    let apiRes = lib.pick()
    need(apiRes.isOk, "async_api invalid: " & apiRes.error)
    let api = apiRes.get
    need(not api.isNil, "no _MODULE_async_api exported")
    need(lib.asyncApi() == api, "async_api pointer changed across calls")
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp = makeInitInput(cfg, sd, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("async_provider init failed: " & $error.code)
    defer:
      inst.stop()
    # 1. Unknown method via submit -> METHOD_NOT_FOUND, exactlyOnce, unchanged
    let fi1 = inst.submit("__lcn_conform_nosuch__", encodeCbor(cborMap()))
    let o1 = inst.settle(fi1)
    need(o1.code == ecMethodNotFound, "submit unknown got " & $o1.code)
    need(fi1.exactlyOnce, "submit unknown did not complete/release exactly once")
    need(fi1.lateUses.load == 0, "context used after release")
    # 2. Pre-cancelled invocation -> CANCELLED
    let fi2 = inst.submit("__lcn_conform_nosuch__", encodeCbor(cborMap()))
    let o2 = inst.settle(fi2)
    need(fi2.exactlyOnce, "second submit did not complete/release exactly once")
    # Pre-cancelled using capabilities if probe exists, else first method
    var targetMethod = "__lcn_conform_nosuch__"
    var targetParams = encodeCbor(cborMap())
    var n: csize_t = 0
    let p = lib.callSurface(addr n)
    if not p.isNil and n > 0:
      let bytes = @(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1))
      let b = acceptCallSurfaceDescriptor(bytes, modName)
      if b.isOk and b.get.callSurface.findMethod("capabilities").isSome:
        targetMethod = "capabilities"
    let fi3 = prepareFake(40, targetMethod, targetParams)
    fi3.cancelled.store(true)
    api.submit(inst.context, addr fi3.inv)
    need(fi3.settledIn(10_000), "pre-cancelled invocation did not settle")
    need(fi3.exactlyOnce, "pre-cancelled invocation not completed/released once")
    if targetMethod == "capabilities":
      need(
        fi3.status.isErr and fi3.status.error.code == ecCancelled,
        "pre-cancelled capabilities did not answer CANCELLED",
      )
    clearFake(fi3)

  proc childRowPublish() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let mode = getEnv(EnvMode)
    let lib = load(libPath, modName)
    resetPubHarness()
    fakePublish = conformScopedPublishOp
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp =
      makeInitInput(cfg, sd, publishFn = conformPublishOp, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("publish init failed: " & $error.code)
    defer:
      inst.stop()

    proc burst(count, size: uint32, scoped: bool): CborValue =
      let req = encodeCbor(
        cborMap(
          (cbor("count"), cbor(uint64(count))),
          (cbor("payload_size"), cbor(uint64(size))),
          (cbor("scoped"), cbor(scoped)),
        )
      )
      let o = inst.call("publish_burst", req)
      need(o.status.isOk, "publish_burst failed: " & $o.code & " " & o.message)
      decodeCbor(o.response).valueOr:
        failCase("publish_burst invalid response CBOR")

    # 1. Scoped publish delivered before completion
    let scopedBefore = pubScopedCount.load
    let sResp = burst(2, 16, true)
    need(sResp.lookup("accepted").get(cbor(0'u64)).uint == 2, "scoped accepted != 2")
    need(
      pubScopedCount.load == scopedBefore + 2,
      "scoped publish not delivered before completion",
    )

    if mode == "confined":
      # 2. G337 64-event bound: hold publish callback on first event, then burst 100
      pubCount.store(0)
      pubHold.store(true)
      discard burst(1, 16, false)
      let began = getMonoTime()
      while not pubHolding.load:
        if (getMonoTime() - began).inMilliseconds > 5_000:
          failCase("publish callback was not reached for first event")
        sleep(1)
      let flood = burst(100, 16, false)
      let accepted64 = flood.lookup("accepted").get(cbor(0'u64)).uint
      let refused36 = flood.lookup("refused").get(cbor(0'u64)).uint
      need(
        accepted64 == 64, "G337 event bound: expected 64 accepted, got " & $accepted64
      )
      need(refused36 == 36, "G337 event bound: expected 36 refused, got " & $refused36)
      pubHold.store(false)
      # Wait until all 65 events are delivered
      let w1 = getMonoTime()
      while pubCount.load < 65:
        if (getMonoTime() - w1).inMilliseconds > 10_000:
          failCase("G337 event bound: only " & $pubCount.load & "/65 events delivered")
        sleep(1)

      # 3. G337 1 MiB byte bound: hold publish callback, burst 20 x 131072 bytes (~128 KiB each)
      pubCount.store(0)
      pubBytesTotal.store(0)
      pubHold.store(true)
      discard burst(1, 16, false)
      let b2 = getMonoTime()
      while not pubHolding.load:
        if (getMonoTime() - b2).inMilliseconds > 5_000:
          failCase("publish callback not reached for 1 MiB test")
        sleep(1)
      let bigFlood = burst(20, 131_072, false)
      let bigAcc = bigFlood.lookup("accepted").get(cbor(0'u64)).uint
      let bigRef = bigFlood.lookup("refused").get(cbor(0'u64)).uint
      need(
        bigAcc > 0 and bigAcc <= 8 and bigRef >= 12 and bigAcc + bigRef == 20,
        "G337 1 MiB bound: unexpected accepted=" & $bigAcc & " refused=" & $bigRef,
      )
      let resArr = bigFlood.lookup("results").get(cborArray()).items
      var seenNotReady = 0
      for rItem in resArr:
        if rItem.uint == uint64(ord(ecNotReady)):
          inc seenNotReady
      need(seenNotReady == int(bigRef), "G337 1 MiB bound: refusals were not NOT_READY")
      pubHold.store(false)
      let w2 = getMonoTime()
      while pubCount.load < int(bigAcc) + 1:
        if (getMonoTime() - w2).inMilliseconds > 10_000:
          failCase("G337 1 MiB bound: queued big events did not drain")
        sleep(1)

      # 4. Callback refusal tracking (A.4 departure: publish returns OK on queue)
      pubReturnCode.store(int32(ord(ecNotAuthorised)))
      let refResp = burst(2, 16, false)
      need(
        refResp.lookup("accepted").get(cbor(0'u64)).uint == 2,
        "confined queue should accept",
      )
      # Wait for publisher thread to see refusals. The code stays until then: the queued events may reach the callback
      # only now.
      let w3 = getMonoTime()
      var refSeen = 0'u64
      while (getMonoTime() - w3).inMilliseconds < 5_000:
        let co = inst.call("counts", encodeCbor(cborMap()))
        if co.status.isOk:
          let cv = decodeCbor(co.response).get
          refSeen = cv.lookup("publish_refusals").get(cbor(0'u64)).uint
          if refSeen >= 2:
            need(
              cv.lookup("last_publish_refusal_code").get(cbor(0'u64)).uint ==
                uint64(ord(ecNotAuthorised)),
              "last_publish_refusal_code mismatch",
            )
            break
        sleep(5)
      need(
        refSeen >= 2, "publish_refusals did not record callback refusals: " & $refSeen
      )
      pubReturnCode.store(0)

  proc childRowDestroyOrder() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let probes = getEnv(EnvProbes).split(',')
    let lib = load(libPath, modName)
    resetPubHarness()
    pubDelayMs.store(2)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp =
      makeInitInput(cfg, sd, publishFn = conformPublishOp, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("destroy_order init failed: " & $error.code)
    var expectedDelivered = 0
    if "publish" in probes:
      let req = encodeCbor(
        cborMap(
          (cbor("count"), cbor(16'u64)),
          (cbor("payload_size"), cbor(16'u64)),
          (cbor("scoped"), cbor(false)),
        )
      )
      let o = inst.call("publish_burst", req)
      need(o.status.isOk, "publish_burst failed: " & $o.code)
      let v = decodeCbor(o.response).get
      expectedDelivered = int(v.lookup("accepted").get(cbor(0'u64)).uint)
    if "counts" in probes:
      let co = inst.call("counts", encodeCbor(cborMap()))
      need(co.status.isOk, "counts before destroy failed")
    inst.stop()
    pubDestroyed.store(true)
    need(
      pubCount.load == expectedDelivered,
      "destroy returned before queued events drained: " & $pubCount.load & "/" &
        $expectedDelivered,
    )
    sleep(50)
    need(pubAfterDestroy.load == 0, "callback arrived after destroy returned")

  proc childRowOutstanding() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let lib = load(libPath, modName)
    let api = lib.pick().valueOr:
      failCase("outstanding pick failed: " & error)
    need(not api.isNil, "outstanding row needs async_api")
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp =
      makeInitInput(cfg, sd, publishFn = conformPublishOp, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("outstanding init failed: " & $error.code)
    let holdReq = encodeCbor(
      cborMap((cbor("gate"), cbor(1'u64)), (cbor("timeout_ms"), cbor(20_000'u64)))
    )
    let fi = prepareFake(0, "hold_gate", holdReq)
    api.submit(inst.context, addr fi.inv)
    # Give handler a moment to enter gate
    sleep(30)
    # Call `_MODULE_destroy` directly while invocation is outstanding (G338)
    lib.destroy(inst.context)
    inst.context = nil
    need(fi.settledIn(5_000), "outstanding invocation did not settle at destroy")
    need(fi.exactlyOnce, "outstanding invocation not completed/released once")
    need(
      fi.status.isErr and fi.status.error.code == ecNotReady,
      "outstanding invocation at destroy got " &
        (if fi.status.isOk: "OK" else: $fi.status.error.code) & ", want NOT_READY",
    )
    clearFake(fi)

  proc childRowLanes() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let lib = load(libPath, modName)
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp =
      makeInitInput(cfg, sd, publishFn = conformPublishOp, includePublish = true)
    var inst = bypath.start(lib, inp).valueOr:
      failCase("lanes init failed: " & $error.code)

    proc laneReq(
        lane: string, gate: uint32, obsCancel: bool, holdMs: uint32
    ): seq[byte] =
      encodeCbor(
        cborMap(
          (cbor("gate"), cbor(uint64(gate))),
          (cbor("hold_ms"), cbor(uint64(holdMs))),
          (cbor("lane"), cbor(lane)),
          (cbor("observe_cancel"), cbor(obsCancel)),
        )
      )

    # 1. Basic wait-lane completion
    let o1 = inst.call("lane_job", laneReq("wait", 0, true, 10))
    need(o1.status.isOk, "basic lane_job failed: " & $o1.code)
    let v1 = decodeCbor(o1.response).get
    need(
      v1.lookup("completed").get(cbor(false)).simple == SimpleTrue,
      "lane_job did not complete",
    )

    # 2. If async API present: submit gated lane job, queue a second, cancel queued -> CANCELLED
    if not inst.api.isNil:
      let fiHold = inst.submit("lane_job", laneReq("wait", 50, true, 0))
      sleep(30)
      let fiQueued = inst.submit("lane_job", laneReq("wait", 51, true, 0))
      sleep(20)
      discard inst.cancel(fiQueued)
      let relReq = encodeCbor(cborMap((cbor("gate"), cbor(50'u64))))
      discard inst.call("release_gate", relReq)
      let oHold = inst.settle(fiHold)
      need(oHold.status.isOk, "held lane job did not complete after gate release")
      let oQueued = inst.settle(fiQueued)
      need(
        oQueued.code == ecCancelled,
        "cancelled queued lane job got " & $oQueued.code & ", want CANCELLED",
      )

    # 3. Join running lane job at destroy (G437/§3.3)
    if not inst.api.isNil:
      let fiJoin = inst.submit("lane_job", laneReq("wait", 0, true, 100))
      sleep(20)
      inst.lib.destroy(inst.context)
      inst.context = nil
      need(fiJoin.settledIn(5_000), "lane job not settled by destroy")
      clearFake(fiJoin)
    else:
      inst.stop()

  proc childRowPanics() =
    let (libPath, modName, _, cfg, stateDir) = envCfg()
    let probes = getEnv(EnvProbes).split(',')
    let panicReq = encodeCbor(cborMap((cbor("where"), cbor("handler"))))
    if "panic" in probes:
      # Rust/C++ SDK panic policy (§3.4, Q4a): host under standin so Runtime Control
      # `report_failure` is live and observed by the stage!
      let st = newStage(order = Order.runtime, caseMs = 30_000)
      let lib = load(libPath, modName)
      let c = st.consumer(lib, stateDir = stateDir, configuration = cfg)
      st.start()
      let o1 = st.call(c, "trigger_panic", panicReq)
      need(o1.code == ecModule, "panic call got " & $o1.code & ", want MODULE_ERROR")
      let o2 = st.call(c, "counts", encodeCbor(cborMap()))
      need(
        o2.code == ecModule,
        "call after panic got " & $o2.code & ", want MODULE_ERROR (failed state)",
      )
      # Wait briefly for async `report_failure` to reach standin
      let began = getMonoTime()
      var gotReports = 0
      var reason = ""
      while (getMonoTime() - began).inMilliseconds < 5_000:
        let n = st.notes()
        if n.reports.len > 0 and n.reports[0] > 0:
          gotReports = n.reports[0]
          reason = n.lastReports[0]
          break
        sleep(5)
      st.stop()
      need(
        gotReports == 1,
        "expected exactly 1 report_failure after panic, got " & $gotReports,
      )
      need(
        "trigger_panic" in reason and "SECRET" notin reason,
        "report_failure reason should be fixed text naming trigger_panic without leaking payload, got: " &
          reason,
      )
    elif "fatal" in probes:
      # Nim kit: defect aborts this child process! Parent asserts abnormal exit.
      let lib = load(libPath, modName)
      let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
      let inp = makeInitInput(cfg, sd, includePublish = true)
      var inst = bypath.start(lib, inp).valueOr:
        failCase("fatal init failed: " & $error.code)
      discard inst.call("trigger_panic", panicReq)
      inst.stop()
      # If we reach here, the kit did NOT abort!
      echo "DID_NOT_ABORT"

  # A module whose route requests are refused (Fable's conform-route-refusal
  # decision §4) -------------------------------------------------------------------------

  proc childRowRouteRefusal() =
    ## The module lives with a refused route request: every route request it
    ## makes, in `_MODULE_init` or from its own threads, is refused with the
    ## code in `EnvRefusalCode`, as the Runtime refuses one when no provider
    ## is ready [SPEC RUNTIME l.3063] or the consumer may not discover it
    ## [SPEC RUNTIME l.3060-3061]. Checks 2, 3 and 4 hold a module only once it
    ## asked for a route: one that asked for none is "not applicable", whatever
    ## its methods answered. [Fable's code review R1] Whether it asked is
    ## decided once, at the end of the first wait.
    let (libPath, modName, descPath, cfg, stateDir) = envCfg()
    let code =
      if getEnv(EnvRefusalCode) == "NOT_AUTHORISED": ecNotAuthorised else: ecNotReady
    refuseRoutesWith(code)
    # A lifecycle-only module too: its init, its requests and its destroy.
    let lc = loadLifecycleLib(libPath, modName)
    let lib = Library(
      handle: lc.handle,
      name: lc.name,
      init: lc.init,
      destroy: lc.destroy,
      callSurface: lc.callSurface,
      free: lc.free,
      dispatch: lc.dispatch,
      asyncApi: lc.asyncApi,
    )
    let sd = (if stateDir.len > 0: cstring(stateDir) else: nil)
    let inp = makeInitInput(cfg, sd, includePublish = true)
    # 1. `_MODULE_init` returns OK within its deadline: start does not wait for
    # the provider.
    var inst = bypath.start(lib, inp).valueOr:
      if routeRequestsRefused() == 0:
        failCase(
          "check 1: _MODULE_init failed with " & $error.code & " " &
            error.message.get("") & ", before any route request"
        )
      failCase(
        "check 1: _MODULE_init failed with " & $error.code & " " & error.message.get("") &
          " while its route requests were refused " & $code &
          ": a module that needs its route to finish init cannot be checked by lcn-conform"
      )
    # The module's first request: in init, or soon after from its own thread.
    let began = getMonoTime()
    while routeRequestsRefused() == 0 and
        (getMonoTime() - began).inMilliseconds < FirstAskMs:
      sleep(5)
    # [R1] Checks 2, 3 and 4 hold the module only if it asked by now: its
    # methods are then called while it is refused. One whose first request
    # comes later is "not applicable", which is never a pass.
    let asked = routeRequestsRefused() > 0
    # 2 and 3. Each declared method with a valid vector answers, passes the ABI
    # check, and is neither INVALID_PARAMS, METHOD_NOT_FOUND nor NOT_READY: a
    # module waiting for its provider says so in its response schema, with
    # LOGOS_OK [SPEC RUNTIME l.613-616].
    var called, noVector, failed: seq[string]
    var checked = 0
    template check23(cond: bool, msg: string) =
      # kept until the end: they count only if the module asked for a route
      if not cond:
        failed.add(msg)

    if hasContractSurface(lib):
      var n: csize_t = 0
      let p = lib.callSurface(addr n)
      need(not p.isNil and n > 0, "call_surface returned null or empty")
      let bytes = @(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1))
      let accepted = acceptCallSurfaceDescriptor(bytes, modName)
      need(accepted.isOk, "call_surface rejected by acceptCallSurfaceDescriptor")
      let b = accepted.get
      let vecs = buildContractVectors(modName).valueOr:
        failCase("buildContractVectors failed: " & error)
      var responses: Opt[ContractValidator]
      if descPath.len > 0:
        let (_, mb) = loadBindingFromDesc(descPath).valueOr:
          failCase("cannot read description: " & error)
        responses = Opt.some(validator(mb))
      for m in b.callSurface.methods:
        var request: Opt[seq[byte]]
        for v in vecs:
          if v.side == vsRequest and v.meth == m.bare and v.expectedCode == ecOk:
            request = Opt.some(v.cbor)
            break
        if request.isNone:
          noVector.add(m.bare)
          continue
        let o = inst.call(m.bare, request.get)
        check23(
          o.status.isOk or o.status.error.reason.len == 0,
          "check 2: " & m.bare & " failed the ABI check while refused: " &
            (if o.status.isErr: o.status.error.reason else: ""),
        )
        check23(
          o.code notin {ecInvalidParams, ecMethodNotFound, ecNotReady},
          "check 3: " & m.bare & " answered " & $o.code & " while its route requests " &
            "were refused " & $code & ": a module that waits for its provider answers " &
            "with LOGOS_OK and a response its schema declares (RUNTIME l.613-616): " &
            o.message,
        )
        if o.status.isOk and responses.isSome:
          let r = responses.get.checkResult(m.bare, o.response)
          check23(
            r.isOk,
            "check 3: " & m.bare & "'s answer is outside its response declaration: " &
              (if r.isErr: r.error.msg else: ""),
          )
          inc checked
        called.add(m.bare)
    # 4. `_MODULE_destroy` returns within its bound while the module waits to ask
    # again: its wait is woken, not slept out. A module that had not asked
    # keeps the row's own deadline.
    if asked:
      echo "check 4: _MODULE_destroy within " & $RefusalDestroyMs & " ms"
      inst.deadlineMs = RefusalDestroyMs
    inst.stop()
    # 5. Nothing inside the binding once `_MODULE_destroy` returned, and no
    # request after it within `LateAskMs` (`routerefusal` ends the process at
    # one).
    markDestroyed()
    need(
      callsInside() == 0,
      "check 5: " & $callsInside() & " Runtime Control call(s) still inside the " &
        "binding when _MODULE_destroy returned: the module must join its threads first",
    )
    # [Fable's code review C2] Not watched when it made no request at all.
    let quiet = routeRequestsRefused() == 0
    if not quiet:
      sleep(LateAskMs)
    let refused = routeRequestsRefused()
    if not asked:
      echo NoRouteMarker & "no route request within " & $FirstAskMs &
        " ms of _MODULE_init" & (
        if refused > 0:
          "; " & $refused & " came later, so checks 2, 3 and 4 do not hold it"
        else: ""
      )
      return
    # [Planning, 2026-12-11] Never silent: a method with no valid vector is
    # named, and is not counted as passed.
    echo "refused " & $refused & " route request(s) with " & $code &
      "; checks 2 and 3 on " & $called.len & " of " & $(called.len + noVector.len) &
      " declared method(s), those with a valid vector" & (
      if called.len > 0: " (" & $checked & " answer(s) checked against the description)"
      else: ""
    ) & (
      if noVector.len > 0:
        "; not checked, for want of a valid vector, and not counted as passed: " &
          noVector.join(", ")
      else: ""
    ) & "; no request in the " & $LateAskMs &
      " ms after _MODULE_destroy (a later one is not seen)"
    echo MethodsMarker & $called.len & "/" & $(called.len + noVector.len)
    if failed.len > 0:
      # [C1] Every failed check, on the one line.
      failCase(failed.join("; "))

  proc sayRefused() =
    ## A row child's last line: what `routerefusal` refused in it.
    echo RefusedMarker & $routeRequestsRefused()

  # Consumer child cases (SDK-2a standin across all 5 orders + G339 delivery bound) -----

  proc watchProbe(
      st: ptr Stage,
      c: ConsumerId,
      op: uint32,
      route = 0'u32,
      slot = 0'u32,
      channel = 0'u32,
      value = 0'u64,
  ): tuple[code: uint32, value: uint64, note: string] =
    let req = encodeCbor(
      cborMap(
        (cbor("channel"), cbor(uint64(channel))),
        (cbor("op"), cbor(uint64(op))),
        (cbor("route"), cbor(uint64(route))),
        (cbor("slot"), cbor(uint64(slot))),
        (cbor("value"), cbor(value)),
      )
    )
    let o = st.call(c, "probe", req)
    need(
      o.status.isOk, "watch probe op=" & $op & " failed: " & $o.code & " " & o.message
    )
    let v = decodeCbor(o.response).valueOr:
      failCase("watch probe invalid CBOR")
    (
      uint32(v.lookup("code").get(cbor(0'u64)).uint),
      v.lookup("value").get(cbor(0'u64)).uint,
      v.lookup("note").get(cbor("")).text,
    )

  proc childConsumerStandard() =
    let consLibPath = getEnv(EnvLib)
    let consMod = getEnv(EnvModule)
    let provLibPath = getEnv(EnvProvLib)
    let provMod = getEnv(EnvProvMod)
    let ord = orderFromEnv()
    let dir =
      scratchBase() / ("lcn_conform_cons_" & $getCurrentProcessId() & "_" & $ord)
    try:
      createDir(dir)
    except CatchableError as e:
      failCase("createDir: " & e.msg)
    defer:
      try:
        removeDir(dir)
      except CatchableError:
        discard
    let st = newStage(order = ord, caseMs = 60_000)
    let p = st.provider(load(provLibPath, provMod))
    let (root, schema) = st.contract(p)
    try:
      writeFile(dir / "watch.cmd", toHex(root) & "\n" & toHex(schema) & "\n")
    except IOError as e:
      failCase("write watch.cmd: " & e.msg)
    let c = st.consumer(load(consLibPath, consMod), stateDir = dir)
    st.start()
    # 1. Sync call
    let syncRes = watchProbe(st, c, 2, channel = 4)
    need(
      syncRes.code == 0 and syncRes.value == 40 and syncRes.note == "ch4",
      "sync call mismatch",
    )
    # 2. Async prepared call -> wait -> release
    let prep = watchProbe(st, c, 3, channel = 5)
    need(prep.code == 0, "prepare call failed")
    let slot = uint32(prep.value)
    var doneCode = 255'u32
    var doneLabel = ""
    let b1 = getMonoTime()
    while (getMonoTime() - b1).inMilliseconds < 10_000:
      let s14 = watchProbe(st, c, 14, slot = slot)
      if s14.code != 255:
        doneCode = s14.code
        doneLabel = s14.note
        break
      sleep(2)
    need(
      doneCode == 0 and doneLabel == "ch5", "async prepared call mismatch: " & $doneCode
    )
    need(watchProbe(st, c, 5, slot = slot).code == 0, "release call failed")
    # 3. Cancel before submit
    let preCan = watchProbe(st, c, 16, channel = 6)
    need(preCan.code == 0, "cancel-before-submit failed")
    let slot2 = uint32(preCan.value)
    let b2 = getMonoTime()
    var done2 = 255'u32
    while (getMonoTime() - b2).inMilliseconds < 10_000:
      let s14 = watchProbe(st, c, 14, slot = slot2)
      if s14.code != 255:
        done2 = s14.code
        break
      sleep(2)
    need(done2 == uint32(ord(ecCancelled)), "cancel-before-submit got " & $done2)
    need(watchProbe(st, c, 5, slot = slot2).code == 0, "release cancelled call failed")
    # 4. Subscribe & publish event
    let sub = watchProbe(st, c, 6)
    need(sub.code == 0, "subscribe failed")
    let evBytes = encodeCbor(cborMap((cbor("value"), cbor(777'u64))))
    need(st.publish(p, "meter.changed_event", evBytes) == ecOk, "publish failed")
    let b3 = getMonoTime()
    var heard = false
    while (getMonoTime() - b3).inMilliseconds < 5_000:
      let s13 = watchProbe(st, c, 13)
      if s13.value == 777:
        heard = true
        break
      sleep(2)
    need(heard, "subscribed event 777 not heard")
    # 5. Renew route & report_failure
    need(watchProbe(st, c, 11).code == 0, "renew route failed")
    need(watchProbe(st, c, 12, value = 42).code == 0, "report_failure failed")
    let notes = st.notes()
    need(
      notes.reports.len > 0 and notes.reports[0] == 1,
      "standin did not record report_failure",
    )
    st.stop()

  proc childConsumerDeliveryBound() =
    ## G339: default 1024 delivery bound (not a lowered bound).
    let consLibPath = getEnv(EnvLib)
    let consMod = getEnv(EnvModule)
    let provLibPath = getEnv(EnvProvLib)
    let provMod = getEnv(EnvProvMod)
    let dir = scratchBase() / ("lcn_conform_g339_" & $getCurrentProcessId())
    try:
      createDir(dir)
    except CatchableError as e:
      failCase("createDir: " & e.msg)
    defer:
      try:
        removeDir(dir)
      except CatchableError:
        discard
    # Raise standin's own Runtime queue limit slightly above 1025 so we specifically
    # exercise the consumer module's 1024 delivery bound (or Runtime's 1024 bound).
    var lim = runtimeLimits()
    lim.eventQueue = 2048
    let st = newStage(order = Order.runtime, limits = lim, caseMs = 60_000)
    let p = st.provider(load(provLibPath, provMod))
    let (root, schema) = st.contract(p)
    try:
      writeFile(dir / "watch.cmd", toHex(root) & "\n" & toHex(schema) & "\n")
    except IOError as e:
      failCase("write watch.cmd: " & e.msg)
    let c = st.consumer(load(consLibPath, consMod), stateDir = dir)
    st.start()
    need(watchProbe(st, c, 6).code == 0, "subscribe failed")
    need(watchProbe(st, c, 8).code == 0, "hold gate failed")
    # Deliver 1st event to enter gate, then 1025 more events
    for i in 1'u64 .. 1026'u64:
      let evBytes = encodeCbor(cborMap((cbor("value"), cbor(i))))
      discard st.publish(p, "meter.changed_event", evBytes)
    need(watchProbe(st, c, 9).code == 0, "release gate failed")
    let began = getMonoTime()
    var sawEnd = false
    var lastNote = ""
    while (getMonoTime() - began).inMilliseconds < 15_000:
      let s13 = watchProbe(st, c, 13)
      lastNote = s13.note
      if ("subends " & $ord(ecModule) & ":") in lastNote:
        sawEnd = true
        break
      sleep(5)
    st.stop()
    need(
      sawEnd,
      "G339 delivery bound did not end subscription MODULE_ERROR; note=" & lastNote,
    )

  # Route leases (docs/ROUTE-LEASE.md) -----------------------------------------------------
  #
  # A consumer that implements the `watch` probe's lease operations, each at the
  # time `value` (Unix ms; the case passes the stage clock, so the lease's clock
  # and the stage's agree, R3, R10):
  #
  # - 40 opens a lease on the provider's contract (one route); `value` answers
  #   its `expires_at` (0: none), `note` its route id.
  # - 41 reads `channel` through the lease, retrying as R7 allows, with a
  #   deadline of `slot` ms (0: none); `value` is the reading, `note` the
  #   lease's route id after the call.
  # - 42 is `renew_if_due`; `value` the `expires_at` after it, `note` the route.
  # - 43 subscribes to `meter.changed_event` through the lease, carried to
  #   each new handle when `route` is 1: by the lease, through the SDK's typed
  #   client made from it, or by the replacement hook (R6); events count into
  #   `13`'s note and value as `6`'s do.
  # - 44 answers `replaced=N reopens=N attempts=N` (handles replaced, of those
  #   the re-opens, and how many times 41's last call ran), `value` the
  #   lease's `expires_at`.
  # - 45 calls `renew_route` on the lease's current route id directly; `value`
  #   answers the renewed route's `expires_at`.
  # - 46 reads `channel` as 41 does, through the SDK's typed client made from
  #   the lease (R9), without a deadline.
  #
  # A confined consumer (`--lease-confined`) runs its probe on its module
  # thread, where nothing blocks (R8). There 40 answers once the lease's
  # asynchronous form gave a handle, 41 reads through the SDK's typed client
  # made from the lease in its non-blocking form, 44 is as above, and:
  #
  # - 47 asks the lease's plain form once for a handle with `slot` ms left (0:
  #   no deadline), without waiting: `code` 0 and `note` its route id, or the
  #   refusal (NOT_READY while a renewal or a re-open runs in the background).

  proc leaseStat(note, key: string): int =
    ## `key=N` in 44's note.
    for part in note.splitWhitespace():
      if part.startsWith(key & "="):
        try:
          return parseInt(part[key.len + 1 .. ^1])
        except ValueError:
          failCase("lease stats: " & note)
    failCase("lease stats without " & key & ": " & note)

  proc waitStat(st: ptr Stage, c: ConsumerId, key: string, n: int, what: string) =
    ## 44's `key` reaches `n` within 5 s: a background renewal or open (R8).
    let began = getMonoTime()
    while (getMonoTime() - began).inMilliseconds < 5_000:
      if leaseStat(watchProbe(st, c, 44).note, key) >= n:
        return
      sleep(2)
    failCase(
      what & ": " & key & " did not reach " & $n & ": " & watchProbe(st, c, 44).note
    )

  proc waitReported(st: ptr Stage, route, what: string) =
    ## The ends of route `route`'s handles reached the consumer within 5 s.
    let began = getMonoTime()
    while (getMonoTime() - began).inMilliseconds < 5_000:
      if st.endsReported(route):
        return
      sleep(2)
    failCase(what & ": the handles' ends were not reported")

  proc waitHeard(st: ptr Stage, c: ConsumerId, value: uint64, what: string) =
    let began = getMonoTime()
    while (getMonoTime() - began).inMilliseconds < 5_000:
      if watchProbe(st, c, 13).value == value:
        return
      sleep(2)
    failCase(what & ": event " & $value & " not heard")

  proc childConsumerLease() =
    ## One row of `LeaseRows`, under the order the parent named.
    let row = getEnv(EnvLeaseRow)
    let consLibPath = getEnv(EnvLib)
    let consMod = getEnv(EnvModule)
    let provLibPath = getEnv(EnvProvLib)
    let provMod = getEnv(EnvProvMod)
    let ord = orderFromEnv()
    let dir =
      scratchBase() / ("lcn_conform_lease_" & $getCurrentProcessId() & "_" & row)
    try:
      createDir(dir)
    except CatchableError as e:
      failCase("createDir: " & e.msg)
    defer:
      try:
        removeDir(dir)
      except CatchableError:
        discard
    let st = newStage(order = ord, caseMs = 60_000)
    st.script.routeValidityMs = LeaseValidityMs
    let p = st.provider(load(provLibPath, provMod))
    let (root, schema) = st.contract(p)
    try:
      writeFile(dir / "watch.cmd", toHex(root) & "\n" & toHex(schema) & "\nnoopen\n")
    except IOError as e:
      failCase("write watch.cmd: " & e.msg)
    let c = st.consumer(load(consLibPath, consMod), stateDir = dir)
    st.start()
    const
      V = LeaseValidityMs
      notAuthorised = uint32(ord(ecNotAuthorised))
    let t0 = st.clock
    let opened = watchProbe(st, c, 40, value = uint64(t0))
    need(opened.code == 0, row & ": the lease did not open: " & $opened.code)
    need(
      opened.value == uint64(t0 + V),
      row & ": expires_at " & $opened.value & ", not the clock plus the validity",
    )
    let rid = opened.note
    # Less than a tenth of the validity left: due (R2).
    let due = t0 + V - V div 10 + 1
    case row
    of "renew":
      # R2, R5, R10: renewed ahead of expiry onto a new handle; the old one keeps
      # its old end, and the route stays ready past it.
      let r1 = watchProbe(st, c, 41, channel = 4, value = uint64(t0))
      need(r1.code == 0 and r1.value == 40 and r1.note == rid, "renew: first read")
      need(
        leaseStat(watchProbe(st, c, 44).note, "replaced") == 0, "renew: early renewal"
      )
      st.setClock(due)
      let r2 = watchProbe(st, c, 41, channel = 5, value = uint64(due))
      need(r2.code == 0 and r2.value == 50, "renew: read when due: " & $r2.code)
      need(r2.note == rid, "renew: the route was re-opened, not renewed")
      let s2 = watchProbe(st, c, 44)
      need(
        leaseStat(s2.note, "replaced") == 1 and leaseStat(s2.note, "reopens") == 0,
        "renew: not one renewal: " & s2.note,
      )
      need(s2.value == uint64(due + V), "renew: expires_at after it " & $s2.value)
      st.setClock(t0 + V)
      need(st.routeKind(rid) == rkReady, "renew: the renewed route ended")
      let ends = st.handleEnds(rid)
      need(
        ends == @[ecNotAuthorised, ecOk],
        "renew: the handles' ends at the old expiry: " & $ends,
      )
      let r3 = watchProbe(st, c, 41, channel = 6, value = uint64(t0 + V))
      need(
        r3.code == 0 and r3.value == 60 and r3.note == rid,
        "renew: read past the old end",
      )
      let s3 = watchProbe(st, c, 44)
      need(
        leaseStat(s3.note, "replaced") == 1 and leaseStat(s3.note, "attempts") == 1,
        "renew: past the old end: " & s3.note,
      )
      # R2: a deadline longer than what is left renews first.
      let left = due + V - (t0 + V)
      let r4 = watchProbe(
        st, c, 41, channel = 7, slot = uint32(left + 1000), value = uint64(t0 + V)
      )
      need(r4.code == 0 and r4.value == 70, "renew: read with a deadline")
      need(
        leaseStat(watchProbe(st, c, 44).note, "replaced") == 2,
        "renew: a deadline past the end did not renew",
      )
    of "subscription":
      # R6: the subscription is carried to the new handle before the old
      # handle's session ends.
      need(
        watchProbe(st, c, 43, route = 1, value = uint64(t0)).code == 0,
        "subscription: subscribe",
      )
      need(
        st.publish(
          p, "meter.changed_event", encodeCbor(cborMap((cbor("value"), cbor(1'u64))))
        ) == ecOk,
        "publish 1",
      )
      waitHeard(st, c, 1, "subscription: before the renewal")
      st.setClock(due)
      let r = watchProbe(st, c, 42, value = uint64(due))
      need(
        r.code == 0 and r.value == uint64(due + V),
        "subscription: renew_if_due: " & $r.code,
      )
      need(
        leaseStat(watchProbe(st, c, 44).note, "replaced") == 1,
        "subscription: no renewal",
      )
      st.setClock(t0 + V)
      need(
        st.handleEnds(rid) == @[ecNotAuthorised, ecOk],
        "subscription: the old handle's end",
      )
      need(
        st.publish(
          p, "meter.changed_event", encodeCbor(cborMap((cbor("value"), cbor(2'u64))))
        ) == ecOk,
        "publish 2",
      )
      waitHeard(st, c, 2, "subscription: after the old handle ended")
    of "reopen":
      # R4: past the route's end a use re-opens, once, with a new route.
      need(
        watchProbe(st, c, 41, channel = 4, value = uint64(t0)).code == 0,
        "reopen: first read",
      )
      st.setClock(t0 + 2 * V)
      need(st.routeKind(rid) == rkRevoked, "reopen: the route did not expire")
      # Through the typed client on the lease (R9), which asks the lease at each call.
      let r = watchProbe(st, c, 46, channel = 4, value = uint64(t0 + 2 * V))
      need(r.code == 0 and r.value == 40, "reopen: read after the end: " & $r.code)
      need(r.note.len > 0 and r.note != rid, "reopen: the route id did not change")
      let s = watchProbe(st, c, 44)
      need(leaseStat(s.note, "reopens") == 1, "reopen: " & s.note)
      need(
        s.value == uint64(t0 + 3 * V), "reopen: the new route's expires_at " & $s.value
      )
    of "late_renewal":
      # R10: a renewal in time extends; one at or after the end is refused.
      st.advanceClock(1_000)
      let r1 = watchProbe(st, c, 45)
      need(
        r1.code == 0 and r1.value == uint64(t0 + 1_000 + V),
        "late_renewal: a renewal in time: " & $r1.code & " " & $r1.value,
      )
      st.setClock(t0 + 1_000 + V)
      need(st.routeKind(rid) == rkRevoked, "late_renewal: the route did not expire")
      let r2 = watchProbe(st, c, 45)
      need(
        r2.code == notAuthorised, "late_renewal: a late renewal answered " & $r2.code
      )
    of "retry":
      # R7, run under `endWithin`: the refused call's end report comes with its
      # next operation, so the lease learns the end only from the refusal.
      let m = watchProbe(st, c, 41, channel = 13, value = uint64(t0))
      need(m.code == uint32(ord(ecModule)), "retry: channel 13 answered " & $m.code)
      need(
        leaseStat(watchProbe(st, c, 44).note, "attempts") == 1,
        "retry: MODULE_ERROR was retried",
      )
      st.setClock(t0 + V)
      # The lease's own clock is still t0: nothing is due, and the handle refuses.
      let r = watchProbe(st, c, 41, channel = 20, value = uint64(t0))
      need(r.code == 0, "retry: NOT_AUTHORISED was not retried: " & $r.code)
      need(r.value == 2, "retry: the meter ran " & $r.value & " reads, not 2")
      need(r.note != rid, "retry: the retry was not on a new route")
      let s = watchProbe(st, c, 44)
      need(
        leaseStat(s.note, "attempts") == 2 and leaseStat(s.note, "reopens") == 1,
        "retry: " & s.note,
      )
      withStage:
        st.script.endAt = epWhileAdmitted
        st.script.endReason = CErrorCode(ord(ecNotAuthorised))
      let t = watchProbe(st, c, 41, channel = 4, value = uint64(t0 + V))
      need(
        t.code == uint32(ord(ecTransport)),
        "retry: an end while admitted answered " & $t.code,
      )
      need(
        leaseStat(watchProbe(st, c, 44).note, "attempts") == 1,
        "retry: TRANSPORT_ERROR was retried",
      )
    of "no_extension":
      # R2, R10: a renewal need not extend `expires_at`, which is the
      # authority's `valid_until`. A use renews once at most and goes on with
      # the handle it got; it never renews in a loop for a handle that fits.
      withStage:
        st.script.authorityUntilMs = t0 + V
      st.advanceClock(1_000)
      let r0 = watchProbe(st, c, 45)
      need(
        r0.code == 0 and r0.value == uint64(t0 + V),
        "no_extension: a renewal moved expires_at: " & $r0.code & " " & $r0.value,
      )
      st.setClock(due)
      let r1 = watchProbe(st, c, 41, channel = 5, value = uint64(due))
      need(
        r1.code == 0 and r1.value == 50 and r1.note == rid,
        "no_extension: read when due: " & $r1.code,
      )
      let s1 = watchProbe(st, c, 44)
      need(
        leaseStat(s1.note, "replaced") == 1 and leaseStat(s1.note, "attempts") == 1,
        "no_extension: when due: " & s1.note,
      )
      need(s1.value == uint64(t0 + V), "no_extension: expires_at " & $s1.value)
      # A deadline past the authority's end can never be met: each use renews
      # once (R8), and the blocking form goes on with the new handle (R2).
      for i in 1 .. 2:
        let r =
          watchProbe(st, c, 41, channel = 7, slot = uint32(V), value = uint64(due))
        need(
          r.code == 0 and r.value == 70,
          "no_extension: read with a deadline past the end: " & $r.code,
        )
        let s = watchProbe(st, c, 44)
        need(
          leaseStat(s.note, "replaced") <= 1 + i and leaseStat(s.note, "attempts") == 1,
          "no_extension: more than one renewal for a use: " & s.note,
        )
      # At the authority's end nothing can be had: the use fails once.
      st.setClock(t0 + V)
      let r3 = watchProbe(st, c, 41, channel = 4, value = uint64(t0 + V))
      need(
        r3.code == notAuthorised,
        "no_extension: a use past the authority's end answered " & $r3.code,
      )
    of "transport_end":
      # R4: a handle's end is not the route's. After the handle ends with
      # TRANSPORT_ERROR while its route stays ready, the next use renews the
      # route onto a new handle, and opens no new route.
      let r1 = watchProbe(st, c, 41, channel = 4, value = uint64(t0))
      need(r1.code == 0 and r1.value == 40, "transport_end: first read")
      st.endHandles(rid, ecTransport)
      need(st.routeKind(rid) == rkReady, "transport_end: the route ended")
      waitReported(st, rid, "transport_end")
      let r2 = watchProbe(st, c, 41, channel = 5, value = uint64(t0))
      need(
        r2.code == 0 and r2.value == 50,
        "transport_end: read after the handle's end: " & $r2.code,
      )
      need(r2.note == rid, "transport_end: a new route was opened, not renewed")
      let s = watchProbe(st, c, 44)
      need(
        leaseStat(s.note, "replaced") == 1 and leaseStat(s.note, "reopens") == 0,
        "transport_end: " & s.note,
      )
    of "confined":
      # R8: on the module's thread nothing blocks. Renewal and re-open run in
      # the background, and the plain form never hands out a handle with less
      # than the caller's deadline left.
      let a = watchProbe(st, c, 47, value = uint64(t0))
      need(a.code == 0 and a.note == rid, "confined: the plain form: " & $a.code)
      st.setClock(due)
      # Due, without a deadline: the handle still has time left, and a renewal
      # starts in the background.
      let b = watchProbe(st, c, 47, value = uint64(due))
      need(b.code == 0 and b.note == rid, "confined: when due: " & $b.code)
      waitStat(st, c, "replaced", 1, "confined: the renewal")
      let s1 = watchProbe(st, c, 44)
      need(
        leaseStat(s1.note, "reopens") == 0 and s1.value == uint64(due + V),
        "confined: after the renewal: " & s1.note & " " & $s1.value,
      )
      # A deadline longer than what is left: refused until a renewal gives a
      # handle that has it.
      let due2 = due + V - V div 10 + 1
      st.setClock(due2)
      let wide = uint32(due + V - due2 + 1_000)
      let c1 = watchProbe(st, c, 47, slot = wide, value = uint64(due2))
      need(
        c1.code == uint32(ord(ecNotReady)),
        "confined: a handle without the deadline left: " & $c1.code,
      )
      waitStat(st, c, "replaced", 2, "confined: the renewal for a deadline")
      let c2 = watchProbe(st, c, 47, slot = wide, value = uint64(due2))
      need(c2.code == 0 and c2.note == rid, "confined: after it: " & $c2.code)
      # Past the route's end: re-opened in the background, with a new route.
      let gone = due2 + 2 * V
      st.setClock(gone)
      need(st.routeKind(rid) == rkRevoked, "confined: the route did not expire")
      waitReported(st, rid, "confined")
      var d = watchProbe(st, c, 47, value = uint64(gone))
      let began = getMonoTime()
      while d.code != 0 and (getMonoTime() - began).inMilliseconds < 5_000:
        need(
          d.code == uint32(ord(ecNotReady)), "confined: during the re-open: " & $d.code
        )
        sleep(2)
        d = watchProbe(st, c, 47, value = uint64(gone))
      need(d.code == 0, "confined: no handle after the re-open: " & $d.code)
      need(d.note.len > 0 and d.note != rid, "confined: the route id did not change")
      need(
        leaseStat(watchProbe(st, c, 44).note, "reopens") == 1,
        "confined: not one re-open",
      )
      # Calls go through the typed client on the module's thread.
      let r = watchProbe(st, c, 41, channel = 4, value = uint64(gone))
      need(
        r.code == 0 and r.value == 40 and r.note == d.note, "confined: read: " & $r.code
      )
    else:
      failCase("unknown lease row " & row)
    st.stop()

  proc childCoload(reverseOrder: bool) =
    let preload = getEnv(EnvPreload)
    if preload.len > 0:
      let hPre = cast[LibHandle](dlopen(cstring(preload), LoadFlags))
      need(hPre != nil, "dlopen preload failed: " & preload)
    let (p1, m1, p2, m2) =
      if reverseOrder:
        (getEnv(EnvLib2), getEnv(EnvMod2), getEnv(EnvLib), getEnv(EnvModule))
      else:
        (getEnv(EnvLib), getEnv(EnvModule), getEnv(EnvLib2), getEnv(EnvMod2))
    let lc1 = loadLifecycleLib(p1, m1)
    let lc2 = loadLifecycleLib(p2, m2)
    need($lc1.name() == m1, "coload first name mismatch")
    need($lc2.name() == m2, "coload second name mismatch")
    var inp = kitruntime.input(publish = true)
    var ctx1, ctx2: ptr LogosModuleContext = nil
    need(lc1.init(addr inp, addr ctx1).code == CErrorCode(0), "coload init 1 failed")
    need(lc2.init(addr inp, addr ctx2).code == CErrorCode(0), "coload init 2 failed")
    lc2.destroy(ctx2)
    lc1.destroy(ctx1)

  proc dispatchChildIfSet*() =
    ## Call at startup of `lcn-conform` before CLI parsing to run child cases.
    let c = caseName()
    if c.len == 0:
      return
    childCase("probe_caps"):
      childProbeCaps()
    childCase("row_exports"):
      childRowExports()
      sayRefused()
    childCase("row_call_surface"):
      childRowCallSurface()
      sayRefused()
    childCase("row_init"):
      childRowInit()
      sayRefused()
    childCase("row_dispatch"):
      childRowDispatch()
      sayRefused()
    childCase("row_diagnostics"):
      childRowDiagnostics()
      sayRefused()
    childCase("row_typed"):
      childRowTyped()
      sayRefused()
    childCase("row_async_provider"):
      childRowAsyncProvider()
      sayRefused()
    childCase("row_publish"):
      childRowPublish()
      sayRefused()
    childCase("row_destroy_order"):
      childRowDestroyOrder()
      sayRefused()
    childCase("row_outstanding"):
      childRowOutstanding()
      sayRefused()
    childCase("row_lanes"):
      childRowLanes()
      sayRefused()
    childCase("row_panics"):
      childRowPanics()
      sayRefused()
    childCase("row_route_refusal"):
      childRowRouteRefusal()
      sayRefused()
    standinCase("consumer_standard"):
      childConsumerStandard()
    standinCase("consumer_delivery_bound"):
      childConsumerDeliveryBound()
    standinCase("consumer_lease"):
      childConsumerLease()
    childCase("coload_ab"):
      childCoload(false)
    childCase("coload_ba"):
      childCoload(true)
    failCase("unknown lcn-conform child case: " & c)

  # Parent orchestration ----------------------------------------------------------------

  proc takeRefused(output: string): (string, int) =
    ## A row child's output without its `RefusedMarker` line, and the count.
    var lines: seq[string]
    var n = 0
    for line in output.splitLines():
      if line.startsWith(RefusedMarker):
        try:
          n = parseInt(line[RefusedMarker.len .. ^1])
        except ValueError:
          discard
      else:
        lines.add(line)
    (lines.join("\n"), n)

  func refusedTotal*(rows: openArray[RowResult]): int =
    ## [Fable's conform-route-refusal decision B6] The route requests
    ## `routerefusal` refused in all the rows.
    for r in rows:
      result += r.refused

  func uncheckedMethods*(rows: openArray[RowResult]): int =
    ## The declared methods `route_refusal` had no valid vector for (the most
    ## any of its runs named).
    for r in rows:
      result = max(result, r.unchecked)

  proc wantRow(cfg: CheckConfig, row: string): bool =
    if cfg.onlyRows.len > 0 and row notin cfg.onlyRows:
      return false
    if row in cfg.skipRows:
      return false
    true

  proc routeRefusalRows(
      cfg: CheckConfig, baseEnv: seq[(string, string)], deadline: int
  ): seq[RowResult] =
    ## [Fable's conform-route-refusal decision §4] For every module, once with
    ## each code in `RefusalCodes`. A module that asked for no route is "not
    ## applicable", which is not a pass; one that asked, with methods left
    ## unchecked for want of a valid vector, is PARTIAL (R2).
    var quietFirst = "" # [C2] the first run's row, if it saw no request at all
    for label in RefusalCodes:
      let name = "route_refusal[" & label & "]"
      if not wantRow(cfg, "route_refusal"):
        result.add(RowResult(row: name, status: rsSkip, detail: "filtered"))
        continue
      if quietFirst.len > 0:
        # [C2] The code reaches a module only in an answer to a request, so
        # a module that made none runs the same with every code.
        result.add(
          RowResult(
            row: name,
            status: rsSkip,
            detail:
              "not applicable: as " & quietFirst &
              ", which saw no route request at all; not run again",
          )
        )
        continue
      var e = baseEnv
      e.add((EnvRefusalCode, label))
      var r = runChild("row_route_refusal", e, deadline)
      let (output, refused) = takeRefused(r.output)
      var counts = (counted: false, called: 0, declared: 0)
      var noRoute = Opt.none(string)
      var kept: seq[string]
      for line in output.splitLines():
        if line.startsWith(MethodsMarker):
          counts = methodsCount(line[MethodsMarker.len .. ^1])
        elif line.startsWith(NoRouteMarker):
          noRoute = Opt.some(line[NoRouteMarker.len .. ^1])
        else:
          kept.add(line)
      r.output = kept.join("\n")
      let status = refusalStatus(
        asked = noRoute.isNone,
        called = counts.called,
        declared = counts.declared,
        failures = (if r.passed: 0 else: 1),
        counted = counts.counted,
      )
      let detail =
        case status
        of rsFail:
          if r.passed:
            # [Fable's round review N2] no count is not 0 of 0
            "the row's child asked for a route but printed no valid count of " &
              "the methods checks 2 and 3 called (" & MethodsMarker &
              "called/declared): " & r.output.strip
          else:
            r.describe
        of rsSkip:
          "not applicable: " & noRoute.get("")
        of rsPass, rsPartial:
          r.output.strip
      if status == rsSkip and refused == 0:
        quietFirst = name
      result.add(
        RowResult(
          row: name,
          status: status,
          detail: detail,
          refused: refused,
          # only a module that asked had its methods checked
          unchecked: counts.declared - counts.called,
        )
      )

  proc runCheckSuite*(cfg: CheckConfig): seq[RowResult] =
    let deadline = (if cfg.deadlineMs > 0: cfg.deadlineMs else: 120_000)
    var baseEnv = @[
      (EnvLib, cfg.libPath),
      (EnvModule, cfg.moduleName),
      (EnvDesc, cfg.descPath),
      (EnvConfig, cfg.configHex),
      (EnvStateDir, cfg.stateDir),
    ]
    # 1. Probe capabilities & surface metadata in a child
    let capRun = runChild("probe_caps", baseEnv, deadline)
    if not capRun.passed:
      return @[RowResult(row: "probe_caps", status: rsFail, detail: capRun.describe)]
    var
      hasContract = false
      hasAsync = false
      hasEvents = false
      caps = ProbeCaps()
    for line in capRun.output.splitLines():
      if line.startsWith("HAS_CONTRACT="):
        hasContract = line.endsWith("=1")
      elif line.startsWith("ASYNC="):
        hasAsync = line.endsWith("=1")
      elif line.startsWith("HAS_EVENTS="):
        hasEvents = line.endsWith("=1")
      elif line.startsWith("HAS_PROBE="):
        caps.hasProbe = line.endsWith("=1")
      elif line.startsWith("MODE="):
        caps.mode = line[5 .. ^1]
      elif line.startsWith("PROBES="):
        let p = line[7 .. ^1]
        if p.len > 0:
          caps.probes = p.split(',')
      elif line.startsWith("PROBE_ASYNC="):
        caps.asyncApi = line.endsWith("=1")
    baseEnv.add((EnvHasAsync, if hasAsync: "1" else: "0"))
    baseEnv.add((EnvHasEvents, if hasEvents: "1" else: "0"))
    baseEnv.add((EnvOneInstance, if cfg.oneInstance: "1" else: "0"))
    baseEnv.add((EnvMode, caps.mode))
    baseEnv.add((EnvProbes, caps.probes.join(",")))

    template runRow(name, childId: string, applicable: bool, skipWhy: string) =
      if not wantRow(cfg, name):
        result.add(RowResult(row: name, status: rsSkip, detail: "filtered"))
      elif not applicable:
        result.add(RowResult(row: name, status: rsSkip, detail: skipWhy))
      else:
        var r = runChild(childId, baseEnv, deadline)
        let (output, refused) = takeRefused(r.output)
        r.output = output
        if r.passed:
          result.add(
            RowResult(
              row: name, status: rsPass, detail: r.output.strip, refused: refused
            )
          )
        else:
          result.add(
            RowResult(row: name, status: rsFail, detail: r.describe, refused: refused)
          )

    runRow("exports", "row_exports", true, "")
    runRow("call_surface", "row_call_surface", true, "")
    runRow("init", "row_init", true, "")
    runRow("dispatch", "row_dispatch", hasContract, "lifecycle-only module")
    runRow("diagnostics", "row_diagnostics", hasContract, "lifecycle-only module")
    runRow(
      "typed",
      "row_typed",
      hasContract and hasTypedSuite(cfg.moduleName),
      "no typed C harness for " & cfg.moduleName,
    )
    runRow("async_provider", "row_async_provider", hasAsync, "no _MODULE_async_api")
    runRow(
      "publish",
      "row_publish",
      caps.hasProbe and ("publish" in caps.probes),
      "no publish probe",
    )
    runRow(
      "destroy_order",
      "row_destroy_order",
      caps.hasProbe and (("publish" in caps.probes) or ("counts" in caps.probes)),
      "no publish/counts probe",
    )
    runRow(
      "outstanding_invocations",
      "row_outstanding",
      caps.hasProbe and ("gate" in caps.probes) and hasAsync,
      "needs gate probe + async_api",
    )
    runRow(
      "lanes",
      "row_lanes",
      caps.hasProbe and ("lane" in caps.probes),
      "no lane probe (SDK-only)",
    )
    # Panics row: SDK expects clean child PASS; Nim kit ("fatal" only) expects abnormal exit!
    if not wantRow(cfg, "panics"):
      result.add(RowResult(row: "panics", status: rsSkip, detail: "filtered"))
    elif not caps.hasProbe or
        (("panic" notin caps.probes) and ("fatal" notin caps.probes)):
      result.add(
        RowResult(row: "panics", status: rsSkip, detail: "no panic/fatal probe")
      )
    else:
      var r = runChild("row_panics", baseEnv, deadline)
      r.output = takeRefused(r.output)[0]
      if "panic" in caps.probes:
        if r.passed:
          result.add(
            RowResult(
              row: "panics", status: rsPass, detail: "SDK panic policy + report_failure"
            )
          )
        else:
          result.add(RowResult(row: "panics", status: rsFail, detail: r.describe))
      else:
        # Nim kit fatal abort: child MUST die abnormally and not print DID_NOT_ABORT
        if (not r.passed) and (not r.timedOut) and ("DID_NOT_ABORT" notin r.output):
          result.add(
            RowResult(
              row: "panics",
              status: rsPass,
              detail:
                "Nim kit child aborted as expected (signal=" & $r.signal & " status=" &
                $r.status & ")",
            )
          )
        else:
          result.add(
            RowResult(
              row: "panics",
              status: rsFail,
              detail: "expected child abort, got: " & r.describe,
            )
          )
    result.add(routeRefusalRows(cfg, baseEnv, deadline))

  proc runConsumerSuite*(
      consLib, consMod, provLib, provMod: string,
      orders: set[Order],
      checkDeliveryBound: bool,
      deadlineMs = 180_000,
      checkLease = false,
      leaseConfined = false,
  ): seq[RowResult] =
    ## With `leaseConfined`, the consumer's probe runs on its confined module
    ## thread, and only `LeaseConfinedRows` run.
    let env = @[
      (EnvLib, consLib),
      (EnvModule, consMod),
      (EnvProvLib, provLib),
      (EnvProvMod, provMod),
    ]
    if leaseConfined:
      for row in LeaseConfinedRows:
        var e = env
        e.add((EnvLeaseRow, row))
        for (ord, r) in runOrders("consumer_lease", orders, e, deadlineMs):
          let name = "lease[" & row & "][" & $ord & "]"
          if r.passed:
            result.add(RowResult(row: name, status: rsPass, detail: ""))
          else:
            result.add(RowResult(row: name, status: rsFail, detail: r.describe))
      return
    for (ord, r) in runOrders("consumer_standard", orders, env, deadlineMs):
      if r.passed:
        result.add(RowResult(row: "consumer[" & $ord & "]", status: rsPass, detail: ""))
      else:
        result.add(
          RowResult(row: "consumer[" & $ord & "]", status: rsFail, detail: r.describe)
        )
    if checkDeliveryBound:
      let r = runChild("consumer_delivery_bound", env, deadlineMs)
      if r.passed:
        result.add(RowResult(row: "delivery_bound[1024]", status: rsPass, detail: ""))
      else:
        result.add(
          RowResult(row: "delivery_bound[1024]", status: rsFail, detail: r.describe)
        )
    if checkLease:
      # [docs/ROUTE-LEASE.md R10] Each case once per order; `retry` under
      # `endWithin` only, where the lease learns of the end from the refusal.
      for row in LeaseRows:
        var e = env
        e.add((EnvLeaseRow, row))
        let runs =
          if row == "retry":
            runOrders("consumer_lease", {Order.endWithin}, e, deadlineMs)
          else:
            runOrders("consumer_lease", orders, e, deadlineMs)
        for (ord, r) in runs:
          let name = "lease[" & row & "][" & $ord & "]"
          if r.passed:
            result.add(RowResult(row: name, status: rsPass, detail: ""))
          else:
            result.add(RowResult(row: name, status: rsFail, detail: r.describe))

  proc runColoadSuite*(
      libA, modA, libB, modB: string, preload = "", deadlineMs = 60_000
  ): seq[RowResult] =
    let env = @[
      (EnvLib, libA),
      (EnvModule, modA),
      (EnvLib2, libB),
      (EnvMod2, modB),
      (EnvPreload, preload),
    ]
    for (row, id) in [("coload[A->B]", "coload_ab"), ("coload[B->A]", "coload_ba")]:
      let r = runChild(id, env, deadlineMs)
      if r.passed:
        result.add(RowResult(row: row, status: rsPass, detail: ""))
      else:
        result.add(RowResult(row: row, status: rsFail, detail: r.describe))

{.pop.}

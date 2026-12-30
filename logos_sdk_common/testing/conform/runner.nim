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
      ## [IMPL]; a bound a check is about is never scaled, but for `LeaseQuickMs`
    FirstAskMs* = 2_000 * SanitizerSlow
      ## how long `route_refusal` waits for the module's first route request.
      ## A Nim kit module's first request from a new thread loads two Runtime
      ## Control schemas on that thread, its kit's and this row's binding's:
      ## about 50 ms in a debug build, 0.5 s in a sanitizer build on a fast
      ## host and past 2 s on CI runners. A sanitizer build waits
      ## `SanitizerSlow` times as long [IMPL].
    LeaseCaseMs = min(30_000 * SanitizerSlow, 100_000)
      ## when a lease row that hangs is ended. Under a sanitizer a row takes 5 s on
      ## a fast host and passed 30 s on CI runners. Less than the 120 s after which
      ## a suite ends the row's process, which then says nothing [IMPL].
    LeaseQuickMs = 2_000 * SanitizerSlow
      ## the bound of `quick`: a confined lease has no wait of its own of this
      ## length. It is scaled, though a check is about it, because a stop that is
      ## right took 2.4 s in a sanitizer build on a CI runner. There only a wait of
      ## 8 s shows; the other builds keep the 2 s [IMPL].
    RefusalDestroyMs* = 2_000 ## `route_refusal` check 4: `_MODULE_destroy`'s bound
    LateAskMs* = 2_000
      ## `route_refusal` check 5: how long it watches for a request after
      ## `_MODULE_destroy`; a later one is not seen
    LeaseRows* = [
      "renew", "subscription", "continued", "not_continued", "unconfirmed",
      "refused_alive", "event_lost", "clock_back", "reopen", "late_renewal", "retry",
      "no_extension", "transport_end", "old_handles", "listen_failed", "renew_now",
      "handler_call",
    ] ## [docs/ROUTE-LEASE.md R10] `consumer --lease`'s cases
    LeaseConfinedRows* = [
      "confined", "confined_subscription", "confined_open", "confined_unclosed",
      "confined_no_gain", "confined_renew_now", "confined_blocking",
    ]
      ## [docs/ROUTE-LEASE.md R8, R10] `consumer --lease-confined`'s cases, for
      ## a consumer whose probe runs on its confined module thread
    LeaseRemoteRows* =
      ["admission_end", "admission_refused", "admission_refreshed", "admission_release"]
      ## [docs/ROUTE-LEASE.md R10] `consumer --lease-remote`'s cases: a lease
      ## over a binding `connect_remote` gave
    RemoteSessionRows = [
      "continued", "not_continued", "unconfirmed", "renew_now", "confined_open",
      "confined_renew_now",
    ] ## the cases whose route is remote from its open
    LeaseValidityMs = 60_000'i64 ## the stand-in's route validity in those cases
    LeaseAdmissionMs = 3 * LeaseValidityMs
      ## how long a decision on an admission lasts in `LeaseRemoteRows`
    MaxOldHandles = 4
      ## [docs/ROUTE-LEASE.md R5] replaced handles a lease keeps that have not ended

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
  # What the stand-in's stage counted decides: the handles, renewals, routes and
  # subscriptions it saw. A lease that quietly makes a second handle fails, whatever
  # its probe says of itself.
  #
  # A consumer that implements the `watch` probe's lease operations, each at the
  # time `value` (Unix ms; the case passes the stage clock, so the lease's clock
  # and the stage's agree, R3, R10):
  #
  # - 40 opens a lease on the provider's contract (one route); `value` answers
  #   its `expires_at` (0: none), `note` its route id. With a line `remote:HEX`
  #   in `watch.cmd` it first acquires a binding with `connect_remote`, HEX the
  #   endpoint and the kit's own Runtime Control root the expected one, and the
  #   lease is over that binding.
  # - 41 reads `channel` through the lease, retrying as R7 allows, with a
  #   deadline of `slot` ms (0: none); `value` is the reading, `note` the
  #   lease's route id after the call.
  # - 42 is `renew_if_due`; `value` the `expires_at` after it, `note` the route.
  # - 43 subscribes to `meter.changed_event` through the lease, carried to
  #   each new handle when `route` is 1: by the lease, through the SDK's typed
  #   client made from it, or by the replacement hook (R6); events count into
  #   `13`'s note and value as `6`'s do, and its end into that note's `subends`.
  # - 44 answers `replaced=N reopens=N attempts=N` (handles replaced, of those
  #   the re-opens, and how many times 41's last call ran), `value` the
  #   end the lease counts to (R2).
  # - 45 calls `renew_route` on the lease's current route id directly; `value`
  #   answers the renewed route's `expires_at`.
  # - 46 reads `channel` as 41 does, through the SDK's typed client made from
  #   the lease (R9), without a deadline.
  # - 48 sets the lease's monotonic clock to `value` ms, where it stays. Until
  #   then, and after `value` 0, it reads what the wall clock reads.
  # - 49 closes: the lease (`route` 0) or its route set (1). With 2 it closes
  #   nothing, and neither does the module's destroy: what the kit then does
  #   itself is the case. With 3 it releases the binding of 40's `remote:` line,
  #   in the form that waits.
  # - 50 answers the lease's own end: `code` 255 until its end callback ran,
  #   then the code that got, `value` how often it ran, and `note`
  #   `subends=N`, the subscription ends the consumer had heard by its first.
  # - 51 is `renew_now`, the renewal on demand; `value` the end the lease then
  #   counts to, `note` the route.
  # - 52 answers what is left on the current handle: `value` in ms, or `code`
  #   NOT_READY when the lease has no live one.
  # - 54 with `slot` 1 has the handler of 43's next event, once, read `channel`
  #   through the SDK's typed client made from the lease, in its blocking form.
  #   With `slot` 0 it answers that read: `code` 255 until it returned, then its
  #   code, and `value` the reading.
  #
  # A confined consumer (`--lease-confined`) runs its probe on its module
  # thread, where nothing blocks (R8). There 40 answers once the lease's
  # asynchronous form gave a handle, 41 reads through the SDK's typed client
  # made from the lease in its non-blocking form with a deadline of `slot` ms
  # (0: none), 51 answers when the renewal did, 13, 43, 44 and 49 are as above
  # (49 answers at once), and:
  #
  # - 47 asks the lease's plain form once for a handle with `slot` ms left (0:
  #   no deadline), without waiting: `code` 0 and `note` its route id, or the
  #   refusal (NOT_READY while a renewal or a re-open runs in the background).
  # - 53 reads `channel` through the typed client made from the lease in its
  #   blocking form, which that thread refuses: `code` is the refusal.

  const ChangedEvent = "meter.changed_event"

  proc leaseStat(note, key: string): int =
    ## `key=N` in 44's note.
    for part in note.splitWhitespace():
      if part.startsWith(key & "="):
        try:
          return parseInt(part[key.len + 1 .. ^1])
        except ValueError:
          failCase("lease stats: " & note)
    failCase("lease stats without " & key & ": " & note)

  type
    Cond = proc(): bool {.gcsafe, raises: [].}
    Step = proc() {.gcsafe, raises: [].}

  proc waitFor(what: string, cond: Cond, boundMs = 5_000) =
    ## Until `cond`, at most `boundMs`: what happens in the background (R8).
    let began = getMonoTime()
    while (getMonoTime() - began).inMilliseconds < boundMs:
      if cond():
        return
      sleep(2)
    failCase(what & ": not within " & $boundMs & " ms")

  proc subEnds(st: ptr Stage, c: ConsumerId): string =
    ## The subscription ends the consumer heard, as 13's note counts them by
    ## code ("" for none).
    let note = watchProbe(st, c, 13).note
    let at = note.find("subends")
    if at < 0:
      failCase("13's note without subends: " & note)
    note[at + len("subends") .. ^1].strip()

  proc changed(st: ptr Stage, p: ProviderId, value: uint64) =
    let bytes = encodeCbor(cborMap((cbor("value"), cbor(value))))
    need(st.publish(p, ChangedEvent, bytes) == ecOk, "publish " & $value)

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

  type LeaseCase = object ## a lease the consumer opened at `t0`, on route `rid`
    row: string
    st: ptr Stage
    p: ProviderId
    c: ConsumerId
    t0: int64
    rid: string

  const
    V = LeaseValidityMs
    NotAuthorised = uint32(ord(ecNotAuthorised))
    NotReady = uint32(ord(ecNotReady))

  proc ok(x: LeaseCase, cond: bool, what: string) =
    if not cond:
      failCase(x.row & ": " & what)

  proc reads(x: LeaseCase, channel: uint32, what: string, deadline = 0'i64) =
    ## One read through the lease, now, on its first route.
    let r = watchProbe(
      x.st,
      x.c,
      41,
      channel = channel,
      slot = uint32(deadline),
      value = uint64(x.st.clock),
    )
    x.ok(
      r.code == 0 and r.value == uint64(channel) * 10,
      what & ": the read answered " & $r.code & " " & $r.value,
    )
    x.ok(r.note == x.rid, what & ": on route " & r.note & ", not " & x.rid)

  proc saw(x: LeaseCase, what: string, handles, renewals: int) =
    ## The stage made `handles` handles from the lease's first route and got
    ## `renewals` renewals of it, and the lease opened no other route.
    let made = x.st.handleEnds(x.rid).len
    x.ok(made == handles, what & ": " & $made & " handles were made, not " & $handles)
    let renewed = x.st.renewals(x.rid)
    x.ok(renewed == renewals, what & ": " & $renewed & " renewals, not " & $renewals)
    let routes = x.st.routeIds(x.c).len
    x.ok(routes == 1, what & ": " & $routes & " routes were opened, not 1")

  proc subscribes(x: LeaseCase, value: uint64) =
    ## 43, carried by the lease, and event `value` heard.
    x.ok(
      watchProbe(x.st, x.c, 43, route = 1, value = uint64(x.st.clock)).code == 0,
      "subscribe",
    )
    x.st.changed(x.p, value)
    waitHeard(x.st, x.c, value, x.row & ": after subscribing")

  proc hears(x: LeaseCase, value: uint64, what: string, made = 1) =
    ## Event `value` reaches the consumer, on the one active subscription of the
    ## `made` it ever made, and none of its ends was reported.
    x.st.changed(x.p, value)
    waitHeard(x.st, x.c, value, x.row & ": " & what)
    let n = x.st.subscribesMade(x.c, ChangedEvent)
    x.ok(n == made, what & ": " & $n & " subscriptions were made, not " & $made)
    let active = x.st.subscribed(x.c, ChangedEvent)
    x.ok(active == 1, what & ": " & $active & " subscriptions are active, not 1")
    let ends = subEnds(x.st, x.c)
    x.ok(ends == "", what & ": the consumer heard subscription ends: " & ends)

  proc rowRenew(x: LeaseCase, due: int64) =
    # R2: renewed ahead of expiry, in place. The one handle lives past its first
    # end [SPEC RUNTIME l.3598].
    x.reads(4, "the first read")
    x.saw("before it is due", handles = 1, renewals = 0)
    x.st.setClock(due)
    x.reads(5, "when due")
    x.saw("when due", handles = 1, renewals = 1)
    let s = watchProbe(x.st, x.c, 44)
    x.ok(s.value == uint64(due + V), "expires_at after it " & $s.value)
    x.st.setClock(x.t0 + V)
    x.ok(x.st.routeKind(x.rid) == rkReady, "the renewed route ended")
    x.ok(x.st.handleEnds(x.rid) == @[ecOk], "the handle ended at its first end")
    x.reads(6, "past the first end")
    x.saw("past the first end", handles = 1, renewals = 1)
    let a = watchProbe(x.st, x.c, 44)
    x.ok(leaseStat(a.note, "attempts") == 1, "past the first end: " & a.note)
    # R2: a deadline longer than what is left renews first.
    x.reads(7, "with a deadline", deadline = due + V - (x.t0 + V) + 1_000)
    x.saw("a deadline past the end", handles = 1, renewals = 2)

  proc rowSubscription(x: LeaseCase, due: int64) =
    # R6: a renewal that keeps the handle leaves its subscription alone
    # [SPEC RUNTIME l.3599].
    x.subscribes(1)
    x.st.setClock(due)
    let r = watchProbe(x.st, x.c, 42, value = uint64(due))
    x.ok(r.code == 0 and r.value == uint64(due + V), "renew_if_due: " & $r.code)
    x.saw("renew_if_due", handles = 1, renewals = 1)
    x.hears(2, "after the renewal")
    x.st.setClock(x.t0 + V)
    x.hears(3, "past the first end")

  proc rowContinued(x: LeaseCase, due: int64) =
    # Section 9.3.16's `continued`: the handle stays, and the lease counts to the
    # session's end, which is earlier than the route's.
    const session = 20_000'i64
    x.subscribes(1)
    x.st.setClock(due)
    withStage:
      x.st.script.sessionValidityMs = session
    x.reads(4, "when due")
    x.saw("when due", handles = 1, renewals = 1)
    x.st.setClock(due + session - 5_001)
    x.reads(4, "before the session is due")
    x.saw("before the session is due", handles = 1, renewals = 1)
    x.st.setClock(due + session - 4_999)
    x.reads(4, "when the session is due")
    x.saw("when the session is due", handles = 1, renewals = 2)
    x.st.setClock(due + session)
    x.ok(x.st.handleEnds(x.rid) == @[ecOk], "the session was not continued")
    x.hears(2, "past the session's end")

  proc rowNotContinued(x: LeaseCase, due: int64) =
    x.subscribes(1)
    # With a descriptor and the old session alive, as while an earlier exchange is
    # pending: one new handle, on that session, the first time. The end does not
    # move, so the lease renews again after each pause, and keeps the handle that
    # it made after such an answer.
    withStage:
      x.st.script.renewSession = rsPending
    x.st.setClock(due)
    for i, step in [0'i64, 1_600, 1_200]:
      x.st.advanceClock(step)
      let what = "answer " & $(i + 1) & " with the old session alive"
      x.reads(6, what)
      x.saw(what, handles = 2, renewals = 1 + i)
    x.ok(x.st.sessionsMade(x.rid) == 1, "a session beside the live one")
    x.hears(2, "on the second handle", made = 2)
    # Without a descriptor: the handle stays, and the call is made on it.
    withStage:
      x.st.script.renewSession = rsRefused
    x.st.advanceClock(900)
    x.reads(5, "refused by the provider")
    x.saw("refused by the provider", handles = 2, renewals = 4)
    # With a descriptor and no session: one new handle, on a new session, with
    # the subscription, and the end moves.
    x.st.endHandles(x.rid, ecTransport)
    waitReported(x.st, x.rid, x.row)
    withStage:
      x.st.script.renewSession = rsPending
    x.reads(4, "after the session's loss")
    x.saw("after the session's loss", handles = 3, renewals = 5)
    x.ok(x.st.sessionsMade(x.rid) == 2, "no new session")
    x.hears(3, "on the new session", made = 3)
    x.st.advanceClock(V - V div 10 - 1)
    x.reads(4, "before the new end is due")
    x.saw("the end moved", handles = 3, renewals = 5)
    # That handle too was made after such an answer: the next one keeps it.
    x.st.advanceClock(2)
    x.reads(4, "the same answer on the new session")
    x.saw("the same answer on the new session", handles = 3, renewals = 6)

  proc rowUnconfirmed(x: LeaseCase, due: int64) =
    # The route was renewed and the session was not: no sign of the route's end
    # [SPEC RUNTIME l.3610]. The handle stays, and the next renewal waits for a
    # quarter of what is left, at least 100 ms.
    let theEnd = x.t0 + V
    withStage:
      x.st.script.renewSession = rsUnconfirmed
    x.st.setClock(due)
    for i in 1 .. 10:
      x.reads(4, "call " & $i & " when due")
    x.saw("ten calls when due", handles = 1, renewals = 1)
    # A use that needs more than is left cannot do without a renewal, and after
    # one that failed the next may give it: it renews at once, and once. The
    # NOT_READY it gets is the lease's own, which no handle gave.
    for i in 1 .. 2:
      let r =
        watchProbe(x.st, x.c, 41, channel = 4, slot = uint32(V), value = uint64(due))
      x.ok(r.code == NotReady, "a deadline past the end answered " & $r.code)
      x.saw("a deadline past the end", handles = 1, renewals = 1 + i)
    # 5,999 ms were left: the pause is 1,499.
    x.st.setClock(due + 1_400)
    x.reads(4, "in the pause")
    x.saw("in the pause", handles = 1, renewals = 3)
    x.st.setClock(due + 1_550)
    x.reads(4, "after the pause")
    x.saw("after the pause", handles = 1, renewals = 4)
    x.st.setClock(theEnd - 300)
    x.reads(4, "300 ms before the end")
    x.saw("300 ms before the end", handles = 1, renewals = 5)
    x.st.setClock(theEnd - 210)
    x.reads(4, "90 ms later")
    x.saw("the shortest pause", handles = 1, renewals = 5)
    x.st.setClock(theEnd - 195)
    x.reads(4, "105 ms later")
    x.saw("after the shortest pause", handles = 1, renewals = 6)
    # Once the session has ended there is nothing to hand out: NOT_READY, which
    # nothing was sent for, and the next use renews again.
    x.st.setClock(theEnd)
    x.ok(
      x.st.handleEnds(x.rid) == @[ecNotAuthorised] and x.st.routeKind(x.rid) == rkReady,
      "the session's end",
    )
    waitReported(x.st, x.rid, x.row)
    let r = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(theEnd))
    x.ok(r.code == NotReady, "a use with no handle to give answered " & $r.code)
    withStage:
      x.st.script.renewSession = rsContinued
    x.reads(4, "the next use")
    x.ok(x.st.sessionsMade(x.rid) == 2, "the next use made no session")
    x.ok(x.st.routeIds(x.c).len == 1, "the lease opened another route")

  proc rowRefusedAlive(x: LeaseCase, due: int64) =
    # R4: "A temporary evaluation failure does not by itself withdraw authority"
    # [SPEC RUNTIME l.2850]. While the handle lives, a refused renewal is a failed
    # one; the lease re-opens when it is refused and the handle has ended.
    x.subscribes(1)
    withStage:
      x.st.script.renewFail = CErrorCode(ord(ecNotAuthorised))
    x.st.setClock(due)
    for i in 1 .. 10:
      x.reads(4, "call " & $i & " when due")
    x.saw("refused while the handle lives", handles = 1, renewals = 1)
    x.hears(2, "after the refusal")
    x.st.endHandles(x.rid, ecTransport)
    waitReported(x.st, x.rid, x.row)
    let r = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(due))
    x.ok(r.code == 0 and r.value == 40, "after the handle's end: " & $r.code)
    x.ok(r.note.len > 0 and r.note != x.rid, "refused and ended: not re-opened")
    x.ok(x.st.routeIds(x.c).len == 2, "not one re-open")
    x.hears(3, "on the new route", made = 2)

  proc rowEventLost(x: LeaseCase, due: int64) =
    # R6: a subscription's own end goes to the consumer and ends the carrying
    # [SPEC RUNTIME l.961; INTERFACE l.1483]. The meter has one event, so the
    # SDK's own tests hold that another subscription goes on.
    let lost = $ord(ecNotAuthorised) & ":1"
    x.subscribes(1)
    withStage:
      x.st.script.renewLosesEvent = toName(ChangedEvent)
    x.st.setClock(due)
    let r = watchProbe(x.st, x.c, 42, value = uint64(due))
    x.ok(r.code == 0, "renew_if_due: " & $r.code)
    waitFor(
      x.row & ": the subscription's end",
      proc(): bool =
        subEnds(x.st, x.c) == lost,
    )
    x.reads(4, "after the event was lost")
    x.saw("after the event was lost", handles = 1, renewals = 1)
    # The event is allowed again, and the handle is replaced: the subscription
    # is over all the same.
    withStage:
      x.st.script.renewLosesEvent = toName("")
    x.st.endHandles(x.rid, ecTransport)
    waitReported(x.st, x.rid, x.row)
    x.reads(4, "on a new handle")
    x.saw("on a new handle", handles = 2, renewals = 2)
    let n = x.st.subscribesMade(x.c, ChangedEvent)
    x.ok(n == 1, "the ended subscription was made again: " & $n)
    let ends = subEnds(x.st, x.c)
    x.ok(ends == lost, "its end was not reported once: " & ends)

  proc rowClockBack(x: LeaseCase, due: int64) =
    # R3: what is left is the smaller of two clocks' answers.
    template monotonic(ms: int64) =
      let m = watchProbe(x.st, x.c, 48, value = uint64(ms))
      x.ok(m.code == 0, "the probe's 48 answered " & $m.code)

    proc at(wall: int64, what: string) =
      let r = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(wall))
      x.ok(
        r.code == 0 and r.value == 40 and r.note == x.rid,
        what & ": the read answered " & $r.code,
      )

    # The wall clock was set back to the open's time; the route is due.
    x.st.setClock(due)
    monotonic(due)
    at(x.t0, "the wall clock set back")
    x.saw("the wall clock set back", handles = 1, renewals = 1)
    # The wall clock is right again, and a renewal by both clocks sets the ends.
    let due2 = due + V - V div 10 + 1
    x.st.setClock(due2)
    monotonic(due2)
    at(due2, "both clocks")
    x.saw("both clocks", handles = 1, renewals = 2)
    # The monotonic clock stood still while the machine slept.
    let due3 = due2 + V - V div 10 + 1
    x.st.setClock(due3)
    at(due3, "the monotonic clock standing still")
    x.saw("the monotonic clock standing still", handles = 1, renewals = 3)

  proc rowReopen(x: LeaseCase) =
    # R4: past the route's end a use re-opens, once, with a new route.
    x.reads(4, "the first read")
    x.st.setClock(x.t0 + 2 * V)
    x.ok(x.st.routeKind(x.rid) == rkRevoked, "the route did not expire")
    # Through the typed client on the lease (R9), which asks the lease at each call.
    let r = watchProbe(x.st, x.c, 46, channel = 4, value = uint64(x.t0 + 2 * V))
    x.ok(r.code == 0 and r.value == 40, "read after the end: " & $r.code)
    x.ok(r.note.len > 0 and r.note != x.rid, "the route id did not change")
    let s = watchProbe(x.st, x.c, 44)
    x.ok(leaseStat(s.note, "reopens") == 1, s.note)
    x.ok(s.value == uint64(x.t0 + 3 * V), "the new route's expires_at " & $s.value)
    x.ok(x.st.routeIds(x.c).len == 2, "not one new route")

  proc rowLateRenewal(x: LeaseCase) =
    # R10: a renewal in time extends; one at or after the end is refused.
    x.st.advanceClock(1_000)
    let r1 = watchProbe(x.st, x.c, 45)
    x.ok(
      r1.code == 0 and r1.value == uint64(x.t0 + 1_000 + V),
      "a renewal in time: " & $r1.code & " " & $r1.value,
    )
    x.st.setClock(x.t0 + 1_000 + V)
    x.ok(x.st.routeKind(x.rid) == rkRevoked, "the route did not expire")
    let r2 = watchProbe(x.st, x.c, 45)
    x.ok(r2.code == NotAuthorised, "a late renewal answered " & $r2.code)

  proc rowRetry(x: LeaseCase) =
    # R7, run under `endWithin`: the refused call's end report comes with its
    # next operation, so the lease learns the end only from the refusal.
    withStage:
      # However long the probe's thread takes to come to that operation.
      x.st.script.withinFallbackMs = LeaseCaseMs
    let first = x.st.routeCalls(x.c)
    let m = watchProbe(x.st, x.c, 41, channel = 13, value = uint64(x.t0))
    x.ok(m.code == uint32(ord(ecModule)), "channel 13 answered " & $m.code)
    x.ok(
      leaseStat(watchProbe(x.st, x.c, 44).note, "attempts") == 1,
      "MODULE_ERROR was retried",
    )
    let ran = x.st.routeCalls(x.c) - first
    x.ok(ran == 1, $ran & " calls, not 1: MODULE_ERROR was retried")
    x.st.setClock(x.t0 + V)
    # The lease's own clock is still t0: nothing is due, and the handle refuses.
    let r = watchProbe(x.st, x.c, 41, channel = 20, value = uint64(x.t0))
    x.ok(r.code == 0, "NOT_AUTHORISED was not retried: " & $r.code)
    x.ok(r.value == 2, "the meter ran " & $r.value & " reads, not 2")
    x.ok(r.note != x.rid, "the retry was not on a new route")
    let s = watchProbe(x.st, x.c, 44)
    x.ok(
      leaseStat(s.note, "attempts") == 2 and leaseStat(s.note, "reopens") == 1, s.note
    )
    withStage:
      x.st.script.endAt = epWhileAdmitted
      x.st.script.endReason = CErrorCode(ord(ecNotAuthorised))
    let calls = x.st.routeCalls(x.c)
    let t = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(x.t0 + V))
    x.ok(
      t.code == uint32(ord(ecTransport)), "an end while admitted answered " & $t.code
    )
    x.ok(
      leaseStat(watchProbe(x.st, x.c, 44).note, "attempts") == 1,
      "TRANSPORT_ERROR was retried",
    )
    # What the stage counted, whatever the probe says. The meter's own count says
    # less: it runs a blocking call that the end met, and no prepared one.
    let made = x.st.routeCalls(x.c) - calls
    x.ok(made == 1, $made & " calls, not 1: TRANSPORT_ERROR was retried")

  proc rowNoExtension(x: LeaseCase, due: int64) =
    # R2, R10: a renewal need not extend `expires_at`, which is the authority's
    # `valid_until`. The handle goes on to its end, and the next renewal waits.
    withStage:
      x.st.script.authorityUntilMs = x.t0 + V
    x.st.advanceClock(1_000)
    let r0 = watchProbe(x.st, x.c, 45)
    x.ok(
      r0.code == 0 and r0.value == uint64(x.t0 + V),
      "a renewal moved expires_at: " & $r0.code & " " & $r0.value,
    )
    x.st.setClock(due)
    for i in 1 .. 10:
      x.reads(5, "call " & $i & " when due")
    # One of them is 45's own.
    x.saw("ten calls when due", handles = 1, renewals = 2)
    let s1 = watchProbe(x.st, x.c, 44)
    x.ok(leaseStat(s1.note, "attempts") == 1, "when due: " & s1.note)
    x.ok(s1.value == uint64(x.t0 + V), "expires_at " & $s1.value)
    # A deadline past the authority's end can never be met. The renewal succeeded
    # and moved nothing, so one more gives the same: such a use waits for the
    # pause too, and the blocking form goes on with the handle it has (R2).
    for i in 1 .. 5:
      x.reads(7, "a deadline past the end", deadline = V)
    x.saw("a deadline past the end in the pause", handles = 1, renewals = 2)
    x.st.setClock(due + 1_550)
    for i in 1 .. 5:
      x.reads(7, "a deadline past the end after the pause", deadline = V)
    x.saw("a deadline past the end after the pause", handles = 1, renewals = 3)
    # At the authority's end nothing can be had: the use fails once.
    x.st.setClock(x.t0 + V)
    let r3 = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(x.t0 + V))
    x.ok(
      r3.code == NotAuthorised, "a use past the authority's end answered " & $r3.code
    )

  proc rowTransportEnd(x: LeaseCase) =
    # R4: a handle's end is not the route's. After the handle ends with
    # TRANSPORT_ERROR while its route stays ready, the next use renews the
    # route onto a new handle, and opens no new route.
    x.reads(4, "the first read")
    x.st.endHandles(x.rid, ecTransport)
    x.ok(x.st.routeKind(x.rid) == rkReady, "the route ended")
    waitReported(x.st, x.rid, x.row)
    x.reads(5, "after the handle's end")
    x.saw("after the handle's end", handles = 2, renewals = 1)
    let s = watchProbe(x.st, x.c, 44)
    x.ok(
      leaseStat(s.note, "replaced") == 1 and leaseStat(s.note, "reopens") == 0, s.note
    )

  proc rowOldHandles(x: LeaseCase) =
    # R5: a handle that refused a call without having ended is replaced, and
    # kept for whoever still holds it, a few at a time.
    const n = MaxOldHandles + 4
    for i in 1 .. n:
      withStage:
        x.st.script.refuseCalls = 1
        x.st.script.refuseCode = CErrorCode(ord(ecNotReady))
      x.reads(4, "refusal " & $i)
      let s = watchProbe(x.st, x.c, 44)
      x.ok(leaseStat(s.note, "attempts") == 2, "refusal " & $i & ": " & s.note)
    x.saw("after " & $n & " refusals", handles = n + 1, renewals = n)
    let held = x.st.handlesHeld(x.c)
    x.ok(
      held <= MaxOldHandles + 1,
      $held & " handles are held, more than " & $MaxOldHandles & " old ones",
    )

  proc rowListenFailed(x: LeaseCase) =
    # R6: a module that only listens makes no use, and the end of its handle is
    # not its subscription's [SPEC INTERFACE l.1477]. It hears that the lease has
    # nothing for it from each `renew_if_due`.
    x.subscribes(1)
    withStage:
      x.st.script.establishFail = CErrorCode(ord(ecNotReady))
    x.st.setClock(x.t0 + V)
    waitReported(x.st, x.rid, x.row)
    for i in 1 .. 2:
      let r = watchProbe(x.st, x.c, 42, value = uint64(x.t0 + V))
      x.ok(r.code == NotReady, "tick " & $i & " answered " & $r.code)
    withStage:
      x.st.script.establishFail = CErrorCode(0)
    let r = watchProbe(x.st, x.c, 42, value = uint64(x.t0 + V))
    x.ok(r.code == 0 and r.note != x.rid, "the tick after it answered " & $r.code)
    x.hears(2, "on the new route", made = 2)

  proc renewsNow(x: LeaseCase, theEnd: int64, what: string) =
    ## 51 succeeds, and the lease then counts to `theEnd`.
    let r = watchProbe(x.st, x.c, 51, value = uint64(x.st.clock))
    x.ok(r.code == 0 and r.note == x.rid, what & ": renew_now answered " & $r.code)
    x.ok(r.value == uint64(theEnd), what & ": expires_at " & $r.value)

  proc left(x: LeaseCase): tuple[code: uint32, ms: uint64] =
    let r = watchProbe(x.st, x.c, 52, value = uint64(x.st.clock))
    (r.code, r.value)

  proc rowRenewNow(x: LeaseCase) =
    # R2: on demand, for a consumer whose provider ends an admission that was
    # quiet. The answer means what it always does; it is a success when the
    # Runtime renewed the route, also with no end moved, and starts no pause.
    let t1 = x.t0 + 1_000
    let theEnd = t1 + V
    x.st.setClock(t1)
    x.renewsNow(theEnd, "when nothing is due")
    x.saw("when nothing is due", handles = 1, renewals = 1)
    # 7,000 ms left: not due. A pause from here would last to 5,250.
    withStage:
      x.st.script.renewSession = rsUnconfirmed
    x.st.setClock(theEnd - 7_000)
    x.renewsNow(theEnd, "unconfirmed")
    x.saw("unconfirmed", handles = 1, renewals = 2)
    x.st.setClock(theEnd - 5_900)
    x.reads(4, "when due")
    x.saw("the renewal on demand began a pause", handles = 1, renewals = 3)
    # That one failed, and its pause lasts 1,475 ms: neither waited for nor moved.
    x.st.setClock(theEnd - 5_000)
    withStage:
      x.st.script.renewSession = rsRefused
    x.renewsNow(theEnd, "in a pause")
    x.saw("in a pause", handles = 1, renewals = 4)
    x.reads(4, "still in the pause")
    x.saw("the renewal on demand ended the pause", handles = 1, renewals = 4)
    x.st.setClock(theEnd - 4_400)
    x.reads(4, "after the pause")
    x.saw("the renewal on demand moved the pause", handles = 1, renewals = 5)
    let a = x.left()
    x.ok(a.code == 0 and a.ms == 4_400, "left: " & $a.code & " " & $a.ms)
    # A refusal is its answer, and costs the lease nothing.
    withStage:
      x.st.script.renewFail = CErrorCode(ord(ecNotAuthorised))
    let r = watchProbe(x.st, x.c, 51, value = uint64(x.st.clock))
    x.ok(r.code == NotAuthorised, "a refusal answered " & $r.code)
    x.reads(4, "after a refusal")
    x.saw("after a refusal", handles = 1, renewals = 6)
    # With no live handle there is nothing left, and it is an ordinary renewal.
    withStage:
      x.st.script.renewFail = CErrorCode(0)
      x.st.script.renewSession = rsContinued
    x.st.endHandles(x.rid, ecTransport)
    waitReported(x.st, x.rid, x.row)
    x.ok(x.left().code == NotReady, "something is left on a handle that ended")
    x.renewsNow(x.st.clock + V, "after the handle's end")
    x.saw("after the handle's end", handles = 2, renewals = 7)

  proc plain(x: LeaseCase, deadline = 0'i64): tuple[code: uint32, route: string] =
    ## 47, now: the confined lease's plain form, asked once.
    let r =
      watchProbe(x.st, x.c, 47, slot = uint32(deadline), value = uint64(x.st.clock))
    (r.code, r.note)

  proc plainSoon(x: LeaseCase, what: string, deadline = 0'i64): string =
    ## The route of the handle 47 gives within 5 s, NOT_READY until then.
    var got: tuple[code: uint32, route: string]
    waitFor(
      x.row & ": " & what,
      proc(): bool =
        got = x.plain(deadline)
        x.ok(got.code in [0'u32, NotReady], what & ": 47 answered " & $got.code)
        got.code == 0,
    )
    got.route

  proc renewed(x: LeaseCase, n: int, theEnd: int64, what: string) =
    ## The `n`-th renewal ran in the background, and the lease has taken its answer:
    ## it counts to `theEnd`. What it did with the answer may be counted only then.
    waitFor(
      x.row & ": " & what & " at the stage",
      proc(): bool =
        x.st.renewals(x.rid) >= n,
    )
    waitFor(
      x.row & ": " & what & " in the lease",
      proc(): bool =
        watchProbe(x.st, x.c, 44).value == uint64(theEnd),
    )

  proc rowConfined(x: LeaseCase, due: int64) =
    # R8: on the module's thread nothing blocks. Renewal and re-open run in
    # the background, and the plain form never hands out a handle with less
    # than the caller's deadline left.
    let a = x.plain()
    x.ok(a.code == 0 and a.route == x.rid, "the plain form: " & $a.code)
    x.st.setClock(due)
    # Due, without a deadline: the handle still has time left, and a renewal
    # starts in the background.
    let b = x.plain()
    x.ok(b.code == 0 and b.route == x.rid, "when due: " & $b.code)
    x.renewed(1, due + V, "the renewal")
    x.saw("the renewal", handles = 1, renewals = 1)
    # A deadline longer than what is left: refused until the renewal gave the
    # handle that much.
    let due2 = due + V - V div 10 + 1
    x.st.setClock(due2)
    let wide = due + V - due2 + 1_000
    let c1 = x.plain(wide)
    x.ok(c1.code == NotReady, "a handle without the deadline left: " & $c1.code)
    x.ok(x.plainSoon("after the renewal for a deadline", wide) == x.rid, "its route")
    x.saw("the renewal for a deadline", handles = 1, renewals = 2)
    # Past the route's end: re-opened in the background, with a new route.
    x.st.setClock(due2 + 2 * V)
    x.ok(x.st.routeKind(x.rid) == rkRevoked, "the route did not expire")
    waitReported(x.st, x.rid, x.row)
    let next = x.plainSoon("the re-open")
    x.ok(next.len > 0 and next != x.rid, "the route id did not change")
    x.ok(x.st.routeIds(x.c).len == 2, "not one re-open")
    # Calls go through the typed client on the module's thread.
    let r = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(x.st.clock))
    x.ok(r.code == 0 and r.value == 40 and r.note == next, "read: " & $r.code)

  proc rowConfinedSubscription(x: LeaseCase, due: int64) =
    # R6, R8: a subscription on the module's thread across a renewal, which
    # leaves it alone, and a re-open, which carries it.
    x.subscribes(1)
    x.st.setClock(due)
    x.ok(x.plain().code == 0, "when due")
    x.renewed(1, due + V, "the renewal")
    x.saw("the renewal", handles = 1, renewals = 1)
    x.hears(2, "after the renewal")
    x.st.setClock(x.t0 + V)
    x.hears(3, "past the first end")
    x.saw("past the first end", handles = 1, renewals = 1)
    x.st.setClock(due + V)
    waitReported(x.st, x.rid, x.row)
    x.ok(x.plainSoon("the re-open") != x.rid, "the route id did not change")
    waitFor(
      x.row & ": the subscription on the new route",
      proc(): bool =
        x.st.subscribed(x.c, ChangedEvent) == 1,
    )
    x.hears(4, "on the new route", made = 2)

  proc heldMaterialize(x: LeaseCase) =
    ## The lease needs a new handle, and `materialize_route` takes its time.
    x.st.endHandles(x.rid, ecTransport)
    waitReported(x.st, x.rid, x.row)
    x.st.holdMaterialize(true)
    x.ok(x.plain().code == NotReady, "the plain form without a handle")
    waitFor(
      x.row & ": materialize_route",
      proc(): bool =
        x.st.materializesHeld == 1,
    )

  proc quick(x: LeaseCase, what: string, body: Step) =
    ## `body` returns within `LeaseQuickMs`: it has no wait of its own that long. A
    ## call or a close that waits for the held call to end hangs, since the row holds
    ## it; the stop ends that call itself and rightly waits for its thread.
    let began = getMonoTime()
    body()
    let took = (getMonoTime() - began).inMilliseconds
    x.ok(took < LeaseQuickMs, what & " took " & $took & " ms")

  proc rowConfinedOpen(x: LeaseCase) =
    # R8: `materialize_route` has no asynchronous form and may dial. The module's
    # thread never waits for it: not for its answer, and not to close. The route
    # is remote: its close, by name, does not cut a dial short.
    x.heldMaterialize()
    x.quick(
      "a call on the module's thread",
      proc() =
        x.ok(x.plain().code == NotReady, "while the handle is being made"),
    )
    x.ok(x.st.materializesHeld == 1, "the call ended materialize_route")
    x.quick(
      "the close",
      proc() =
        x.ok(watchProbe(x.st, x.c, 49).code == 0, "the close was refused"),
    )
    x.ok(x.st.materializesHeld == 1, "the close ended materialize_route")
    x.st.holdMaterialize(false)
    # The handle that came too late is released, and the route is closed by name.
    waitFor(
      x.row & ": the late handle's release",
      proc(): bool =
        x.st.handlesHeld(x.c) == 0,
    )
    waitFor(
      x.row & ": the route's close",
      proc(): bool =
        x.st.closes(x.rid) == 1,
    )

  proc rowConfinedUnclosed(x: LeaseCase) =
    # R8: nobody closed the lease or its set. The module's stop ends the held
    # call, waits for the thread that made it, and leaves nothing behind (the
    # stand-in's witness W6).
    x.ok(watchProbe(x.st, x.c, 49, route = 2).code == 0, "49 with route 2")
    x.heldMaterialize()
    x.quick(
      "the stop",
      proc() =
        x.st.stop(),
    )

  proc rowConfinedNoGain(x: LeaseCase, due: int64) =
    # R2, R8: after a renewal that succeeded and moved nothing, a use with a
    # deadline that cannot be met answers NOT_READY and renews nothing. That
    # answer is the lease's own: the typed client's retry (R7) must not take it
    # for a handle's refusal, or each such call renews.
    withStage:
      x.st.script.authorityUntilMs = x.t0 + V
    x.st.setClock(due)
    x.ok(x.plain().code == 0, "when due")
    waitFor(
      x.row & ": the renewal",
      proc(): bool =
        x.st.renewals(x.rid) == 1,
    )
    # The lease takes the answer at some time in this loop.
    for i in 1 .. 25:
      x.ok(x.plain(V).code == NotReady, "a handle without the deadline left")
      let r =
        watchProbe(x.st, x.c, 41, channel = 4, slot = uint32(V), value = uint64(due))
      x.ok(r.code == NotReady, "a call with the deadline answered " & $r.code)
      sleep(10)
    x.saw("fifty uses in the pause", handles = 1, renewals = 1)
    x.ok(x.plain().code == 0, "the handle was lost")

  proc rowConfinedRenewNow(x: LeaseCase) =
    # R2, R8: on demand, on the module's thread, with the answer.
    x.st.setClock(x.t0 + 1_000)
    x.renewsNow(x.t0 + 1_000 + V, "when nothing is due")
    x.saw("when nothing is due", handles = 1, renewals = 1)
    withStage:
      x.st.script.renewSession = rsUnconfirmed
    x.st.setClock(x.t0 + 2_000)
    x.renewsNow(x.t0 + 1_000 + V, "unconfirmed")
    x.saw("unconfirmed", handles = 1, renewals = 2)

  proc rowConfinedBlocking(x: LeaseCase, due: int64) =
    # R7: the SDK refuses a blocking call on the module's thread before any handle
    # is asked. It is not retried, and starts nothing, not even what is due.
    x.st.setClock(due)
    proc blocks(what: string) =
      let r = watchProbe(x.st, x.c, 53, channel = 4, value = uint64(due))
      x.ok(r.code == NotReady, what & " answered " & $r.code)

    for i in 1 .. 5:
      blocks("blocking call " & $i)
    # With a Runtime that refuses: a retry would open a second route.
    withStage:
      x.st.script.renewFail = CErrorCode(ord(ecNotReady))
    blocks("a blocking call with a Runtime that refuses")
    sleep(100) # what one had begun in the background would be seen by now
    x.saw("after six blocking calls", handles = 1, renewals = 0)
    x.ok(
      leaseStat(watchProbe(x.st, x.c, 44).note, "replaced") == 0,
      "a blocking call ran the hook",
    )
    withStage:
      x.st.script.renewFail = CErrorCode(0)
    x.ok(x.plain().code == 0, "the lease lost its handle")
    waitFor(
      x.row & ": the renewal that was due",
      proc(): bool =
        x.st.renewals(x.rid) == 1,
    )

  proc rowHandlerCall(x: LeaseCase) =
    # R7: a handle refuses a blocking call inside a handler of its own route. The
    # lease gives another one for that route after a renewal, and opens no second
    # route when the renewal is refused: the first is still ready.
    x.subscribes(1)
    proc calledInHandler(value: uint64, what: string): uint32 =
      x.ok(
        watchProbe(x.st, x.c, 54, channel = 4, slot = 1, value = uint64(x.st.clock)).code ==
          0,
        what & ": not armed",
      )
      x.st.changed(x.p, value)
      waitFor(
        x.row & ": " & what,
        proc(): bool =
          watchProbe(x.st, x.c, 54).code != 255,
      )
      let r = watchProbe(x.st, x.c, 54)
      x.ok(r.code != 0 or r.value == 40, what & ": it read " & $r.value)
      r.code

    let first = calledInHandler(2, "a call in the handler")
    x.ok(first == 0, "a call in the handler answered " & $first)
    x.saw("a call in the handler", handles = 2, renewals = 1)
    waitFor(
      x.row & ": the subscription on the new handle",
      proc(): bool =
        x.st.subscribesMade(x.c, ChangedEvent) == 2 and
          x.st.subscribed(x.c, ChangedEvent) == 1,
    )
    withStage:
      x.st.script.renewFail = CErrorCode(ord(ecNotReady))
    let second = calledInHandler(3, "with a Runtime that refuses")
    x.ok(second == NotReady, "with a Runtime that refuses it answered " & $second)
    x.saw("with a Runtime that refuses", handles = 2, renewals = 2)
    withStage:
      x.st.script.renewFail = CErrorCode(0)
    x.hears(4, "after both", made = 2)

  proc leaseEnd(x: LeaseCase): tuple[code: uint32, runs: uint64, subEnds: string] =
    let r = watchProbe(x.st, x.c, 50)
    (r.code, r.value, r.note)

  proc needEnd(x: LeaseCase, what: string, code = NotAuthorised) =
    ## The lease reported its end once, `code`, after its subscription's, and
    ## every later use answers the same without a Runtime Control call.
    let e = x.leaseEnd()
    x.ok(e.code == code, what & ": the lease's end is " & $e.code)
    x.ok(e.runs == 1, what & ": its end callback ran " & $e.runs & " times")
    x.ok(
      e.subEnds == "subends=1",
      what & ": before it the subscription's end was not heard: " & e.subEnds,
    )
    let ends = subEnds(x.st, x.c)
    x.ok(ends == $code & ":1", what & ": subscription ends " & ends)
    let calls = x.st.rcCalls(x.c)
    for op in [41'u32, 42, 51, 41]:
      let r = watchProbe(x.st, x.c, op, channel = 4, value = uint64(x.st.clock))
      x.ok(r.code == code, what & ": a later " & $op & " answered " & $r.code)
    x.ok(x.st.rcCalls(x.c) == calls, what & ": a later use asked the Runtime")
    x.ok(x.leaseEnd().runs == 1, what & ": the end was reported again")

  proc rowAdmissionEnd(x: LeaseCase) =
    # A lease over Open Admission ends with it, and gets no new one: a fresh
    # admission restores nothing [SPEC RUNTIME l.3011]. Its route's renewals do
    # not keep the admission alive [SPEC RUNTIME l.3004].
    withStage:
      x.st.script.refreshFails = true
    x.subscribes(1)
    let theEnd = x.t0 + LeaseAdmissionMs
    var renewals = 0
    while x.st.clock + V <= theEnd:
      x.st.advanceClock(V - V div 10 + 1)
      x.reads(4, "renewal " & $(renewals + 1))
      inc renewals
      x.saw("under the admission", handles = 1, renewals = renewals)
    x.st.setClock(theEnd - 1)
    x.reads(4, "before the end")
    x.saw("before the end", handles = 1, renewals = renewals)
    x.hears(2, "before the end")
    x.ok(x.leaseEnd().code == 255, "the lease ended before its admission")
    x.st.setClock(theEnd)
    x.ok(x.st.handleEnds(x.rid) == @[ecNotAuthorised], "the handle's end")
    waitReported(x.st, x.rid, x.row)
    let r = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(theEnd))
    x.ok(r.code == NotAuthorised, "a use after the end answered " & $r.code)
    x.needEnd("after the end")
    x.ok(x.st.routeIds(x.c).len == 1, "a route was opened after the end")

  proc rowAdmissionRefreshed(x: LeaseCase) =
    # The Runtime refreshes its decision on the admission by itself, and the
    # consumer does nothing for it [SPEC INTERFACE l.3947]: the lease lives past
    # each decision's end on its one handle, with its one subscription.
    x.subscribes(1)
    var renewals = 0
    while x.st.clock < x.t0 + 2 * LeaseAdmissionMs:
      x.st.advanceClock(V - V div 10 + 1)
      inc renewals
      x.reads(4, "renewal " & $renewals)
      x.saw("renewal " & $renewals, handles = 1, renewals = renewals)
      x.hears(uint64(renewals + 1), "renewal " & $renewals)
    let refreshes = x.st.admissionRefreshes(x.c)
    x.ok(refreshes == 2, "the admission was refreshed " & $refreshes & " times")
    # For a provider that ends an admission that was quiet (R2).
    x.st.advanceClock(1_000)
    x.renewsNow(x.st.clock + V, "on demand")
    x.saw("on demand", handles = 1, renewals = renewals + 1)
    x.ok(x.leaseEnd().code == 255, "the lease ended while its admission lives")

  proc rowAdmissionRelease(x: LeaseCase) =
    # A release on purpose is an end the consumer hears: one that only listens has
    # no other sign. The route is closed by name first, which only this binding can
    # do, or it would keep the admission alive [SPEC RUNTIME l.2997].
    x.subscribes(1)
    x.ok(x.st.bindingsHeld(x.c) == 1, "the binding")
    x.ok(watchProbe(x.st, x.c, 49, route = 3).code == 0, "the release was refused")
    x.ok(x.st.bindingsHeld(x.c) == 0, "the Runtime's release did not run")
    x.ok(x.st.closes(x.rid) == 1, "the route was not closed by name")
    x.ok(x.st.handlesHeld(x.c) == 0, "a handle is still held")
    x.needEnd("after the release", NotReady)

  proc rowAdmissionRefused(x: LeaseCase, due: int64) =
    # Two refusals prove nothing while the handle lives: an authority may be away
    # for a moment, and an admission that ends takes its handles with it
    # [SPEC RUNTIME l.2850, l.3008-3009].
    x.subscribes(1)
    let refused = CErrorCode(ord(ecNotAuthorised))
    withStage:
      x.st.script.renewFail = refused
      x.st.script.establishFail = refused
    x.st.setClock(due)
    x.reads(4, "refused while the handle lives")
    x.saw("refused while the handle lives", handles = 1, renewals = 1)
    x.ok(x.leaseEnd().code == 255, "the lease ended while its handle lives")
    x.hears(2, "after the refusal")
    withStage:
      x.st.script.renewFail = CErrorCode(0)
      x.st.script.establishFail = CErrorCode(0)
    x.st.setClock(due + 1_600)
    x.reads(4, "once the authority is back")
    x.saw("once the authority is back", handles = 1, renewals = 2)
    # Now the handle has ended as well.
    withStage:
      x.st.script.renewFail = refused
      x.st.script.establishFail = refused
    x.st.endHandles(x.rid, ecNotAuthorised)
    waitReported(x.st, x.rid, x.row)
    let r = watchProbe(x.st, x.c, 41, channel = 4, value = uint64(x.st.clock))
    x.ok(r.code == NotAuthorised, "refused after the handle's end: " & $r.code)
    x.needEnd("refused after the handle's end")

  proc childConsumerLease() =
    ## One row of `LeaseRows`, `LeaseConfinedRows` or `LeaseRemoteRows`, under
    ## the order the parent named.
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
    let st = newStage(order = ord, caseMs = LeaseCaseMs)
    st.script.routeValidityMs = LeaseValidityMs
    st.script.remoteRoutes = row in RemoteSessionRows
    let p = st.provider(load(provLibPath, provMod))
    let (root, schema) = st.contract(p)
    var cmd = toHex(root) & "\n" & toHex(schema) & "\nnoopen\n"
    if row in LeaseRemoteRows:
      st.script.admissionValidityMs = LeaseAdmissionMs
      cmd.add("remote:" & toHex(remoteEndpoint()) & "\n")
    try:
      writeFile(dir / "watch.cmd", cmd)
    except IOError as e:
      failCase("write watch.cmd: " & e.msg)
    let c = st.consumer(load(consLibPath, consMod), stateDir = dir)
    st.start()
    let t0 = st.clock
    let opened = watchProbe(st, c, 40, value = uint64(t0))
    need(opened.code == 0, row & ": the lease did not open: " & $opened.code)
    need(
      opened.value == uint64(t0 + V),
      row & ": expires_at " & $opened.value & ", not the clock plus the validity",
    )
    let x = LeaseCase(row: row, st: st, p: p, c: c, t0: t0, rid: opened.note)
    # Less than a tenth of the validity left: due (R2).
    let due = t0 + V - V div 10 + 1
    case row
    of "renew":
      x.rowRenew(due)
    of "subscription":
      x.rowSubscription(due)
    of "continued":
      x.rowContinued(due)
    of "not_continued":
      x.rowNotContinued(due)
    of "unconfirmed":
      x.rowUnconfirmed(due)
    of "refused_alive":
      x.rowRefusedAlive(due)
    of "event_lost":
      x.rowEventLost(due)
    of "clock_back":
      x.rowClockBack(due)
    of "reopen":
      x.rowReopen()
    of "late_renewal":
      x.rowLateRenewal()
    of "retry":
      x.rowRetry()
    of "no_extension":
      x.rowNoExtension(due)
    of "transport_end":
      x.rowTransportEnd()
    of "old_handles":
      x.rowOldHandles()
    of "listen_failed":
      x.rowListenFailed()
    of "renew_now":
      x.rowRenewNow()
    of "handler_call":
      x.rowHandlerCall()
    of "confined":
      x.rowConfined(due)
    of "confined_subscription":
      x.rowConfinedSubscription(due)
    of "confined_open":
      x.rowConfinedOpen()
    of "confined_unclosed":
      x.rowConfinedUnclosed()
    of "confined_no_gain":
      x.rowConfinedNoGain(due)
    of "confined_renew_now":
      x.rowConfinedRenewNow()
    of "confined_blocking":
      x.rowConfinedBlocking(due)
    of "admission_end":
      x.rowAdmissionEnd()
    of "admission_refreshed":
      x.rowAdmissionRefreshed()
    of "admission_release":
      x.rowAdmissionRelease()
    of "admission_refused":
      x.rowAdmissionRefused(due)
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
      leaseRemote = false,
  ): seq[RowResult] =
    ## With `leaseConfined`, the consumer's probe runs on its confined module
    ## thread, and only `LeaseConfinedRows` run; with `leaseRemote`, only
    ## `LeaseRemoteRows`.
    let env = @[
      (EnvLib, consLib),
      (EnvModule, consMod),
      (EnvProvLib, provLib),
      (EnvProvMod, provMod),
    ]
    proc leaseRow(row: string): seq[RowResult] =
      ## [docs/ROUTE-LEASE.md R10] One case once per order; `retry` under
      ## `endWithin` only, where the lease learns of the end from the refusal.
      var e = env
      e.add((EnvLeaseRow, row))
      let under =
        if row == "retry":
          {Order.endWithin}
        else:
          orders
      for (ord, r) in runOrders("consumer_lease", under, e, deadlineMs):
        result.add(
          RowResult(
            row: "lease[" & row & "][" & $ord & "]",
            status: (if r.passed: rsPass else: rsFail),
            detail: (if r.passed: "" else: r.describe),
          )
        )

    if leaseConfined:
      for row in LeaseConfinedRows:
        result.add(leaseRow(row))
      return
    if leaseRemote:
      for row in LeaseRemoteRows:
        result.add(leaseRow(row))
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
      for row in LeaseRows:
        result.add(leaseRow(row))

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

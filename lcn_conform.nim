## lcn-conform: language-neutral Logos Core ABI artifact conformance harness
## (SDK-2b; DECISIONS G130; stepSDK-plan §6.2, §6.3).
##
## Commands:
## - `vectors`: emit shared deterministic CBOR + schema validation vectors
##   (JSON and CBOR) with exact `ErrorCode` and `logos.invalid_params_detail` bytes
## - `check`: run by-path §6.2 conformance rows against a compiled module library.
##   The module's Runtime Control binding refuses a route request NOT_READY, as
##   the Runtime does with no provider ready, and aborts on every other call;
##   `route_refusal` checks that the module lives with that, once with NOT_READY
##   and once with NOT_AUTHORISED, and the report ends with the number of route
##   requests refused (Fable's conform-route-refusal decision). The `init`
##   row's item 7 starts four inits together; `--one-instance` declares a
##   module that allows one live instance per process, and item 7 then expects
##   exactly one to succeed (Fable's chat-module-one-per-process decision)
## - `consumer`: run by-path consumer conformance checks via SDK-2a `standin`
##   across end-report orders and G339 delivery bound, and with `--lease` the
##   route-lease cases (docs/ROUTE-LEASE.md R10). `--lease-confined` runs those
##   of a confined consumer alone, `--lease-remote` those of a lease over a
##   binding `connect_remote` gave
## - `coload`: load two module libraries in both orders in one process (Fable P5).
##   Each gets `kitruntime`'s binding, which aborts on every call, so a module
##   that asks for a route in `_MODULE_init` cannot be co-loaded by this tool
##   (Fable's conform-route-refusal code review)

import std/[os, parseopt, strutils]
import results
import logos_sdk_common/codegen/sdkroot
import logos_sdk_common/testing/conform/vectors
when defined(posix):
  import logos_sdk_common/testing/standin
  import logos_sdk_common/testing/conform/runner

const usage = """
Usage:
  lcn-conform --version
  lcn-conform vectors [--out:DIR] [--contract:NAME] [--format:both|json|cbor]
  lcn-conform check LIB --module:NAME [--desc:FILE.lcnbd] [--config:HEX]
                    [--state-dir:DIR] [--only:ROW1,ROW2] [--skip:ROW1,ROW2]
                    [--deadline-ms:MS] [--one-instance]
  lcn-conform consumer CONSUMER_LIB --module:NAME --provider:PROVIDER_LIB
                       --provider-module:NAME [--orders:all|runtime]
                       [--delivery-bound]
                       [--lease | --lease-confined | --lease-remote]
  lcn-conform coload LIB_A --module-a:NAME LIB_B --module-b:NAME [--preload:LIB]
    (coload gives each module the Runtime Control binding that aborts on every
    call, so a module that asks for a route in _MODULE_init cannot be
    co-loaded by this tool)
"""

proc fail(msg: string): int =
  try:
    stderr.writeLine("lcn-conform: " & msg)
  except IOError:
    discard
  1

func asText(b: openArray[byte]): string =
  result = newString(b.len)
  for i, x in b:
    result[i] = char(x)

proc runVectors(outDir, contract, fmt: string): int =
  let vecs = buildContractVectors(contract).valueOr:
    return fail("vectors generation failed: " & error)
  if vecs.len == 0:
    return fail("no vectors matched contract '" & contract & "'")
  if outDir.len == 0:
    if fmt == "cbor":
      stdout.write(asText(vectorsToCbor(vecs)))
    else:
      stdout.write(vectorsToJson(vecs))
    return 0
  try:
    createDir(outDir)
    if fmt in ["both", "json"]:
      let p = outDir / "vectors.json"
      writeFile(p, vectorsToJson(vecs))
      echo p
    if fmt in ["both", "cbor"]:
      let p = outDir / "vectors.cbor"
      writeFile(p, asText(vectorsToCbor(vecs)))
      echo p
    echo "lcn-conform vectors: " & $vecs.len & " vectors written"
  except CatchableError as e:
    return fail("cannot write vectors: " & e.msg)
  0

proc main(): int =
  when defined(posix):
    dispatchChildIfSet()

  var
    command = ""
    args: seq[string]
    outDir = ""
    contract = ""
    fmt = "both"
    moduleName = ""
    descPath = ""
    configHex = ""
    stateDir = ""
    onlyRows: seq[string]
    skipRows: seq[string]
    deadlineMs = 120_000
    oneInstance = false
    provLib = ""
    provMod = ""
    ordersSpec = "all"
    deliveryBound = false
    lease = false
    leaseConfined = false
    leaseRemote = false
    modA = ""
    modB = ""
    preload = ""

  for kind, key, val in getopt():
    case kind
    of cmdArgument:
      if command.len == 0:
        command = key
      else:
        args.add(key)
    of cmdLongOption, cmdShortOption:
      case key
      of "out":
        outDir = val
      of "contract":
        contract = val
      of "format":
        fmt = val
      of "module":
        moduleName = val
      of "desc":
        descPath = val
      of "config":
        configHex = val
      of "state-dir":
        stateDir = val
      of "only":
        onlyRows = val.split(',')
      of "skip":
        skipRows = val.split(',')
      of "deadline-ms":
        try:
          deadlineMs = parseInt(val)
        except ValueError:
          return fail("invalid --deadline-ms: " & val)
      of "one-instance":
        # [Fable's chat-module-one-per-process decision N1] the module allows
        # one live instance per process
        oneInstance = true
      of "provider":
        provLib = val
      of "provider-module":
        provMod = val
      of "orders":
        ordersSpec = val
      of "delivery-bound":
        deliveryBound = true
      of "lease":
        lease = true
      of "lease-confined":
        # [docs/ROUTE-LEASE.md R8] a confined consumer: its lease rows only
        leaseConfined = true
      of "lease-remote":
        # [docs/ROUTE-LEASE.md R10] a lease over an acquired binding: its rows only
        leaseRemote = true
      of "module-a":
        modA = val
      of "module-b":
        modB = val
      of "preload":
        preload = val
      of "help", "h":
        echo usage
        return 0
      of "version":
        echo "lcn-conform " & CommonVersion
        return 0
      else:
        return fail("unknown option --" & key & "\n" & usage)
    of cmdEnd:
      discard

  case command
  of "vectors":
    if fmt notin ["both", "json", "cbor"]:
      return fail("unknown --format: " & fmt)
    return runVectors(outDir, contract, fmt)
  of "check":
    when not defined(posix):
      return fail("lcn-conform check requires POSIX")
    else:
      if args.len != 1 or moduleName.len == 0:
        return fail("check requires LIB and --module:NAME\n" & usage)
      let rows = runCheckSuite(
        CheckConfig(
          libPath: args[0],
          moduleName: moduleName,
          descPath: descPath,
          configHex: configHex,
          stateDir: stateDir,
          onlyRows: onlyRows,
          skipRows: skipRows,
          deadlineMs: deadlineMs,
          oneInstance: oneInstance,
        )
      )
      var failed = 0
      for r in rows:
        echo "[" & $r.status & "] " & r.row &
          (if r.detail.len > 0: " — " & r.detail else: "")
        if r.status == rsFail:
          inc failed
      # [Fable's conform-route-refusal decision B6] Never silent.
      echo "route requests refused by lcn-conform's Runtime Control stand-in: " &
        $refusedTotal(rows) & " (a row whose child ended early is not counted)"
      if uncheckedMethods(rows) > 0:
        echo "declared methods route_refusal did not check, for want of a valid " &
          "vector (not counted as passed): " & $uncheckedMethods(rows)
      # [N2] Never silent.
      if oneInstance:
        echo "the init row's item 7 ran in the declared one-instance mode " &
          "(--one-instance): one live instance per process"
      if failed > 0:
        return 1
      return 0
  of "consumer":
    when not defined(posix):
      return fail("lcn-conform consumer requires POSIX")
    else:
      if args.len != 1 or moduleName.len == 0 or provLib.len == 0 or provMod.len == 0:
        return fail(
          "consumer requires CONSUMER_LIB, --module, --provider, and --provider-module\n" &
            usage
        )
      let orders =
        if ordersSpec == "runtime":
          {Order.runtime}
        else:
          {Order.low .. Order.high}
      let rows = runConsumerSuite(
        args[0],
        moduleName,
        provLib,
        provMod,
        orders,
        deliveryBound,
        deadlineMs,
        lease,
        leaseConfined,
        leaseRemote,
      )
      var failed = 0
      for r in rows:
        echo "[" & $r.status & "] " & r.row &
          (if r.detail.len > 0: " — " & r.detail else: "")
        if r.status == rsFail:
          inc failed
      if failed > 0:
        return 1
      return 0
  of "coload":
    when not defined(posix):
      return fail("lcn-conform coload requires POSIX")
    else:
      if args.len != 2 or modA.len == 0 or modB.len == 0:
        return
          fail("coload requires LIB_A LIB_B --module-a:NAME --module-b:NAME\n" & usage)
      let rows = runColoadSuite(args[0], modA, args[1], modB, preload, deadlineMs)
      var failed = 0
      for r in rows:
        echo "[" & $r.status & "] " & r.row &
          (if r.detail.len > 0: " — " & r.detail else: "")
        if r.status == rsFail:
          inc failed
      if failed > 0:
        return 1
      return 0
  else:
    return fail(usage.strip)

when isMainModule:
  quit(main())

## lcn-conform's second Runtime Control binding: one that refuses a route
## request [IMPL; Fable's conform-route-refusal decision, B1-B5].
##
## A module may ask for a route while `_MODULE_init` runs, or from a thread it
## starts there: the Runtime serves the call then, since the instance is
## `loaded`. lcn-conform's runner gives this binding to the module, in place of
## `kitruntime`'s, which aborts on every call (N-5d T1). Everything T1 decided
## holds for everything else:
##
## - **Only `call` with `establish_route`** is answered, inline, as `call`'s
##   result: no thread, no callback, no buffer. Every other field keeps
##   `kitruntime`'s abort (`armed`), and so does every other method through
##   `call`, named on stderr.
## - **The request is read first** (`rcestablish.establishRequest`): one the
##   Runtime refuses INVALID_PARAMS is refused so here.
## - **Otherwise the answer is the Runtime's when no provider is there:**
##   NOT_READY [SPEC RUNTIME l.3063], or NOT_AUTHORISED for a consumer that
##   may not discover the provider [SPEC RUNTIME l.3060-3061], as the test
##   sets (`refuseRoutesWith`).
## - **Nothing is kept:** no lock, no thread, no pointer. Two counters: the
##   route requests refused, and the calls inside the binding now.
## - **After `_MODULE_destroy`** (`markDestroyed`), a call ends the process
##   with its own line on stderr [SPEC RUNTIME l.596].
##
## `kitruntime.rcBinding` and `armed` are unchanged: the kits' own suites, and
## a provider's binding in the consumer stand-in, still abort on every call.

{.push raises: [], gcsafe.}

import std/atomics
import results
import ../abi/[cstatus, types]
import ./[kitruntime, rcestablish]

export rcestablish

proc cFputs(s: cstring, f: pointer): cint {.importc: "fputs", header: "<stdio.h>".}
proc cAbort() {.importc: "abort", header: "<stdlib.h>", noreturn.}
var cStderr {.importc: "stderr", header: "<stdio.h>".}: pointer

var
  refusalCode: Atomic[int32] ## the code a route request is refused with
  refusedCount: Atomic[int] ## route requests refused
  insideCount: Atomic[int] ## calls inside the binding now
  destroyed: Atomic[bool] ## set once the module's `_MODULE_destroy` returned

refusalCode.store(int32(ord(ecNotReady)))

proc refuseCall(a, b, c: cstring) {.noreturn.} =
  ## One line on stderr, then `abort`: the process ends by its signal, as
  ## `kitruntime` refuses (an assertion would raise on the module's thread).
  discard cFputs("routerefusal: the module called Runtime Control's call(", cStderr)
  discard cFputs(a, cStderr)
  discard cFputs(b, cStderr)
  discard cFputs(c, cStderr)
  cAbort()

proc refusingCallOp(
    binding: ptr LogosRuntimeControlBinding,
    `method`: cstring,
    params: ptr UncheckedArray[uint8],
    paramsLen: csize_t,
    outBuf: ptr ptr UncheckedArray[uint8],
    outLen: ptr csize_t,
): LogosResult {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  insideCount += 1
  if destroyed.load:
    refuseCall(
      (if `method`.isNil: cstring"" else: `method`),
      cstring") after its _MODULE_destroy returned",
      cstring" (RUNTIME l.596: no use after the context is destroyed)\n",
    )
  # [B4] The outputs first, as the consumer stand-in's `rcCallOp`.
  if outBuf.isNil or outLen.isNil:
    insideCount -= 1
    return status(ecInvalidParams, "null response outputs")
  outBuf[] = nil
  outLen[] = 0
  if `method`.isNil or (params.isNil and paramsLen != 0):
    insideCount -= 1
    return status(ecInvalidParams, "null method or request")
  if $`method` != "establish_route":
    refuseCall(
      `method`,
      cstring"), which this stand-in does not serve: it refuses",
      cstring" establish_route only\n",
    )
  let checked =
    if params.isNil:
      establishRequest(newSeq[byte]())
    else:
      establishRequest(toOpenArray(params, 0, int(paramsLen) - 1))
  let r =
    if checked.isErr:
      status(checked.error)
    else:
      refusedCount += 1
      if refusalCode.load == int32(ord(ecNotAuthorised)):
        status(notAuthorised())
      else:
        status(noProviderReady())
  insideCount -= 1
  r

proc refusingVtableOf(): LogosRuntimeControlVtable =
  result = armed(
    LogosRuntimeControlVtable(
      abiVersion: RuntimeControlVtableAbiVersion,
      structSize: csize_t(sizeof(LogosRuntimeControlVtable)),
      schemaRoot: rcSchema().root,
    )
  )
  result.call = refusingCallOp

var
  refusingVtable = refusingVtableOf()
  refusingState: byte
  refusingBinding* =
    LogosRuntimeControlBinding(vtable: addr refusingVtable, state: addr refusingState)
    ## the binding a module gets in place of `kitruntime.rcBinding`

proc refuseRoutesWith*(code: ErrorCode) =
  ## NOT_READY (the default) or NOT_AUTHORISED.
  doAssert code in {ecNotReady, ecNotAuthorised}
  refusalCode.store(int32(ord(code)))

proc routeRequestsRefused*(): int =
  refusedCount.load

proc callsInside*(): int =
  insideCount.load

proc markDestroyed*() =
  ## The module's `_MODULE_destroy` returned: a later call ends the process.
  destroyed.store(true)

proc refusingInput*(
    publish = true, stateDir: cstring = nil, configuration: seq[byte] = @[]
): LogosModuleInitInput =
  ## `kitruntime.input` with this binding: what lcn-conform's runner gives a
  ## module. `stateDir` and `configuration` must outlive the init call.
  result = kitruntime.input(publish, stateDir, configuration)
  result.runtimeControl = addr refusingBinding

{.pop.}

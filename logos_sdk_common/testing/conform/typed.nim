## Nim wrapper around `conform_typed.c` for `lcn-conform` (SDK-2b; stepSDK-plan §6.2).

{.push raises: [], gcsafe.}

import std/[dynlib, os]
import ../../abi/types

const genDir = currentSourcePath.parentDir.parentDir / "generated"
{.passc: "-I" & genDir.}
{.compile: "conform_typed.c".}

type CtResult = object
  ok: cint
  msg: array[512, char]

proc ctRunMeter(
  m: ptr LogosModuleContext, fnRead: pointer
): CtResult {.importc: "ct_run_meter", cdecl.}

proc ctRunSensor(
  m: ptr LogosModuleContext, fnConfigure, fnSnapshot: pointer
): CtResult {.importc: "ct_run_sensor", cdecl.}

proc ctRunMetricsOnly(
  m: ptr LogosModuleContext, fnSnapshot: pointer
): CtResult {.importc: "ct_run_metrics_only", cdecl.}

proc ctRunShapes(
  m: ptr LogosModuleContext, fnReflect, fnPick, fnPing: pointer, stackScale: csize_t
): CtResult {.importc: "ct_run_shapes", cdecl.}

proc ctRunCoverage(
  m: ptr LogosModuleContext, fnMark: pointer
): CtResult {.importc: "ct_run_coverage", cdecl.}

const sanitizerStackScale =
  when defined(asan) or defined(tsan) or defined(msan): 4'u else: 1'u

proc asTuple(r: CtResult): tuple[ok: bool, msg: string] =
  (r.ok != 0, $cast[cstring](unsafeAddr r.msg[0]))

proc hasTypedSuite*(moduleName: string): bool =
  moduleName in [
    "meter_module", "sensor_module", "metrics_only_module", "shapes_module",
    "coverage_module",
  ]

proc runTypedSuite*(
    handle: LibHandle, moduleName: string, ctx: ptr LogosModuleContext
): tuple[ok: bool, msg: string] =
  case moduleName
  of "meter_module":
    asTuple(ctRunMeter(ctx, handle.symAddr("logos_meter_module_CALL_meter_Read")))
  of "sensor_module":
    asTuple(
      ctRunSensor(
        ctx,
        handle.symAddr("logos_sensor_module_CALL_sensor_NS_control_Configure"),
        handle.symAddr("logos_sensor_module_CALL_metrics_provider_Snapshot"),
      )
    )
  of "metrics_only_module":
    asTuple(
      ctRunMetricsOnly(
        ctx, handle.symAddr("logos_metrics_only_module_CALL_metrics_provider_Snapshot")
      )
    )
  of "shapes_module":
    asTuple(
      ctRunShapes(
        ctx,
        handle.symAddr("logos_shapes_module_CALL_shapes_Reflect"),
        handle.symAddr("logos_shapes_module_CALL_shapes_Pick"),
        handle.symAddr("logos_shapes_module_CALL_shapes_Ping"),
        csize_t(sanitizerStackScale),
      )
    )
  of "coverage_module":
    asTuple(
      ctRunCoverage(ctx, handle.symAddr("logos_coverage_module_CALL_coverage_Mark"))
    )
  else:
    (true, "no typed harness for " & moduleName)

{.pop.}

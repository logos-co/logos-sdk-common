## Where the SDK's test data lives [IMPL]. The fixtures and their generated files belong to the
## package, so their directories are absolute, under this package's root, in a checkout and in an
## installed package alike (DECISIONS G435), and follow `LCN_COMMON_ROOT` at run time (`rootIn`). The
## others belong to the SDK's repository and are paths from its root, the working directory of every
## suite; `absolutePath` makes one absolute for a lookup that must not depend on the working
## directory. Move a directory by changing its value here.

import std/[os, strutils]
import ./repopaths

export repopaths

const commonRootBuilt = sourceDir(2)

template sdkSrcDir*(): string =
  ## the directory that holds `logos_sdk_common/` and the SDK's top modules, wherever the package is
  rootIn("LCN_COMMON_ROOT", commonRootBuilt)

template sdkTestingDir*(): string =
  ## `logos_sdk_common/testing/`, wherever the package is
  sdkSrcDir / "logos_sdk_common" / "testing"

template fixtureDir*(): string =
  ## fixture sources and contracts that core's suites and module repositories also use
  sdkTestingDir / "fixtures"

template generatedDir*(): string =
  ## the generated kits, headers and export lists of those fixtures
  sdkTestingDir / "generated"

template sdkContractDir*(): string =
  ## the contract documents installed with `logos_sdk_common` (`lcn_storage_fetch.cddl`),
  ## wherever the package is (DECISIONS G690)
  sdkSrcDir / "logos_sdk_common" / "contracts"

template commonTestingDir*(): string =
  sdkTestingDir

template commonSrcDir*(): string =
  sdkSrcDir

template commonFixtureDir*(): string =
  fixtureDir

template commonGeneratedDir*(): string =
  generatedDir

template commonContractDir*(): string =
  sdkContractDir

const
  sdkKitDir* = "tests/kit" ## fixture sources only the SDK's suites use
  sdkGeneratedDir* = "tests/generated" ## generated files only the SDK's suites use
  vectorDir* = "tests/vectors" ## the SDK's test vectors

proc hostPath*(path: string): string {.compileTime.} =
  ## [IMPL] `path` as the compiling host opens it, for a read at compile time (`staticRead`, or
  ## `fileExists` in a `const`). The directories above come from the compiler's own path through
  ## `std/os`, which joins with the target's separator. Under the Windows type check (`nim check
  ## --os:windows` on macOS or Linux, the quick gate's point 8) they hold `\`, which a POSIX host
  ## does not read. A path that exists is returned as it is, so a native build, on any host,
  ## reads what it always did.
  if fileExists(path) or dirExists(path):
    path
  else:
    path.replace('\\', '/')

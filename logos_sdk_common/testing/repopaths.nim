## Where a suite's files are when it runs [IMPL].
##
## A suite built for a phone runs on another machine than the compiler did, and a path the compiler
## saw names nothing there. Every such path belongs to one repository. It is kept relative to that
## repository's root as compiled, and joined to the root a variable names at run time:
##
## - `LCN_REPO_ROOT`: the repository under test, which is also the suite's working directory;
## - `LCN_COMMON_ROOT`: logos-sdk-common's own files, whose helpers the suites of the packages above
##   it compile from their dependencies;
## - `LCN_SDK_NIM_ROOT`: logos-sdk-nim's own files, for the same reason.
##
## What a suite writes goes under `LCN_TMP_DIR` (`scratchBase`). With the variables unset, as on a
## desktop, every path is the compiled one. The emulator's runner (nix/test-android.sh) sets all four.
## The iOS simulator sees the compiling host's files, and its runner (nix/test-ios.sh) sets the first
## and the last.
##
## This file alone, under `tests/` and `testing/`, asks the compiler where it is: the check
## `mobile-paths` refuses `currentSourcePath` in any other.

import std/os
import ./hosttools

func dirAbove*(file: string, above: int): string =
  ## The directory `above` levels above the one that holds `file`.
  result = file.parentDir
  for _ in 1 .. above:
    result = result.parentDir

template sourceDir*(above: static int = 0): string =
  ## The directory `above` levels above the calling file's own, as the compiler saw it. For what the
  ## compiler itself reads (`passc`, `staticRead`), and for the roots below.
  dirAbove(instantiationInfo(fullPaths = true).filename, above)

proc rootAt*(variable, built: string): string =
  ## A repository's root at run time: `variable`'s value, or `built`, the root as compiled.
  result = getEnv(variable)
  if result.len == 0:
    result = built

template rootIn*(variable, built: static string): string =
  ## A repository's root: `built` while compiling, `rootAt(variable, built)` when the program runs. A
  ## `const` made from it keeps the compiled path, so a path the program opens belongs in a `let`.
  when nimvm:
    built
  else:
    rootAt(variable, built)

template repoRoot*(above: static int): string =
  ## The root of the repository under test, `above` levels above the calling file's directory: 1 in
  ## `tests/test_x.nim`, 2 in `tests/support/y.nim`. For a `let`, as `rootIn` says.
  rootAt("LCN_REPO_ROOT", dirAbove(instantiationInfo(fullPaths = true).filename, above))

proc scratchBase*(usual = getTempDir()): string =
  ## The directory a suite writes under: `LCN_TMP_DIR`, or `usual`, what it uses on a desktop. A
  ## phone without the variable takes `TMPDIR`, which Nim's `getTempDir` does not read on Android.
  result = getEnv("LCN_TMP_DIR")
  when deviceTarget:
    if result.len == 0:
      result = getEnv("TMPDIR")
  if result.len == 0:
    result = usual

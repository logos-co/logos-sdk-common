## The import roots generated Nim code names these libraries under [IMPL]: the one place they are
## spelled. And the common package's version, which `lcn-common` prints and a binding description
## records.

import std/[os, strutils]

const
  CommonImportRoot* = "logos_sdk_common/"
  SdkImportRoot* = "logos_sdk/"

func upward(path: string, levels: int): string =
  ## `path` without its last `levels` parts, its separators as the host gave them [IMPL].
  ## `parentDir` and `/` write the target's separator, so compiled with `--os:windows` on a
  ## POSIX host they name no file, and every module that imports this one evaluates
  ## `CommonVersion`.
  result = path
  for _ in 1 .. levels:
    result.setLen(max(result.rfind({'/', '\\'}), 0))

const CommonVersion* = block:
  ## [DECISIONS G433] This package's version, read from `logos_sdk_common.nimble` at compile time.
  ## `lcn-common --version` prints it, and a binding description records it (G601).
  let file = currentSourcePath().upward(3) & "/logos_sdk_common.nimble"
  var found = ""
  if fileExists(file):
    for line in staticRead(file).splitLines:
      if line.startsWith("version"):
        found = line.split('"')[1]
        break
  doAssert found.len > 0, "no version in logos_sdk_common.nimble"
  found

const SdkVersion* = CommonVersion

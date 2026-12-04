## Test cases that start a program of the host's [IMPL]: the C compiler, `nim`, `lcn-common`,
## `lcn-gen`, `lcn-conform`. A phone has none of them, so there such a case is skipped by name and
## says what it needs. The phone runners list the skipped cases, and fail a suite whose cases all were
## (tools/mobile.py).

const deviceTarget* = defined(android) or defined(ios)
  ## A suite cross-compiled for an emulator, a simulator or a device.

template skipWithout*(tool: string) =
  ## In a test body: the case is SKIPPED, for want of `tool`. The rest of the body still runs.
  mixin skip
  echo "    skipped on ", hostOS, ": needs ", tool
  skip()

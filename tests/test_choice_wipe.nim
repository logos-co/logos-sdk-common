## Erasure in choice selection (DECISIONS G276, G1073): a choice that tests a
## marked payload's scalar, or a marked map's field, leaves no copy of it.
##
## The free scan (`base/wipeaudit`) searches every block released while it is
## armed for a canary (32 random bytes per run). It sees the Nim heap only
## under orc and arc with `-d:useMalloc` (`test_choice_wipe.nims`), and not on
## Windows: there the cases skip.

import std/sysrand
import unittest2
import results
import logos_sdk_common/base/[hex, wipe, wipeaudit]
import logos_sdk_common/[cbor, commitment]

let canary = urandom(32)
let scans = wipeAuditScans()

proc hits(): int =
  ## Blocks released holding the canary since arming; the backtraces go to
  ## stderr.
  result = wipeAuditHits()
  if result > 0:
    reportWipeAudit()

proc body(source, name: string): (SchemaSet, SchemaNode) =
  let m = buildSchema("_module = \"demo_module\"\n" & source, pinnedContext()).get
  (schemaSetFor(m, pinnedContext()), m.find(name).get.body)

suite "commitment: selection in the marked scope (DECISIONS G276, G1073)":
  test "[IFC-0575] a choice that tests a marked field's value leaves no copy of it":
    if not scans:
      skip()
    else:
      # The map-field literal test on `a` encodes the value at `a` to look it
      # up among the literals: here the canary.
      let (s, n) = body("demo.t = {a: \"x\"} / {a: bstr .size 32, b: uint8}", "demo.t")
      let p = planned(s)
      var v = cborMap((cbor("a"), cbor(canary)), (cbor("b"), cbor(1'u64)))
      # The control: outside the marked scope the encoding is released as it
      # is, and the scan finds it.
      armWipeAudit(@[canary])
      check p.validates(0, n, v)
      check wipeAuditHits() > 0
      disarmWipeAudit()
      # In the marked scope: over the prepared set, then with the selector
      # built for the call.
      armWipeAudit(@[canary])
      markedScope(true):
        check p.validates(0, n, v)
        check s.validates(0, n, v)
      check hits() == 0
      disarmWipeAudit()
      wipe(v)

  test "[IFC-0575] a choice that tests a marked scalar leaves no copy of it":
    if not scans:
      skip()
    else:
      # Both arms are text, so the plan tests the scalar's literal: the value
      # is encoded to look it up. The text is the canary in hex.
      let (s, n) = body("demo.t = {v: \"x\" / tstr .size 64}", "demo.t")
      let p = planned(s)
      var text = toHex(canary)
      var v = cborMap((cbor("v"), cbor(text)))
      var pattern = newSeq[byte](text.len)
      for i, c in text:
        pattern[i] = byte(c)
      armWipeAudit(@[pattern])
      markedScope(true):
        check p.validates(0, n, v)
        check s.validates(0, n, v)
      check hits() == 0
      disarmWipeAudit()
      wipe(v)
      wipe(text)
      wipe(pattern)

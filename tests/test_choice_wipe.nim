## Erasure in choice selection and commitment (DECISIONS G276, G1073): a choice
## that tests a marked payload's scalar, or a marked map's field, leaves no copy
## of it, and nor does a commitment of a marked value.
##
## The free scan (`base/wipeaudit`) searches every block released while it is
## armed for a canary (32 random bytes per run). It sees the Nim heap only
## under orc and arc with `-d:useMalloc` (`test_choice_wipe.nims`), and not on
## Windows: there the cases skip. The last case needs no scan and runs in every
## build, so the suite always runs a case (the phone runner fails a suite that
## runs none, `tools/mobile.py`).

import std/sysrand
import unittest2
import results
import logos_sdk_common/base/[hex, wipe, wipeaudit]
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/hash/layout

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

  test "[IFC-0575] [IMPL-DECISION G1073 item 11] a compact root's lookup of a marked value leaves no copy of it":
    if not scans:
      skip()
    else:
      # A choice no planned set prepared gets its root built for the call,
      # within `RootRatio` entries an arm: past that it is compact, and each
      # value's literal is looked up among the arms' own (`compactKey`).
      var lits = "demo.e = \"x0\""
      for i in 1 ..< 10:
        lits.add(" / \"x" & $i & "\"")
      for (source, name, marked) in [
        (lits & "\ndemo.t = {a: demo.e} / {a: bstr .size 32, b: uint8}", "demo.t", 0),
        (lits & "\ndemo.u = demo.e / tstr .size 64\ndemo.t = {v: demo.u}", "demo.u", 1),
      ]:
        let (s, n) = body(source, name)
        var a = initAnalyzer()
        var work = 0
        var h: Held
        h.add(a.prepare(s, 0, n, work, 0))
        check h.compactRoots == 1
        var text = toHex(canary)
        var v =
          if marked == 0:
            cborMap((cbor("a"), cbor(canary)), (cbor("b"), cbor(1'u64)))
          else:
            cbor(text)
        var pattern = newSeq[byte](text.len)
        for i, c in text:
          pattern[i] = byte(c)
        armWipeAudit(@[canary, pattern])
        markedScope(true):
          check s.validates(0, n, v)
        check hits() == 0
        disarmWipeAudit()
        wipe(v)
        wipe(text)
        wipe(pattern)

  test "[IFC-0575] [IMPL-DECISION G1073 item 12] a call's spine lookup of a marked value leaves no copy of it":
    if not scans:
      skip()
    else:
      # Below a major-type root no step is built ahead for the call's own
      # selector: the call walks the map fields over its spines, and looks the
      # field's value up to keep the arms of its literal (`keptAt`).
      let (s, n) =
        body("demo.t = uint8 / {a: \"x\"} / {a: bstr .size 32, b: uint8}", "demo.t")
      var a = initAnalyzer()
      var work = 0
      var h: Held
      h.add(a.prepare(s, 0, n, work, 0))
      check h.steps == 1
      var v = cborMap((cbor("a"), cbor(canary)), (cbor("b"), cbor(1'u64)))
      armWipeAudit(@[canary])
      markedScope(true):
        check s.validates(0, n, v)
      check hits() == 0
      disarmWipeAudit()
      wipe(v)

suite "commitment: a commitment in the marked scope (DECISIONS G276)":
  test "[IFC-0575] committing a marked text or byte string leaves no copy of it":
    if not scans:
      skip()
    else:
      # What core's Boundary does for a payload commitment: normalize, lay out,
      # then wipe both trees. A text through 4,096 bytes is one direct object;
      # past that, chunks of 4,096, with the canary in the second. The canary
      # is in hex, 64 characters, and the byte string's is the raw 32 bytes.
      let (s, _) = body("demo.t = {v: tstr, w: bstr}", "demo.t")
      let p = planned(s)
      var hexc = toHex(canary)
      proc commit(v: CborValue) =
        var r = p.normalize(0, "demo.t", v).get
        var laid = layout(r)
        wipe(r.node)
        check laid.isOk
        wipe(laid.value)

      for (size, at) in [
        (16, 0), (64, 0), (4096, 4096 - 64), (4160, 4096), (9000, 4096)
      ]:
        let n = min(64, size)
        var text = newString(size)
        for i in 0 ..< size:
          text[i] =
            if i >= at and i < at + n:
              hexc[i - at]
            else:
              'x'
        var pattern = newSeq[byte](n)
        for i in 0 ..< n:
          pattern[i] = byte(hexc[i])
        var v = cborMap((cbor("v"), cbor(text)), (cbor("w"), cbor(canary)))
        if size == 16:
          # The control: outside the marked scope the trees are released as
          # they are, and the scan finds the text.
          armWipeAudit(@[pattern])
          commit(v)
          check wipeAuditHits() > 0
          disarmWipeAudit()
        armWipeAudit(@[pattern, canary])
        markedScope(true):
          commit(v)
        checkpoint("a text of " & $size & " bytes")
        check hits() == 0
        disarmWipeAudit()
        wipe(v)
        wipe(text)
        wipe(pattern)
      wipe(hexc)

suite "erasure: the marked scope's wipe of a value (DECISIONS G276)":
  test "[IFC-0575] [IMPL-DECISION G276] the marked scope's wipe zeroes a value's text and byte string in place":
    # No scan: the value's own storage is read before and after, so this case
    # runs under every memory manager and on Windows. `wipe` zeroes a string to
    # its capacity and then empties it, which keeps the storage (a shorter
    # length never moves it): the capacity is checked unchanged before the
    # storage is read through the pointers taken before the wipe.
    const n = 48
    var text = newString(n)
    var bytes = newSeq[byte](n)
    for i in 0 ..< n:
      text[i] = char(ord('A') + i mod 26)
      bytes[i] = byte(1 + i)
    let v = cborMap((cbor("t"), cbor(text)), (cbor("b"), cbor(bytes)))
    let (t, b) = (v.entries[0][1], v.entries[1][1])
    let tp = cast[ptr UncheckedArray[byte]](addr t.text[0])
    let bp = cast[ptr UncheckedArray[byte]](addr b.bytes[0])
    let (tc, bc) = (t.text.capacity, b.bytes.capacity)
    # Outside the marked scope, `wipeIfMarked` leaves the value as it is.
    wipeIfMarked(v)
    check t.text == text
    check b.bytes == bytes
    markedScope(true):
      wipeIfMarked(v)
    check v.entries.len == 0
    check t.text.len == 0
    check b.bytes.len == 0
    check t.text.capacity == tc
    check b.bytes.capacity == bc
    if t.text.capacity == tc and b.bytes.capacity == bc:
      var left = 0
      for i in 0 ..< n:
        if tp[i] != 0:
          inc left
        if bp[i] != 0:
          inc left
      check left == 0
    wipe(text)
    wipe(bytes)

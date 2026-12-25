## [IMPL-DECISION G1073 item 11] Choices at the INTERFACE §5.3 limits: what a
## prepared set holds, what preparing it takes, and its peak.

import std/[sequtils, strutils, times]
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/iface/accept except MaxDocumentBytes
import ./support/choicelimits

suite "commitment: prepared sets of choices at the INTERFACE §5.3 limits (DECISIONS G1073)":
  test "[IMPL-DECISION G1073] a chain of 1,500 declarations, each a choice of the next and a map: the prepared set keeps no analysis":
    # Each selector kept its choice's whole analysis for the steps past those
    # built ahead, though every step of a two-arm choice is built ahead: on
    # the Mac in release, 321 MiB for this 69 KB document (Fable's addendum
    # A3.3). A selector whose steps are all built ahead drops it. The bound is
    # checked under orc: refc scans the stack conservatively, so what it frees
    # depends on what the stack still holds (2.6 MiB on the Mac, 34 MiB on
    # Linux, debug).
    let source = declChainShape(1_500)
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let s = schemaSetFor(c.get.model, ctx)
    GC_fullCollect()
    let before = getOccupiedMem()
    let p = planned(s)
    GC_fullCollect()
    let grown = getOccupiedMem() - before
    echo "  ", source.len, " bytes: the prepared set holds ", grown div 1024, " KiB"
    when defined(gcDestructors):
      check grown < 32 * 1024 * 1024
    for (field, ok) in [("f01499", true), ("f00000", true), ("g", true), ("h", false)]:
      let x =
        encodeCbor(cborMap(@[(cbor("v"), cborMap(@[(cbor(field), cbor(7'u64))]))]))
      check p.normalizeBytes(0, "demo.go_request", x).isOk == ok

  test "[IMPL-DECISION G1073 item 11] a prepared set past its budget keeps a large root compact: B6's shape and scalar roots":
    # Each root had an outcome for each of 32,000 literals: B6's 300 choices
    # (field roots) held 1,140 MiB per copy, and 200 scalar roots 760 MiB
    # (Fable's second addendum B6; 4,150 and 515 of them, 15,795 and 1,964
    # MiB, now 33.6 and 33.1). Past `PrepareBudget`, a root over `RootRatio`
    # entries an arm keeps its arms and no table. Now about 30 and 34 MiB
    # under orc, 40 and 45 under refc: the tables inside the budget.
    let b6 = item11Shape("b6", [16_000, 300])
    let (grown, h, p) = shapeHeld(b6)
    echo "  B6, 300 choices (", b6.len, " bytes): ", grown div 1024, " KiB, ", h
    check grown < 64 * 1024 * 1024
    check h.compactRoots > 250
    check h.analyses <= h.compactRoots
    # Through a compact root: a literal of `demo.e` with `b`, of `demo.g`
    # with `c`, not the other way round, and no literal of neither.
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    proc value(at: int, x: CborValue): CborValue =
      var es: seq[CborEntry]
      for i in 0 ..< 300:
        es.add(
          (
            cbor("c" & base36(i)),
            (
              if i == at: x
              else: cborMap(@[(cbor("a"), cbor("e0")), (cbor("b"), cbor(true))])
            ),
          )
        )
      cborMap(es)

    let last = base36(15_999)
    let e = cborMap(@[(cbor("a"), cbor("e" & last)), (cbor("b"), cbor(true))])
    let g = cborMap(@[(cbor("a"), cbor("g" & last)), (cbor("c"), cbor(false))])
    let wrong = cborMap(@[(cbor("a"), cbor("g" & last)), (cbor("b"), cbor(true))])
    let neither = cborMap(@[(cbor("a"), cbor("x")), (cbor("b"), cbor(true))])
    for at in [0, 299]:
      check p.validates(0, body, value(at, e))
      check p.validates(0, body, value(at, g))
      check not p.validates(0, body, value(at, wrong))
      check not p.validates(0, body, value(at, neither))
    check p.normalize(0, "demo.go_request", value(299, g)).isOk
    let scalar = item11Shape("scalar", [16_000, 200])
    let (grown2, h2, _) = shapeHeld(scalar)
    echo "  scalar roots, 200 choices (",
      scalar.len, " bytes): ", grown2 div 1024, " KiB, ", h2
    check grown2 < 64 * 1024 * 1024
    check h2.compactRoots > 150

  test "[IMPL-DECISION G1073 item 11] arms that take any text, with or without a major-type root: no root or step past the budget holds arms x literals":
    # Fable's review of item 11's plan, shapes 1 and 2: 18,400 literals and
    # 4,600 arms `{f: tstr, g: "<n>"}`, so each literal keeps 4,601 arms.
    # Seven such choices (685 KB) held 4,568 MiB per copy, 9.3 GiB at the
    # peak; one under a major-type root, 660 MiB, 2.9 GiB at the peak. Now
    # 17 and 11 MiB.
    for (kind, numbers) in [
      ("wide", @[18_400, 4_600, 7]), ("widechild", @[18_400, 4_600, 1])
    ]:
      let source = item11Shape(kind, numbers)
      check source.len <= MaxDocumentBytes
      let (grown, h, p) = shapeHeld(source)
      echo "  ", kind, " (", source.len, " bytes): ", grown div 1024, " KiB, ", h
      check grown < 48 * 1024 * 1024
      check h.kept < 1_000_000
      let body = p.schemaSet.docs[0].find("demo.go_request").get.body
      let choices = numbers[2]
      proc value(x: CborValue): CborValue =
        var es: seq[CborEntry]
        for i in 0 ..< choices:
          es.add((cbor("c" & base36(i)), x))
        cborMap(es)

      check p.validates(0, body, value(cborMap(@[(cbor("f"), cbor("e0"))])))
      check p.validates(
        0, body, value(cborMap(@[(cbor("f"), cbor("g" & base36(9_199)))]))
      )
      check p.validates(
        0,
        body,
        value(cborMap(@[(cbor("f"), cbor("any")), (cbor("g"), cbor(base36(4_599)))])),
      )
      check not p.validates(0, body, value(cborMap(@[(cbor("f"), cbor(5'u64))])))
      check not p.validates(
        0, body, value(cborMap(@[(cbor("f"), cbor("any")), (cbor("g"), cbor("zzz"))]))
      )
      check p.validates(0, body, value(cbor(7'u64))) == (kind == "widechild")
      when peaks:
        let peak = peakOf(kind, numbers.mapIt($it).join(","))
        echo "  its peak, in a process of its own: ", peak div (1024 * 1024), " MiB"
        check peak < 256 * 1024 * 1024

  test "[IMPL-DECISION G1073 item 11] 14,400 choices of 209 tuple lengths: a large length root is compact too":
    # Fable's review of item 11's plan, shape 3: 392 MiB per copy, now 38 MiB,
    # most of it the tables inside the budget.
    let source = item11Shape("tuple", [209, 14_400])
    check source.len <= MaxDocumentBytes
    let (grown, h, p) = shapeHeld(source)
    echo "  tuples (", source.len, " bytes): ", grown div 1024, " KiB, ", h
    check grown < 64 * 1024 * 1024
    check h.compactRoots > 10_000
    # Each value against the first and the last choice alone.
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    for at in [0, 14_399]:
      var node: SchemaNode
      for f in body.fields:
        if f.name == "c" & base36(at):
          node = f.node
      require not node.isNil
      for (n, ok) in [(1, true), (208, true), (209, true), (210, false), (0, false)]:
        check p.validates(0, node, cborArray(newSeqWith(n, cbor(true)))) == ok
      check not p.validates(0, node, cbor(true))

  test "[IMPL-DECISION G1073 item 11] kept analyses: each holds only what selection reads, and none is kept where its steps are smaller":
    # Fable's review of item 11's plan, shape 4 and change 4: 1,000 choices of
    # 24 arms by reference held 1,238 MiB per copy, now 213 MiB; 5,000 small
    # choices after 40 costly ones hold 5 MiB as before (draft 1 of the plan,
    # charging steps, kept their analyses: 418 MiB for 14,000).
    let source = item11Shape("prof2", [200, 5_000, 40])
    check source.len <= MaxDocumentBytes
    let (grown, h, _) = shapeHeld(source)
    echo "  small choices (", source.len, " bytes): ", grown div 1024, " KiB, ", h
    check grown < 12 * 1024 * 1024
    check h.analyses < 100
    # No small root is compact, past the budget either: as draft 2 of the plan
    # had it, 283 of the 504 choices in our own contracts were, each with its
    # analysis kept (Fable's check of draft 2, point 1).
    check h.compactRoots == 0
    # Kept analyses without the lists only the verdict reads: 29 MiB (30 under
    # refc), and 40 with them.
    let scan = item11Shape("scan", [24, 120])
    let (grown2, h2, _) = shapeHeld(scan)
    echo "  24 arms by reference, 120 choices (",
      scan.len, " bytes): ", grown2 div 1024, " KiB, ", h2
    check grown2 < 35 * 1024 * 1024
    check h2.analyses > 100
    check h2.compactRoots == 0
    # Each arm a choice of two maps (Fable's shape 4b): a field's value over
    # both is merged once per arm, not once per choice that names it: 21 MiB
    # (22 under refc), 82 merged per choice and 28 with the verdict's lists
    # (Fable's check of draft 2, point 2; 512 choices held 649 MiB before, 111
    # now).
    let scan2 = item11Shape("scan2", [24, 80, 2])
    let (grown3, h3, _) = shapeHeld(scan2)
    echo "  24 arms of two maps, 80 choices (",
      scan2.len, " bytes): ", grown3 div 1024, " KiB, ", h3
    check grown3 < 26 * 1024 * 1024
    check h3.analyses > 60

  test "[IMPL-DECISION G1073 item 11] choices past the budget: the steps built past it and taken out again stop at `PrepareBudget`":
    # Each choice past the budget built steps up to what its analysis would
    # hold, found them not enough and took them out again: 434 choices of 32
    # arms took 21 s to prepare in Fable's sketch of draft 2, 6.3 s with the
    # allowance stopped (Fable's check of draft 2, point 3). Here 120 choices:
    # 4.3 million of such work, 15.1 million without the stop, which took some
    # 1.5 times as long. The time: 22 to 51 units, and 80.6 on the CI's arm
    # runner in release. The work counted, not the time, tells the stop
    # missing; the time bound is a ceiling.
    let source = item11Shape("scan", [32, 120])
    check source.len <= MaxDocumentBytes
    let c = acceptDocument(source, pinnedContext())
    require c.isOk
    let s = schemaSetFor(c.get.model, pinnedContext())
    let t0 = cpuTime()
    let p = planned(s)
    let took = seconds(t0)
    let h = p.held
    echo "  prepared in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 1),
      " units), ",
      h
    check h.wasted < 2 * PrepareBudget
    check took < 250.0 * unit

## [IMPL-DECISION G1073] Choices at the INTERFACE §5.3 limits: what a call that
## validates or commits a value walks, and what it keeps, within a time limit
## and a memory limit.

import std/[random, strutils, times]
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/iface/payload except MaxDocumentBytes
import ./support/choicelimits

suite "commitment: calls through choices at the INTERFACE §5.3 limits (DECISIONS G1073)":
  test "[IMPL-DECISION G1073] a message picking the last of 32,000 one-field arms: the walk keeps nothing":
    # Each step drops one arm, so the path has 31,999 steps, and the steps
    # built ahead cover a few thousand arms at most. Built per call as a step
    # each, the path cost about 5 x 10^8 arm visits and kept about 4 GB until
    # the call returned (Fable §4 item 1); the walk looks at each arm's field
    # about once and keeps nothing.
    #
    # Acceptance is timed too. The C mapping's component walk copied a node's
    # successor list on every visit, and this choice's union has 32,000: on
    # the Mac in release, acceptance took 37 s, then 0.8 s.
    let source = chainShape(32_000)
    check source.len <= MaxDocumentBytes
    let t00 = cpuTime()
    let c = acceptContractSet(source)
    let accepted = seconds(t00)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let model = c.get.primary.model
    check model.nodesOf.len <= MaxNodes
    echo "  32,000 arms accepted in ", accepted.formatFloat(ffDecimal, 3), " s"
    # 36 units at most; the old component walk took 820 in release (about
    # 510 had it slowed the unit too, as it would), and in this test 785 to
    # 930 in debug and 560 under refc.
    check accepted < 120.0 * unit
    let p = planned(c.get.schemaSet)
    let body = model.find("demo.go_request").get.body
    let before = getTotalMem()
    let t0 = cpuTime()
    # A field no arm has leads, absent at every step, to the last arm, which
    # then refuses it.
    for (field, arm) in [(31_999, 31_999), (16_000, 16_000), (0, 0), (32_000, 31_999)]:
      let x = cborMap(@[(cbor("f" & intToStr(field, 5)), cbor(7'u64))])
      check p.selectArm(0, body, x) == Opt.some(arm)
      check p.validatePath(0, body, x).isOk == (field == arm)
    let walked = seconds(t0)
    let grown = getTotalMem() - before
    echo "  four messages walked in ",
      walked.formatFloat(ffDecimal, 3), " s, memory grew by ", grown div 1024, " KiB"
    # 1.8 units at most; at 8,000 arms one message took 19 before.
    check walked < 6.0 * unit
    check grown < 64 * 1024 * 1024

  test "[IMPL-DECISION G1073] a list whose elements take different paths: what a call keeps stays within its limit":
    # Each element past the steps built ahead built one step of some 6,000
    # arms: a thousand of them kept about seven million (Fable §4 item 2).
    # A call now keeps a path of map-field steps once, as a spine; whatever it
    # keeps, steps or spines, stays within its limit, and past the limit the
    # walk keeps nothing.
    let source = chainShape(8_000)
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let p = planned(schemaSetFor(c.get.model, ctx))
    let choice = c.get.model.find("demo.go_request").get.body
    let sel = p.selectorOf(0, choice)
    require sel.isSome
    var values: seq[(CborValue, int)]
    for k in 0 ..< 1_000:
      let arm = 7_999 - k
      values.add((cborMap(@[(cbor("f" & intToStr(arm, 5)), cbor(7'u64))]), arm))
    var kept = initWalkCache()
    var small = initWalkCache(maxKept = 1_000)
    var none = initWalkCache(maxKept = 0)
    let t0 = cpuTime()
    for (x, arm) in values:
      check sel.get.select(x, kept) == Opt.some(arm)
    let elapsed = seconds(t0)
    for (x, arm) in values[0 ..< 100]:
      check sel.get.select(x, small) == Opt.some(arm)
      check sel.get.select(x, none) == Opt.some(arm)
    echo "  1,000 elements in ",
      elapsed.formatFloat(ffDecimal, 3),
      " s, ",
      kept.keptArms,
      " kept; ",
      small.keptArms,
      " and ",
      none.keptArms,
      " under limits of 1,000 and 0"
    check kept.keptArms > 0
    check kept.keptArms <= MaxKeptArms
    check small.keptArms <= 1_000
    check none.keptArms == 0
    # 0.15 units at most.
    check elapsed < 5.0 * unit

  test "[IMPL-DECISION G1073] a list whose elements each walk the 32,000-arm chain: the path is built once per call":
    # Each element past the steps built ahead walked the rest of the chain
    # again: on the Mac in release, some 7.6 ms an element, so a 10 KB request
    # took seconds and a 100 KB one more than a minute. A call now keeps the
    # path a map without the fields takes (a spine), and each element leaves
    # it at its own field.
    let source = chainListShape(32_000)
    check source.len <= MaxDocumentBytes
    let set = acceptContractSet(source)
    if set.isErr:
      checkpoint set.error
    require set.isOk
    let v = set.get.validator
    let p = plannedNow(schemaSet(set.get))
    for count in [1_100, 11_000]:
      var items: seq[CborValue]
      for i in 0 ..< count:
        items.add(cborMap(@[(cbor("f" & intToStr(31_999 - i, 5)), cbor(7'u64))]))
      let x = encodeCbor(cborMap(@[(cbor("v"), cborArray(items))]))
      let before = getTotalMem()
      let t0 = cpuTime()
      check v.checkParams("go", x).isOk
      let validated = seconds(t0)
      let t1 = cpuTime()
      check p.normalizeBytes(0, "demo.go_request", x).isOk
      let committed = seconds(t1)
      let grown = getTotalMem() - before
      echo "  ",
        count,
        " elements, ",
        x.len,
        " bytes: validated in ",
        validated.formatFloat(ffDecimal, 3),
        " s, committed in ",
        committed.formatFloat(ffDecimal, 3),
        " s, memory grew by ",
        grown div 1024,
        " KiB"
      # 0.75 and 2.6 units at most; each 1,100 elements took 360 before.
      check validated + committed < 3.0 * unit * float(count) / 1_100
      check grown < 64 * 1024 * 1024
    # Off the path: a field no arm has leads to the last arm, which refuses
    # it; a value not a map is refused at the first step.
    for bad in [
      cborMap(@[(cbor("f99999"), cbor(7'u64))]),
      cbor(7'u64),
      cborMap(@[(cbor("f00007"), cbor("seven"))]),
    ]:
      let x = encodeCbor(
        cborMap(
          @[(cbor("v"), cborArray(@[cborMap(@[(cbor("f00003"), cbor(7'u64))]), bad]))]
        )
      )
      check v.checkParams("go", x).isErr

  test "[IMPL-DECISION G1073] a list of 1,000 values through a chain of 40,000 aliases":
    # Validation compared each reference with every earlier one since the
    # last container, and commitment followed the chain for every node: on
    # the Mac in release, 10 values took 5.3 s to validate (Fable §4 item 6).
    # The prepared set records where each chain ends.
    let source = aliasShape(40_000)
    check source.len <= MaxDocumentBytes
    let set = acceptContractSet(source)
    if set.isErr:
      checkpoint set.error
    require set.isOk
    check set.get.primary.model.nodesOf.len <= MaxNodes
    let v = set.get.validator
    let p = plannedNow(schemaSet(set.get))
    var items: seq[CborValue]
    for i in 0 ..< 1_000:
      items.add(cbor(uint64(i)))
    let x = encodeCbor(cborMap(@[(cbor("v"), cborArray(items))]))
    let t0 = cpuTime()
    check v.checkParams("go", x).isOk
    let validated = seconds(t0)
    let t1 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", x).isOk
    let committed = seconds(t1)
    echo "  ",
      source.len,
      " bytes: 1,000 values validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # 0.02 units at most; some 12,000 before.
    check validated + committed < 2.0 * unit

  test "[IMPL-DECISION G1073] a list whose elements each take their own chain of small spines: what a call keeps stays within its limit in memory too":
    # A spine of a few arms takes about 2 KB but counted a few units, so a
    # call could keep half a million of them (Fable's addendum A3.2). On the
    # Mac in release, this list of 0.9 MB kept 76 MB; each kept step and spine
    # now counts `KeptOverhead` units besides its lists.
    let ctx = pinnedContext()
    let c = acceptDocument(spineShape(14), ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let s = schemaSetFor(c.get.model, ctx)
    let choice = c.get.model.find("demo.go_request").get.body
    # As for a choice no planned set prepared: only the first step built.
    var a = initAnalyzer()
    var work = 0
    let sel = a.prepare(s, 0, choice, work, 0)
    require sel.verdict == vValid
    var r = initRand(430)
    var values: seq[CborValue]
    var bytes = 0
    for _ in 0 ..< 42_000:
      var es: seq[CborEntry]
      for k in 0 ..< 14:
        if r.rand(3) == 0:
          es.add((cbor("y" & intToStr(k, 2)), cbor(uint64(r.rand(1)))))
      es.add((cbor("z"), cbor(uint64(r.rand(14)))))
      let v = cborMap(es)
      bytes += encodeCbor(v).len
      values.add(v)
    let before = getOccupiedMem()
    let t0 = cpuTime()
    var cache = initWalkCache()
    var found = 0
    for v in values:
      if sel.select(v, cache).isSome:
        inc found
    let elapsed = seconds(t0)
    let grown = getOccupiedMem() - before
    echo "  ",
      values.len,
      " values (",
      bytes,
      " bytes) in ",
      elapsed.formatFloat(ffDecimal, 3),
      " s: ",
      found,
      " selected, ",
      cache.keptArms,
      " kept, the cache holds ",
      grown div 1024,
      " KiB"
    check bytes > 900_000
    check cache.keptArms <= MaxKeptArms
    check grown < 32 * 1024 * 1024
    # 12 units at most.
    check elapsed < 36.0 * unit
    # The arm with `z: 103` for a value with y03, and the one with `z: 14` for
    # a value with z alone.
    proc armWith(z: uint64): int =
      for i, arm in choice.arms:
        for f in arm.fields:
          if f.name == "z" and
              encodeCbor(literalValue(f.node.literal)) == encodeCbor(cbor(z)):
            return i
      -1

    check sel.select(
      cborMap(@[(cbor("y03"), cbor(1'u64)), (cbor("z"), cbor(103'u64))]), cache
    ) == Opt.some(armWith(103))
    check sel.select(cborMap(@[(cbor("z"), cbor(14'u64))]), cache) ==
      Opt.some(armWith(14))

  test "[IMPL-DECISION G1073] a list of values outside a 33,500-literal enumeration with one arm open: the other outcome is collected once":
    # A kept path stores no literals of its steps (Fable's addendum A3.1), so
    # each element that is none of them collected every arm's literals again
    # where an arm is open: 1.6 x 10^7 for each element of this list, 0.37 s
    # on the Mac in release (Fable's second addendum B3; 0.2 s an element
    # when the arms name `demo.e` itself, whose closure is now read once).
    # The arms the other outcome keeps are stored with the step the first
    # time.
    let source = openArmShape(1_800, 490, 33_500)
    check source.len <= MaxDocumentBytes
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let p = plannedNow(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    var items: seq[CborValue]
    for i in 0 ..< 1_000:
      items.add(
        cborMap(@[(cbor("b"), cbor("zzz")), (cbor("g"), cbor(uint64(i mod 256)))])
      )
    let x = cborMap(@[(cbor("v"), cborArray(items))])
    let t0 = cpuTime()
    check p.validates(0, body, x)
    let validated = seconds(t0)
    let t1 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", encodeCbor(x)).isOk
    let committed = seconds(t1)
    echo "  1,000 elements validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # 26 units at most; 100 elements took 450 before.
    check validated + committed < 80.0 * unit
    for (v, ok) in [
      (cborMap(@[(cbor("b"), cbor(33_499'u64)), (cbor("f00489"), cbor(1'u64))]), true),
      (cborMap(@[(cbor("b"), cbor(7'u64)), (cbor("h"), cbor(1'u64))]), true),
      (cborMap(@[(cbor("b"), cbor("zzz")), (cbor("h"), cbor(1'u64))]), false),
      (cborMap(@[(cbor("b"), cbor(33_500'u64)), (cbor("f00489"), cbor(1'u64))]), false),
    ]:
      check p.validates(0, body, cborMap(@[(cbor("v"), cborArray(@[v]))])) == ok

  test "[IMPL-DECISION G1073] a list whose choice has only its major-type root built ahead: a call walks the map-field steps below it, it never builds them":
    # Past the root, a call built the map-field step at `f` for each element
    # and dropped it again, too large for its cache: it lists every text arm
    # for every literal. In Fable's item 11 review (18,400 literals and 4,600
    # text arms), a 6-byte element took 3.4 s and four took 14.1 s, with some
    # 2.4 GB at the peak. A call now walks the map fields, as it already did
    # below a map-field step.
    let source = anyTextShape(3_000, 1_000)
    check source.len <= MaxDocumentBytes
    let ctx = pinnedContext()
    let c = acceptDocument(source, ctx)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    let p = plannedNow(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    let elements = @[
      cborMap(@[(cbor("f"), cbor("e7"))]),
      cborMap(@[(cbor("f"), cbor("g1499"))]),
      cborMap(@[(cbor("f"), cbor("free")), (cbor("g"), cbor("k0999"))]),
      cborMap(@[(cbor("f"), cbor("e0")), (cbor("g"), cbor("k0000"))]),
      cbor(7'u64),
      cborMap(@[(cbor("f"), cbor("g3")), (cbor("g"), cbor("k0500"))]),
      cborMap(@[(cbor("f"), cbor("g0"))]),
      cborMap(@[(cbor("f"), cbor("e1")), (cbor("g"), cbor("k0001"))]),
    ]
    let x = cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(elements))])
    let t0 = cpuTime()
    check p.validates(0, body, x)
    let validated = seconds(t0)
    let t1 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", encodeCbor(x)).isOk
    let committed = seconds(t1)
    echo "  8 elements validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # Each element took some 0.1 s before (about 3 units); now well under one.
    check validated + committed < 2.0 * unit
    # A literal neither enumeration has, with no `g`; a `g` no arm has; a
    # value of no arm's type.
    for (v, ok) in [
      (cborMap(@[(cbor("f"), cbor("other"))]), false),
      (cborMap(@[(cbor("f"), cbor("e7")), (cbor("g"), cbor("k5000"))]), false),
      (cbor("e7"), false),
      (cborMap(@[(cbor("f"), cbor("e2999"))]), false),
      (cborMap(@[(cbor("f"), cbor("e1499"))]), true),
    ]:
      check p.validates(
        0, body, cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(@[v]))])
      ) == ok

  test "[IMPL-DECISION G1073 item 12] a list of 20,000 elements through 4,000 one-literal arms: each element looks its arm up once":
    # The walk that replaced building a map-field step per call (item 12)
    # looked for another test, then collected the arms' values, at every
    # element: 100,000 elements over 12,000 arms took 52 s, against 1.4 s in
    # v0.1.13 (Fable's check of item 11's draft 2, point 4). A call now looks
    # for its spine first and keeps each literal's arms: each element costs a
    # lookup, and the first element of each literal a pass over the arms. Here
    # 500 of the literals, each in 40 elements.
    #
    # Each time is the least of three, and the bound is in a reference of the
    # test's own: the same 20,000 elements, 500 literals too, through a choice
    # of 1,000 such arms, which the old walk never took (1.6 units in release
    # with the fix and before it). A machine slows that walk with this one.
    # In units of the suite's reference a single time moved far more: from
    # 1.6 to 13.8 on the Mac, its iOS simulator and x86 Linux, and 16.6 on
    # the CI's arm runner in release, beside a build. Against the reference,
    # on x86 Linux, it takes 2.4 to 2.7 times it in release, 2.8 to 3.0 in
    # debug, 1.6 under refc, 2.7 to 2.8 under asan, 3.8 under tsan and 2.6
    # under msan; the old walk took 126 times it in release (179 units), and
    # each half of the fix alone 56 to 63 times (without the spine first, or
    # without the literals kept). The bound, 15, holds even if the arm runner
    # had slowed only the pass over the arms, which would put it near 12. The
    # bound in units, three times the arm runner's 16.6, fails the test if
    # the reference were ever slow too. The reference's choices are built
    # ahead within the set's budget, the test's are walked per call, and
    # `held` keeps it so: a reference walked too would follow the walk
    # (Fable's review of this bound).
    proc tagList(arms, stride: int): (PlannedSet, SchemaNode, CborValue) =
      ## The shape of `arms` arms and a list of 20,000 elements: every 50th a
      ## number, the rest 500 literals `stride` arms apart.
      let c = acceptDocument(item11Shape("tag", [arms]), pinnedContext())
      doAssert c.isOk
      let p = planned(schemaSetFor(c.get.model, pinnedContext()))
      var es: seq[CborValue]
      for i in 0 ..< 20_000:
        es.add(
          if i mod 50 == 49:
            cbor(7'u64)
          else:
            cborMap(@[(cbor("f"), cbor("b" & base36((i * 7919) mod 500 * stride)))])
        )
      # The node identities a first normalization fills are not this test's.
      doAssert p.normalize(
        0,
        "demo.go_request",
        cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray())]),
      ).isOk
      (
        p,
        p.schemaSet.docs[0].find("demo.go_request").get.body,
        cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(es))]),
      )

    proc leastOfThree(p: PlannedSet, body: SchemaNode, x: CborValue): float =
      ## The least of three processor times to validate `x` and normalize its
      ## encoding.
      let bytes = encodeCbor(x)
      result = Inf
      for _ in 0 ..< 3:
        let t0 = cpuTime()
        let ok =
          p.validates(0, body, x) and p.normalizeBytes(0, "demo.go_request", bytes).isOk
        let took = seconds(t0)
        doAssert ok
        result = min(result, took)

    let (p, body, x) = tagList(4_000, 8)
    check p.held.analyses > 0
    let took = leastOfThree(p, body, x)
    let reference = block:
      let (q, qbody, y) = tagList(1_000, 2)
      check q.held.analyses == 0
      leastOfThree(q, qbody, y)
    echo "  ",
      encodeCbor(x).len,
      " bytes validated and normalized in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 1),
      " units), ",
      (took / reference).formatFloat(ffDecimal, 2),
      " times the reference (",
      reference.formatFloat(ffDecimal, 3),
      " s)"
    check took < 15.0 * reference
    check took < 50.0 * unit
    # A literal no arm has, and one of the other choice's.
    for (e, ok) in [
      (cborMap(@[(cbor("f"), cbor("b" & base36(3_999)))]), true),
      (cborMap(@[(cbor("f"), cbor("b" & base36(4_000)))]), false),
      (cborMap(@[(cbor("f"), cbor("a0"))]), false),
    ]:
      check p.validates(
        0, body, cborMap(@[(cbor("v"), cborArray()), (cbor("w"), cborArray(@[e, e]))])
      ) == ok

  test "[IMPL-DECISION G1073 item 12] a literal step a call builds past its limit is kept: 1,000 elements in the 30th list":
    # A step a call built was kept only while its tables fitted the call's
    # limit, which charges 16 entries an outcome since item 12's follow-up;
    # past it, each element of a list built the step again (Fable's v0.1.14
    # review): 1,000 elements took 1.4 s here and 8.1 s over 10,000
    # literals, against 49 ms and 53 ms in v0.1.13 (the Mac, release). A
    # call now keeps every step it builds, compact past its limit, as a root.
    # Here 35.5 units before; now at most 0.76, and 1.52 on the CI's arm
    # runner in release (a single time, beside a build). The least of three
    # is bound at five.
    let source = item11Shape("callstep", [2_000, 30])
    let c = acceptDocument(source, pinnedContext())
    require c.isOk
    let p = planned(schemaSetFor(c.get.model, pinnedContext()))
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    proc value(last: openArray[CborValue]): CborValue =
      var es = @[(cbor("a"), cborArray()), (cbor("a2"), cborArray())]
      for i in 0 ..< 29:
        es.add((cbor("c" & base36(i)), cborArray(@[cbor("l0")])))
      es.add((cbor("ct"), cborArray(@last)))
      cborMap(es)

    var xs: seq[CborValue]
    for i in 0 ..< 1_000:
      xs.add(cbor("l" & base36((i * 37) mod 2_000)))
    let x = value(xs)
    check p.normalize(0, "demo.go_request", value([])).isOk # identities filled
    var took = Inf
    for _ in 0 ..< 3:
      let t0 = cpuTime()
      check p.validates(0, body, x)
      took = min(took, seconds(t0))
    echo "  ",
      encodeCbor(x).len,
      " bytes validated in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 2),
      " units)"
    check took < 5.0 * unit
    # Each arm of the last list's choice, and a literal neither enumeration has.
    for (e, ok) in [
      (cbor("l" & base36(1_999)), true),
      (cbor("k" & base36(1_999)), true),
      (cborMap(@[(cbor("xt"), cbor(7'u64))]), true),
      (cbor("l" & base36(2_000)), false),
      (cbor("k0x"), false),
    ]:
      check p.validates(0, body, value([cbor("l1"), e, cbor("k1")])) == ok

  test "[IMPL-DECISION G1073 item 13] a map of 14,400 fields: each key of a value is looked up once":
    # Validation looked each field up among the value's entries, and each
    # entry among the schema's fields: 14,400 fields took 3.5 s to validate and
    # 60,000 68 s, as many units as a field's square (Fable's answer on the
    # tuple shape). Each key is now looked up by halves, once. Here 283 units
    # before; now at most 0.82, and 2.22 on the CI's arm runner in release (a
    # single time, beside a build). The least of three is bound at seven.
    var fs: seq[string]
    for i in 0 ..< 14_400:
      fs.add("c" & base36(i) & ": bool")
    let source = Head & request(fs)
    check source.len <= MaxDocumentBytes
    let c = acceptDocument(source, pinnedContext())
    require c.isOk
    let p = planned(schemaSetFor(c.get.model, pinnedContext()))
    let body = p.schemaSet.docs[0].find("demo.go_request").get.body
    proc value(extra: openArray[CborEntry] = [], skip = -1): CborValue =
      var es: seq[CborEntry]
      for i in 0 ..< 14_400:
        if i != skip:
          es.add((cbor("c" & base36(i)), cbor(i mod 2 == 0)))
      es.add(@extra)
      cborMap(es)

    let x = value()
    let bytes = encodeCbor(x)
    check p.normalize(0, "demo.go_request", cborMap()).isErr # identities filled
    var took = Inf
    for _ in 0 ..< 3:
      let t0 = cpuTime()
      check p.validates(0, body, x)
      check p.normalizeBytes(0, "demo.go_request", bytes).isOk
      # A key the map does not have, after all of its own; a required field
      # missing, the last one.
      check not p.validates(0, body, value([(cbor("zz"), cbor(true))]))
      check not p.validates(0, body, value(skip = 14_399))
      check p.normalize(0, "demo.go_request", value(skip = 14_399)).isErr
      took = min(took, seconds(t0))
    echo "  ",
      bytes.len,
      " bytes, validated and normalized in ",
      took.formatFloat(ffDecimal, 3),
      " s (",
      (took / unit).formatFloat(ffDecimal, 2),
      " units)"
    check took < 7.0 * unit

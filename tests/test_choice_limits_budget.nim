## [IMPL-DECISION G1073] Choices at the INTERFACE §5.3 limits: one budget for a
## document's whole choice analysis, each document accepted or refused within a
## time limit and a memory limit.

import std/[strutils, times]
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/iface/accept except MaxDocumentBytes
import ./support/choicelimits

suite "commitment: the budget of a document's choices at the INTERFACE §5.3 limits (DECISIONS G1073)":
  # [IMPL-DECISION G1073] One budget for a document's whole choice analysis
  # (Fable's addendum A3.1): valid shapes within §5.3 held gigabytes or took
  # minutes to an hour to accept when only the rare search was bounded.

  test "[IMPL-DECISION G1073] 16,000 arms with a field of 33,500 literals each: accepted, and a list walks it once":
    # Every field's literals over every arm were built ahead (5.4 x 10^8 ids):
    # on the Mac in release, acceptance took 48.8 s and 6.0 GiB. They are built
    # now only when a rare pair asks, and refinement reads a field's literals
    # only where two arms have it. Each element of a list paid for the
    # enumeration at every step of its path; the path's steps now keep no
    # literals, so the call keeps the path once. The C mapping is the next
    # test's.
    let source = enumFieldShape(16_000, 33_500)
    check source.len <= MaxDocumentBytes
    let ctx = pinnedContext()
    let before = getTotalMem()
    let t0 = cpuTime()
    let c = acceptDocument(source, ctx)
    let accepted = seconds(t0)
    let grown = getTotalMem() - before
    if c.isErr:
      checkpoint c.error
    require c.isOk
    check c.get.model.nodesOf.len <= MaxNodes
    echo "  ",
      source.len,
      " bytes accepted in ",
      accepted.formatFloat(ffDecimal, 3),
      " s, memory grew by ",
      grown div 1024,
      " KiB"
    # 8.6 units at most, and 12.6 on the CI's arm runner in release; 1,080
    # before.
    check accepted < 40.0 * unit
    check grown < 256 * 1024 * 1024
    let p = plannedNow(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    var items: seq[CborValue]
    for i in 0 ..< 1_100:
      items.add(cborMap(@[(cbor("f" & intToStr(15_999 - i, 5)), cbor(uint64(i)))]))
    let x = cborMap(@[(cbor("v"), cborArray(items))])
    let t1 = cpuTime()
    check p.validates(0, body, x)
    let validated = seconds(t1)
    let t2 = cpuTime()
    check p.normalizeBytes(0, "demo.go_request", encodeCbor(x)).isOk
    let committed = seconds(t2)
    echo "  1,100 elements validated in ",
      validated.formatFloat(ffDecimal, 3),
      " s, committed in ",
      committed.formatFloat(ffDecimal, 3),
      " s"
    # 0.5 units at most.
    check validated + committed < 3.0 * unit
    let bad = cborMap(
      @[(cbor("v"), cborArray(@[cborMap(@[(cbor("f00009"), cbor(40_000'u64))])]))]
    )
    check not p.validates(0, body, bad)

  test "[IMPL-DECISION G1073] the same 16,000 arms as a contract set, its C mapping included: accepted":
    # Found with Fable's addendum A3.1's first shape, older than G1073: the C
    # mapping's ordering copied a definition for each member that names it,
    # and each of the 16,000 arms names the 33,500-literal choice. On the Mac
    # in release a contract set took 45 s to accept; the ordering now reads
    # which definitions have forward typedefs from a set built once.
    let source = enumFieldShape(16_000, 33_500)
    let before = getTotalMem()
    let t0 = cpuTime()
    let c = acceptContractSet(source)
    let accepted = seconds(t0)
    let grown = getTotalMem() - before
    if c.isErr:
      checkpoint c.error
    require c.isOk
    echo "  ",
      source.len,
      " bytes accepted with the C mapping in ",
      accepted.formatFloat(ffDecimal, 3),
      " s, memory grew by ",
      grown div 1024,
      " KiB"
    # 27 units at most, and 44.1 on the CI's arm runner in release; the old
    # ordering took 1,000 in release, and in this test 632 to 1,810 in debug
    # and 830 under refc.
    check accepted < 140.0 * unit
    check grown < 512 * 1024 * 1024

  test "[IMPL-DECISION G1073] 10,900 arms that share a 21,900-literal enumeration: refused within the budget":
    # 5.9 x 10^7 pairs each merged the enumeration's list, and refinement held
    # every arm's keys for it: on the Mac in release, a quarter of the shape
    # took 70 s and the whole one more than 300 s and 3.7 GiB.
    let source = sharedEnumShape(10_900, 21_900)
    check source.count(':') + source.count('{') + 21_900 < MaxNodes
    let before = getTotalMem()
    # 56 units at most; a quarter of the shape took 1,560 before.
    refusedWithin(source, "needs more than " & searchBounds, 180.0)
    let grown = getTotalMem() - before
    echo "  memory grew by ", grown div 1024, " KiB"
    check grown < 512 * 1024 * 1024

  test "[IMPL-DECISION G1073] a chain of 16,000 declarations, each a choice of the next and a map: refused within the budget":
    # Each choice's first arm reaches every later map, so the closures list
    # 1.3 x 10^8 maps: on the Mac in release, a quarter of the chain took
    # 18 s to accept, half of it 79 s and 855 MiB, the whole more than 300 s.
    let source = declChainShape(16_000)
    check source.len <= MaxDocumentBytes
    let before = getTotalMem()
    # 237 units at most, and 299 on the CI's arm runner in release; half the
    # chain took 1,760 before, the whole more than 6,700.
    refusedWithin(source, "needs more than " & searchBounds, 900.0)
    let grown = getTotalMem() - before
    echo "  memory grew by ", grown div 1024, " KiB"
    check grown < 256 * 1024 * 1024

  test "[IMPL-DECISION G1073] the document whose two loose arms tie 13,000 arms into one block: still accepted":
    # 8.4 x 10^7 pairs, each a unit of work: about two thirds of the budget.
    # The arms' required fields are looked up first, so a pair of a loose arm
    # and another is one lookup, not a walk over 13,000 fields.
    var source =
      "_module = \"demo_module\"\n\ndemo.go_response = {}\n\ndemo.go_request =\n"
    for i in 0 ..< 13_000:
      source.add(if i == 0: "  {" else: "  / {")
      source.add(" f" & intToStr(i, 5) & ": uint8, ? z: bool }\n")
    for (z, own, other) in [("true", "y", "w"), ("false", "w", "y")]:
      source.add("  / { z: " & z & ", " & own & ": uint8, ? " & other & ": uint8")
      for i in 0 ..< 13_000:
        source.add(", ? f" & intToStr(i, 5) & ": uint8")
      source.add(" }\n")
    check source.len <= MaxDocumentBytes
    let t0 = cpuTime()
    let set = acceptContractSet(source)
    let accepted = seconds(t0)
    if set.isErr:
      checkpoint set.error
    check set.isOk
    echo "  ",
      source.len, " bytes accepted in ", accepted.formatFloat(ffDecimal, 3), " s"
    # 213 units at most, and 303 on the CI's arm runner in release. The guard
    # against a pair walk without the lookup of required fields is the
    # budget, not this bound: each of the 26,000 pairs with a loose arm would
    # walk some 13,000 fields at a unit each, about 3.4 x 10^8 units against
    # 2^27, and the document would be refused on any machine. The bound is a
    # ceiling; it does not tell apart a walk that charges nothing, as the old
    # one did (G1073 item 3: 460 units of time in release, 4.6 times what this
    # document takes now).
    check accepted < 920.0 * unit

  test "[IMPL-DECISION G1073] a union of 200 tagged maps, an arm of 500 choices: accepted":
    # Each choice merged a field's values over the union's maps one map at a
    # time and held every union: a field of 200 maps cost 20,000 entries, and
    # each `tstr` was listed once per map. From 205 choices (21 KB) the
    # document was refused (Fable's second addendum B2). A field's values are
    # now gathered once, and a closure lists one `tstr`.
    let source = taggedUnionShape(200, 500)
    let ctx = pinnedContext()
    let t0 = cpuTime()
    let c = acceptDocument(source, ctx)
    let accepted = seconds(t0)
    if c.isErr:
      checkpoint c.error
    require c.isOk
    echo "  ",
      source.len, " bytes accepted in ", accepted.formatFloat(ffDecimal, 3), " s"
    # 4.9 units at most.
    check accepted < 15.0 * unit
    let p = planned(schemaSetFor(c.get.model, ctx))
    let body = c.get.model.find("demo.go_request").get.body
    var es: seq[CborEntry]
    for i in 0 ..< 500:
      let v =
        if i mod 2 == 0:
          cborMap(
            @[
              (cbor("kind"), cbor("k" & $(i mod 200))),
              (cbor("p0"), cbor("a")),
              (cbor("p1"), cbor("b")),
              (cbor("p2"), cbor("c")),
            ]
          )
        else:
          cborMap(@[(cbor("status"), cbor("unavailable")), (cbor("code"), cbor("x"))])
      es.add((cbor("f" & intToStr(i, 5)), v))
    check p.validates(0, body, cborMap(es))
    es[0][1] = cborMap(@[(cbor("kind"), cbor("k200")), (cbor("p0"), cbor("a"))])
    check not p.validates(0, body, cborMap(es))
    es[0][1] = cborMap(@[(cbor("status"), cbor("unavailable"))])
    check not p.validates(0, body, cborMap(es))

  test "[IMPL-DECISION G1073] 1,300 maps with their own text sizes against 4,500 text literals: refused within the budget":
    # The budget counted the literals two arms' values were asked about, not
    # the primitives each was tried against: this 443 KB document was
    # accepted within it after 6.4 x 10^10 checks, 440 s on the Mac in
    # release (Fable's second addendum B4). Each literal now counts one unit
    # for each primitive too.
    let source = primitiveShape(4_500, 1_299, 2_200)
    check source.len <= MaxDocumentBytes
    let before = getTotalMem()
    # 74 units at most; accepted after 9,800 before.
    refusedWithin(source, "needs more than " & searchBounds, 230.0)
    let grown = getTotalMem() - before
    echo "  memory grew by ", grown div 1024, " KiB"
    check grown < 512 * 1024 * 1024

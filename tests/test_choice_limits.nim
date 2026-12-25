## [IMPL-DECISION G1073] Choices at the INTERFACE §5.3 limits (a 1 MiB document,
## 65,536 schema nodes), each accepted, prepared, validated and refused by
## `describe` within a time limit. Audit 430's CM-02 shape (every pair of arms
## told apart by a field one lacks and the other requires) took 43 s to accept
## at 18 arms with the plan tree, and twice as long per further arm.
## `test_choice_limits_budget`, `_calls` and `_prepared` hold the other shapes.

import std/strutils
import unittest2
import logos_sdk_common/[cbor, commitment]
import logos_sdk_common/commitment/selection
import logos_sdk_common/iface/accept
import ./support/choicelimits

suite "commitment: choices at the INTERFACE §5.3 limits (DECISIONS G1073)":
  test "[IMPL-DECISION G1073] audit 430's CM-02 contract, 51 arms: the most one group holds in 65,536 nodes":
    let src = scanShape(1, 51)
    var values: seq[CborValue]
    for arm in [0, 1, 25, 50]:
      values.add(scanValue(1, 51, 0, arm))
    # 72 units at most; the plan tree took 43 s at 18 arms, twice as long for
    # each further arm.
    atLimits(src, values, "demo.go_request []", 300.0)

  test "[IMPL-DECISION G1073] audit 430's CM-02 contract, 64 arms in two groups of 32":
    let src = scanShape(2, 32)
    var values: seq[CborValue]
    for g in 0 .. 1:
      for arm in [0, 17, 31]:
        values.add(scanValue(2, 32, g, arm))
    # 39 units at most.
    atLimits(src, values, "demo.go_request []", 120.0)

  test "[IMPL-DECISION G1073] a choice of 30,000 text literals":
    let values =
      [cborMap(@[(cbor("c"), cbor("l0"))]), cborMap(@[(cbor("c"), cbor("l29999"))])]
    # 20 units at most.
    atLimits(literalShape(30_000), values, "demo.color []", 60.0)

  test "[IMPL-DECISION G1073] a choice of 5,000 maps with a kind literal":
    # 85 units at most.
    atLimits(
      kindShape(5_000),
      [kindValue(0), kindValue(2_500), kindValue(4_999)],
      "demo.go_request []",
      260.0,
    )

  test "[IMPL-DECISION G1073] the rare shape in audit 430's CM-02 contract: refused past 65,536 arm sets":
    # 97 units at most.
    refusedWithin(rareShape(50), "needs more than " & searchBounds, 300.0)
    # Without the rare shape the same order of tests is decided pair by pair.
    let plain = acceptContractSet(scanShape(1, 51, paired = true))
    if plain.isErr:
      checkpoint plain.error
    check plain.isOk

  test "[IMPL-DECISION G1073] a rare shape whose every step is costly: refused past 2^27 units of search work":
    let source = workShape(4_600)
    # Within the §5.3 limits: a node per field and per map, and the choice.
    check source.count(':') + source.count('{') + 1 < MaxNodes
    # 52 units at most.
    refusedWithin(source, "needs more than " & searchBounds, 160.0)

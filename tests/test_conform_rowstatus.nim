## Tests for `testing/conform/rowstatus`: how lcn-conform's `route_refusal`
## row picks its status [IMPL; Fable's conform-route-refusal code review, R2].

import unittest2
import logos_sdk_common/testing/conform/rowstatus

suite "lcn-conform: route_refusal's status (R2) [IMPL]":
  test "a failed check fails the row, whatever else holds":
    for asked in [false, true]:
      check refusalStatus(asked, called = 3, declared = 3, failures = 1) == rsFail
      check refusalStatus(asked, called = 0, declared = 3, failures = 2) == rsFail
      check refusalStatus(asked, called = 0, declared = 0, failures = 1) == rsFail

  test "a module that had not asked is not applicable, never a pass":
    check refusalStatus(false, called = 0, declared = 0, failures = 0) == rsSkip
    check refusalStatus(false, called = 0, declared = 3, failures = 0) == rsSkip
    check refusalStatus(false, called = 3, declared = 3, failures = 0) == rsSkip

  test "a module that asked, with methods left unchecked, is PARTIAL":
    check refusalStatus(true, called = 0, declared = 3, failures = 0) == rsPartial
    check refusalStatus(true, called = 2, declared = 3, failures = 0) == rsPartial
    check $rsPartial == "PARTIAL"

  test "a module that asked, every method checked, passes; a lifecycle-only one too":
    check refusalStatus(true, called = 3, declared = 3, failures = 0) == rsPass
    check refusalStatus(true, called = 0, declared = 0, failures = 0) == rsPass

  test "a module that asked, with no count of its methods, fails, not 0 of 0; control: a count of 0/0 passes (N2)":
    check refusalStatus(true, called = 0, declared = 0, failures = 0, counted = false) ==
      rsFail
    check refusalStatus(true, called = 0, declared = 0, failures = 0, counted = true) ==
      rsPass
    # not asked: the count is not read
    check refusalStatus(false, called = 0, declared = 0, failures = 0, counted = false) ==
      rsSkip

  test "the methods line is `called/declared`, nothing else (N2)":
    check methodsCount("1/1") == (true, 1, 1)
    check methodsCount("0/3") == (true, 0, 3)
    check methodsCount("0/0") == (true, 0, 0)
    check methodsCount("12/40") == (true, 12, 40)
    for bad in ["", "1", "1/", "/1", "a/b", "1/1x", "1/1/1", " 1/1", "4/3", "-1/3"]:
      checkpoint bad
      check not methodsCount(bad).counted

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

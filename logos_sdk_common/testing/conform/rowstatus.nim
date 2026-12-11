## lcn-conform's row statuses, and how `route_refusal` picks one [IMPL; Fable's
## conform-route-refusal code review, R2]. Nothing here is POSIX-bound, so the
## decision is tested on its own (`tests/test_conform_rowstatus.nim`); the
## runner (`runner.nim`) re-exports it.

{.push raises: [], gcsafe.}

type RowStatus* = enum
  rsPass = "PASS"
  rsFail = "FAIL"
  rsSkip = "SKIP"
  rsPartial = "PARTIAL"
    ## passed what it checked, but checked less than the row covers; it does
    ## not fail the run

func refusalStatus*(asked: bool, called, declared, failures: int): RowStatus =
  ## `route_refusal`'s status:
  ## - FAIL on any failed check;
  ## - SKIP, "not applicable", when the module made no route request within
  ##   the row's first wait (`asked` false);
  ## - PARTIAL when it asked, but checks 2 and 3 called fewer than all its
  ##   `declared` methods (`called`): the others had no valid vector;
  ## - PASS otherwise, a lifecycle-only module (none declared) included.
  if failures > 0:
    rsFail
  elif not asked:
    rsSkip
  elif called < declared:
    rsPartial
  else:
    rsPass

{.pop.}

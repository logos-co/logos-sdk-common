## lcn-conform's row statuses, and how `route_refusal` picks one [IMPL; Fable's
## conform-route-refusal code review, R2]. Nothing here is POSIX-bound, so the
## decision is tested on its own (`tests/test_conform_rowstatus.nim`); the
## runner (`runner.nim`) re-exports it.

{.push raises: [], gcsafe.}

import std/parseutils

type RowStatus* = enum
  rsPass = "PASS"
  rsFail = "FAIL"
  rsSkip = "SKIP"
  rsPartial = "PARTIAL"
    ## passed what it checked, but checked less than the row covers; it does
    ## not fail the run

func refusalStatus*(
    asked: bool, called, declared, failures: int, counted = true
): RowStatus =
  ## `route_refusal`'s status:
  ## - FAIL on any failed check;
  ## - SKIP, "not applicable", when the module made no route request within
  ##   the row's first wait (`asked` false);
  ## - FAIL when it asked, but the row has no count of the methods checks 2
  ##   and 3 called (`counted` false): no count is not 0 of 0 (Fable's
  ##   round review, N2);
  ## - PARTIAL when it asked, but checks 2 and 3 called fewer than all its
  ##   `declared` methods (`called`): the others had no valid vector;
  ## - PASS otherwise, a lifecycle-only module (none declared) included.
  if failures > 0:
    rsFail
  elif not asked:
    rsSkip
  elif not counted:
    rsFail
  elif called < declared:
    rsPartial
  else:
    rsPass

func methodsCount*(text: string): tuple[counted: bool, called, declared: int] =
  ## The row child's methods line after its marker, `called/declared`;
  ## `counted` is false for anything else, `called` above `declared`
  ## included. (`parseSaturatedNatural` never raises.)
  var called, declared: int
  let a = parseSaturatedNatural(text, called)
  if a == 0 or a >= text.len or text[a] != '/':
    return (false, 0, 0)
  let b = parseSaturatedNatural(text, declared, a + 1)
  if b == 0 or a + 1 + b != text.len or called > declared:
    return (false, 0, 0)
  (true, called, declared)

{.pop.}

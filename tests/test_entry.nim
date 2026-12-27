## Unit tests for `logos_sdk_common/base/entry.nim`: a thread C started, whose
## first use of this program's Nim runtime is the entry under test.

import std/[atomics, strutils]
import unittest2
import logos_sdk_common/abi/cstatus
import logos_sdk_common/base/[entry, perthread]

{.compile: "support/cthread.c".}

when not defined(windows): # where MinGW would need a library for it
  # The compiler then keeps arrays above a local whose address is taken: the
  # layout that shows G1458's fault, whatever flags the program is built with.
  {.localPassC: "-fstack-protector-strong".}

type CThreadProc = proc() {.cdecl, gcsafe, raises: [].}

proc runCThread(
  fn: CThreadProc
): cint {.importc: "lcn_test_run_c_thread", cdecl, gcsafe, raises: [].}

const
  Held = 8 ## values of each kind an entry holds: more than there are registers
  Size = 40 ## bytes of each

var ran, lost: Atomic[int]

proc churn() {.noinline, gcsafe, raises: [].} =
  ## A first call's work on a new thread: garbage enough for refc's collector to
  ## start by itself, a full collection, then new values over what it freed.
  for collected in [false, true]:
    for i in 0 ..< 2_000:
      var s = newSeq[byte](Size)
      for b in s.mitems:
        b = 0xFF
      var t = repeat('~', Size)
      doAssert s.len == t.len
    if not collected:
      {.cast(raises: []).}:
        GC_fullCollect()

template holdOver() =
  ## In the entry's own frame, as the bindings' entries hold a request.
  var
    one = newSeq[byte](Size)
    word = repeat('a', Size)
    bytes: array[Held, seq[byte]]
    texts: array[Held, string]
  for i in 0 ..< Held:
    bytes[i] = newSeq[byte](Size)
    for b in bytes[i].mitems:
      b = byte(i + 1)
    texts[i] = repeat(char(ord('a') + i), Size)
  churn()
  if one.len != Size or one.count(0) != Size:
    lost += 1
  if word.len != Size or word.count('a') != Size:
    lost += 1
  for i in 0 ..< Held:
    if bytes[i].len != Size or bytes[i].count(byte(i + 1)) != Size:
      lost += 1
    if texts[i].len != Size or texts[i].count(char(ord('a') + i)) != Size:
      lost += 1
  if threadEntered():
    ran += 1

proc count(b: seq[byte], x: byte): int {.gcsafe, raises: [].} =
  for y in b:
    if y == x:
      inc result

proc viaBinding() {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  holdOver()

proc viaCallback() {.lcnCallback.} =
  holdOver()

proc viaModuleThread() {.lcnModuleThread.} =
  holdOver()

proc asModuleThread() {.
    cdecl,
    gcsafe,
    raises: [],
    lcnNoNimHeap: "sets one thread variable; the entry it calls registers the thread"
.} =
  enterConfinedThread()
  viaModuleThread()

when defined(gcDestructors) and not defined(windows):
  # Elsewhere a function registered before the thread's first entry runs after
  # that entry's release, as the destructor of a C++ `thread_local` does.
  # Windows' slot holds one function: `tests/windows/thread_end.cpp` has it.
  proc onThreadExit(
    fn: CThreadProc
  ): cint {.importc: "lcn_on_thread_exit", cdecl, gcsafe, raises: [].}

  var made, freed: Atomic[int]

  proc countFreed() {.nimcall, gcsafe, raises: [].} =
    freed += 1

  proc makeTable(): seq[byte] {.gcsafe, raises: [].} =
    made += 1
    onThreadRelease(countFreed)
    newSeq[byte](Size)

  perThread(table, seq[byte], makeTable())

  proc useTable() {.lcnCallback.} =
    if table().len == Size:
      ran += 1

  proc useAndUseAtTheEnd() {.
      cdecl,
      gcsafe,
      raises: [],
      lcnNoNimHeap: "registers a C function; the entry it calls registers the thread"
  .} =
    if onThreadExit(useTable) == 0:
      useTable()

  proc nimThread() {.thread.} =
    useAndUseAtTheEnd()

suite "base.entry: a thread C started":
  test "[DECISIONS G464, G465, G1458] what an entry holds in its own frame outlives a collection, on the thread's first entry":
    for (name, entry) in {
      "bindingEnter": CThreadProc(viaBinding),
      "lcnCallback": CThreadProc(viaCallback),
      "lcnModuleThread": CThreadProc(asModuleThread),
    }:
      checkpoint name
      ran.store(0)
      lost.store(0)
      check runCThread(entry) == 0
      check ran.load == 1
      check lost.load == 0

  when defined(gcDestructors) and not defined(windows):
    test "a thread that enters again after its release gives everything back once more":
      const Threads = 20
      for (name, startedByNim) in {"a C thread": false, "a Nim thread": true}:
        checkpoint name
        ran.store(0)
        made.store(0)
        freed.store(0)
        for i in 0 ..< Threads:
          if startedByNim:
            var t: Thread[void]
            createThread(t, nimThread)
            joinThread(t)
          else:
            check runCThread(useAndUseAtTheEnd) == 0
        check ran.load == 2 * Threads
        check made.load == 2 * Threads
        check freed.load == 2 * Threads

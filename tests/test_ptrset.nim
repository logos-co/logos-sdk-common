## Unit tests for `logos_sdk_common/base/ptrset.nim` (shared-heap pointer set).

import std/atomics
import unittest2
import logos_sdk_common/base/ptrset

suite "base.ptrset: RawPtrSet and PtrSet":
  test "null and sentinel pointers are rejected":
    var s: RawPtrSet
    defer:
      s.clear()
    check not s.insert(nil)
    check not s.insert(cast[pointer](1'u))
    check not s.contains(nil)
    check not s.contains(cast[pointer](1'u))
    check not s.remove(nil)
    check not s.remove(cast[pointer](1'u))
    check s.len == 0

  test "insert, contains, remove, duplicate insert, and growth":
    var s: RawPtrSet
    defer:
      s.clear()
    var vals: array[256, uint64]
    for i in 0 ..< vals.len:
      let p = addr vals[i]
      check s.insert(p)
      check not s.insert(p)
      check s.contains(p)
    check s.len == vals.len
    for i in 0 ..< vals.len:
      let p = addr vals[i]
      if i mod 2 == 0:
        check s.remove(p)
        check not s.remove(p)
        check not s.contains(p)
    check s.len == vals.len div 2
    for i in 0 ..< vals.len:
      let p = addr vals[i]
      check s.contains(p) == (i mod 2 == 1)
    # Reinsert removed pointers across tombstone slots and trigger tombstone compaction.
    for round in 0 ..< 4:
      for i in 0 ..< vals.len:
        if i mod 2 == 0:
          let p = addr vals[i]
          check s.insert(p)
          check s.contains(p)
      for i in 0 ..< vals.len:
        if i mod 2 == 0:
          let p = addr vals[i]
          check s.remove(p)
          check not s.contains(p)
    check s.len == vals.len div 2

  test "PtrSet is safe across concurrent OS threads (shared C heap)":
    type WorkerArg = object
      setPtr: ptr PtrSet
      base: uint
      count: int
      failures: ptr Atomic[int]

    proc worker(arg: WorkerArg) {.thread.} =
      for i in 0 ..< arg.count:
        let p = cast[pointer](arg.base + uint(i * 16))
        if not arg.setPtr[].insert(p):
          discard arg.failures[].fetchAdd(1)
        if not arg.setPtr[].contains(p):
          discard arg.failures[].fetchAdd(1)
        if not arg.setPtr[].remove(p):
          discard arg.failures[].fetchAdd(1)
        if arg.setPtr[].contains(p):
          discard arg.failures[].fetchAdd(1)

    var s: PtrSet
    s.init()
    defer:
      s.deinit()
    var failures: Atomic[int]
    failures.store(0)
    var threads: array[4, Thread[WorkerArg]]
    for t in 0 ..< threads.len:
      createThread(
        threads[t],
        worker,
        WorkerArg(
          setPtr: addr s,
          base: 0x100000'u + uint(t) * 0x10000'u,
          count: 200,
          failures: addr failures,
        ),
      )
    joinThreads(threads)
    check failures.load() == 0
    check s.len == 0

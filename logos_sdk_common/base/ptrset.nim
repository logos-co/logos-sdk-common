## Shared-heap pointer set and synchronized diagnostic writer [IMPL]
## (End-list items 3 and 6).
##
## Used by `consumert.nim`, `routes.nim`, `callside.nim`, and
## `host/consumer.nim` to track live handle and state pointers across threads
## without touching any thread-local GC heap: under `--mm:refc`, a global
## `std/sets.HashSet` allocates its backing buffer on whichever thread resizes
## it, causing use-after-free when a short-lived thread exits (`DECISIONS I71`,
## `G466`). Everything here lives on the C shared heap (`allocShared0` /
## `deallocShared`).
##
## **Boundary (ABA / allocator reuse).** Tracking raw pointer addresses detects
## immediate double-release, use-after-release, and cross-owner misuse without
## changing the C ABI's two-word `{vtable, state}` value layout. If the C
## allocator later reuses an address for a newly allocated object of the same
## kind, a stale copy of the old pointer cannot be distinguished from the new
## live object. Callers still own the contract rule that released handles are
## never used again (`INTERFACE §2.8`).

{.push raises: [], gcsafe.}

import std/locks

const
  EmptySlot = 0'u
  TombSlot = 1'u
  InitialCap = 64

type
  RawPtrSet* = object
    ## Open-addressed pointer set on the shared C heap; caller synchronizes.
    slots: ptr UncheckedArray[uint]
    cap: int
    count: int
    used: int

  PtrSet* = object ## Thread-safe wrapper around `RawPtrSet`.
    lock: Lock
    raw: RawPtrSet

func hashPtr(k: uint): uint {.inline.} =
  when sizeof(uint) == 8:
    var x = k
    x = x xor (x shr 30)
    x = x * 0xbf58476d1ce4e5b9'u
    x = x xor (x shr 27)
    x = x * 0x94d049bb133111eb'u
    x = x xor (x shr 31)
    x
  else:
    var x = k
    x = x xor (x shr 16)
    x = x * 0x45d9f3b'u
    x = x xor (x shr 16)
    x

proc rehash(s: var RawPtrSet, newCap: int) =
  let newSlots = cast[ptr UncheckedArray[uint]](allocShared0(newCap * sizeof(uint)))
  let mask = uint(newCap - 1)
  if s.slots != nil:
    for i in 0 ..< s.cap:
      let k = s.slots[i]
      if k > TombSlot:
        var idx = int(hashPtr(k) and mask)
        while newSlots[idx] != EmptySlot:
          idx = (idx + 1) and (newCap - 1)
        newSlots[idx] = k
    deallocShared(s.slots)
  s.slots = newSlots
  s.cap = newCap
  s.used = s.count

func len*(s: RawPtrSet): int {.inline.} =
  s.count

proc contains*(s: RawPtrSet, p: pointer): bool =
  let k = cast[uint](p)
  if k <= TombSlot or s.cap == 0:
    return false
  let mask = s.cap - 1
  var idx = int(hashPtr(k) and uint(mask))
  while true:
    let cur = s.slots[idx]
    if cur == k:
      return true
    if cur == EmptySlot:
      return false
    idx = (idx + 1) and mask

proc insert*(s: var RawPtrSet, p: pointer): bool =
  ## Inserts `p` if not already present. Returns true when newly added.
  let k = cast[uint](p)
  if k <= TombSlot:
    return false
  if s.cap == 0:
    s.rehash(InitialCap)
  elif (s.used + 1) * 10 >= s.cap * 6:
    if (s.count + 1) * 10 >= s.cap * 6:
      s.rehash(s.cap * 2)
    else:
      s.rehash(s.cap)
  let mask = s.cap - 1
  var idx = int(hashPtr(k) and uint(mask))
  var firstTomb = -1
  while true:
    let cur = s.slots[idx]
    if cur == k:
      return false
    if cur == EmptySlot:
      if firstTomb >= 0:
        s.slots[firstTomb] = k
        inc s.count
      else:
        s.slots[idx] = k
        inc s.count
        inc s.used
      return true
    if cur == TombSlot and firstTomb < 0:
      firstTomb = idx
    idx = (idx + 1) and mask

proc remove*(s: var RawPtrSet, p: pointer): bool =
  ## Removes `p` if present. Returns true when removed.
  let k = cast[uint](p)
  if k <= TombSlot or s.cap == 0:
    return false
  let mask = s.cap - 1
  var idx = int(hashPtr(k) and uint(mask))
  while true:
    let cur = s.slots[idx]
    if cur == k:
      s.slots[idx] = TombSlot
      dec s.count
      return true
    if cur == EmptySlot:
      return false
    idx = (idx + 1) and mask

proc clear*(s: var RawPtrSet) =
  if s.slots != nil:
    deallocShared(s.slots)
    s.slots = nil
  s.cap = 0
  s.count = 0
  s.used = 0

proc init*(s: var PtrSet) =
  initLock(s.lock)

proc deinit*(s: var PtrSet) =
  acquire(s.lock)
  s.raw.clear()
  release(s.lock)
  deinitLock(s.lock)

proc insert*(s: var PtrSet, p: pointer): bool =
  acquire(s.lock)
  result = s.raw.insert(p)
  release(s.lock)

proc remove*(s: var PtrSet, p: pointer): bool =
  acquire(s.lock)
  result = s.raw.remove(p)
  release(s.lock)

proc contains*(s: var PtrSet, p: pointer): bool =
  acquire(s.lock)
  result = s.raw.contains(p)
  release(s.lock)

proc len*(s: var PtrSet): int =
  acquire(s.lock)
  result = s.raw.len
  release(s.lock)

var diagLock: Lock
initLock(diagLock)

proc writeDiagnostic*(msg: string) =
  ## Writes one diagnostic line to stderr without interleaving across threads.
  acquire(diagLock)
  defer:
    release(diagLock)
  try:
    writeLine(stderr, msg)
    flushFile(stderr)
  except IOError:
    discard

{.pop.}

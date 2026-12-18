## COMMITMENT §3.1: choice validity and arm selection; validating a decoded
## value under a schema node.
##
## A choice schema is valid only when a structural selection plan separates its
## arms [SPEC COMMITMENT §3.1]; a decoder follows the plan to the one candidate
## arm and then validates the whole value against that arm. How validity is
## decided and an arm selected without building the plan tree is in
## `selection.nim` ([IMPL-DECISION G1073]); this module keeps the schema sets,
## the planned (prepared) set and validation.

{.push raises: [].}

import std/[atomics, sequtils, sets, tables]
import ../cbor
import ../hash/hashinput
import ./[schema, schemaset, selection]

# [IMPL] What `commitment` users had from this module before G1073: the
# selection's own types (its analysis, steps, dispatcher, selector and walk
# cache) keep their short names out of every importer's scope, where they would
# collide with names of their own (logos_sdk's `Dispatcher`, core's `Step`).
# The few modules that use them import `commitment/selection`.
export schemaset except MaxCapacity
export selection except
  Analysis, Analyzer, Dispatcher, Selector, Step, StepFrom, Verdict, WalkCache

type
  Prepared = object
    base: SchemaSet
    owner: int
      ## the thread that built it, the only one that fills `ids` (DECISIONS G1076)
    selectors: Table[(int, pointer), (SchemaNode, Selector)]
    wasted: int
      ## the work of steps built past the budget and taken out again
      ## (`Analyzer.wasted`), for tests (`Held`)
    roots: seq[Digest]
    filled: seq[bool]
      ## per document: whether `ids` and `shared` hold its nodes yet
      ## (DECISIONS G1076)
    ids: Table[(int, pointer), (SchemaNode, Digest)]
    shared: HashSet[(int, pointer)]
      ## nodes met at more than one path, whose identity depends on the path:
      ## computed per call
    ends: Table[(int, pointer), (SchemaNode, int)]
      ## a local reference -> the declaration its chain of aliases ends at

  PlannedSet* = object
    ## [IMPL] (DECISIONS I101, G1073) The prepared set: a schema set with what
    ## validating and committing its values needs, built once from it by
    ## `planned`, so that no payload pays for the schema again:
    ## - the selector of every choice its values can reach (G1073);
    ## - each document's schema root;
    ## - for every local reference, the declaration its chain of aliases ends
    ##   at: the first whose body is not a local reference;
    ## - [IMPL] (DECISIONS G1076) the schema identity of every node of every
    ##   declaration body (COMMITMENT §4): the declaration's subtree root at
    ##   the body, a leaf hash or a structural subtree root below it. Only
    ##   commitments read them, so they are computed for a whole document the
    ##   first time an identity of it is asked for, by the walk `planned` used
    ##   to run, and kept.
    ## The set is a copy the object owns and never changes, and what was built
    ## depends on that set (its documents and imports), not on a node alone: it
    ## is only ever used with the set it was built from, and goes when it goes.
    ##
    ## All of it sits behind one `ref`: copying a planned set, as a validator
    ## returned by value from a thread's cache does, copies a reference, not the
    ## tables. `planned` fills all but the identities, which only the building
    ## thread fills in later; another thread is answered "none" and computes
    ## them per call. That guard adds no new race, but a set still belongs to
    ## one thread at a time: the count is not atomic, every lookup copies a
    ## node reference, and each thread builds its own, as before. Under ORC,
    ## a thread that passes a set to another, over or back, runs
    ## `GC_fullCollect()` first, once it holds nothing it took from the set: a
    ## node whose count it lowered keeps its index in that thread's own list of
    ## possible cycle roots, the other thread's last drop of it would remove
    ## whatever entry its own list has at that index, and the first thread's
    ## next collection would still walk it (DECISIONS G1076; upstream draft 5).
    data: ref Prepared

# Planned sets ----------------------------------------------------------------------

func addChoices(
    p: var Prepared, a: var Analyzer, doc: int, n: SchemaNode, work: var int
) =
  case n.kind
  of snMap:
    for f in n.fields:
      p.addChoices(a, doc, f.node, work)
  of snList:
    p.addChoices(a, doc, n.element, work)
  of snTuple:
    for x in n.items:
      p.addChoices(a, doc, x, work)
  of snChoice:
    let k = (doc, cast[pointer](n))
    if k notin p.selectors:
      p.selectors[k] = (n, a.prepare(p.base, doc, n, work, PrepareBudget))
    for x in n.arms:
      p.addChoices(a, doc, x, work)
  else:
    discard

func addIds(
    p: var Prepared,
    doc: int,
    m: SchemaModel,
    d: Declaration,
    path: var seq[PathSegment],
    n: SchemaNode,
) =
  ## [SPEC COMMITMENT §4] The identity of every node below `n`, at `path`.
  let id =
    if path.len == 0:
      declarationRoot(m, d) # [IMPL-DECISION G152] also for leaf bodies
    elif n.isLeaf:
      digestOf(dSchemaLeaf, leafPayload(m.modelId, d, path, n))
    else:
      digestOf(dSchemaNode, structuralPayload(m.modelId, d, path, n))
  let k = (doc, cast[pointer](n))
  if k notin p.shared:
    let known = p.ids.getOrDefault(k, (SchemaNode(nil), default(Digest)))
    if known[0].isNil:
      p.ids[k] = (n, id)
    elif known[1] != id:
      p.ids.del(k)
      p.shared.incl(k)
  case n.kind
  of snMap:
    for f in n.fields:
      path.add(PathSegment(kind: psField, field: f.name))
      p.addIds(doc, m, d, path, f.node)
      path.setLen(path.len - 1)
  of snList:
    path.add(PathSegment(kind: psListElement))
    p.addIds(doc, m, d, path, n.element)
    path.setLen(path.len - 1)
  of snTuple:
    for i, x in n.items:
      path.add(PathSegment(kind: psTuplePosition, index: uint64(i)))
      p.addIds(doc, m, d, path, x)
      path.setLen(path.len - 1)
  of snChoice:
    for i, x in n.arms:
      path.add(PathSegment(kind: psChoiceArm, index: uint64(i)))
      p.addIds(doc, m, d, path, x)
      path.setLen(path.len - 1)
  else:
    discard

func declIndex(m: SchemaModel, name: string): int =
  ## The index of the declaration named `name` in `m.declarations`, or -1.
  var (lo, hi) = (0, m.declarations.high)
  while lo <= hi:
    let mid = (lo + hi) div 2
    let c = cmp(m.declarations[mid].name, name)
    if c == 0:
      return mid
    if c < 0:
      lo = mid + 1
    else:
      hi = mid - 1
  -1

func aliasEnds(m: SchemaModel): seq[int] =
  ## For each declaration of `m`, the declaration its chain of aliases ends at:
  ## itself unless its body is a local reference, else the end of the chain
  ## from the type it names. -1 when the chain names nothing, a method, or
  ## cycles: validation and normalization then follow it step by step and
  ## fail as before. Each declaration is looked at once.
  const
    unknown = -2
    onPath = -3
  result = newSeqWith(m.declarations.len, unknown)
  for start in 0 ..< m.declarations.len:
    if result[start] != unknown:
      continue
    var path: seq[int]
    var at = start
    var found = -1
    while true:
      if result[at] >= -1:
        found = result[at]
        break
      if result[at] == onPath:
        break # a cycle: -1
      if m.declarations[at].kind == dkMethod:
        result[at] = -1
        break
      let body = m.declarations[at].body
      if body.kind != snLocalRef:
        result[at] = at
        found = at
        break
      result[at] = onPath
      path.add(at)
      at = m.declIndex(body.target)
      if at < 0:
        break
    for i in path:
      result[i] = found

func addEnds(p: var Prepared, doc: int, m: SchemaModel, ends: seq[int], n: SchemaNode) =
  ## Records the end of the alias chain of every local reference below `n`.
  case n.kind
  of snLocalRef:
    let t = m.declIndex(n.target)
    if t >= 0 and ends[t] >= 0:
      p.ends[(doc, cast[pointer](n))] = (n, ends[t])
  of snMap:
    for f in n.fields:
      p.addEnds(doc, m, ends, f.node)
  of snList:
    p.addEnds(doc, m, ends, n.element)
  of snTuple:
    for x in n.items:
      p.addEnds(doc, m, ends, x)
  of snChoice:
    for x in n.arms:
      p.addEnds(doc, m, ends, x)
  else:
    discard

func planned*(s: SchemaSet): PlannedSet =
  ## [IMPL] (DECISIONS I101, G1073) `s` prepared: the selector of every choice
  ## in the bodies of its documents' type, request, response and event
  ## declarations (every choice a value can reach, since references lead only to
  ## declarations of the set), each document's schema root, and where each
  ## local reference's chain of aliases ends. A choice no plan separates gets a
  ## selector that rejects every value at it, as validation does. [IMPL]
  ## (DECISIONS G1076) The identities of its nodes wait for `identityAt`.
  let p = (ref Prepared)(base: s, filled: newSeq[bool](s.docs.len))
  {.cast(noSideEffect).}:
    p.owner = getThreadId()
  var a = initAnalyzer()
  var work = 0
  for d in 0 ..< s.docs.len:
    a.startDocument() # each document within the budget its acceptance had
    let m = s.docs[d]
    p.roots.add(schemaRoot(m))
    let ends = aliasEnds(m)
    for decl in m.declarations:
      if decl.kind != dkMethod:
        p[].addChoices(a, d, decl.body, work)
        p[].addEnds(d, m, ends, decl.body)
  p.wasted = a.wasted
  PlannedSet(data: p)

func fill(p: var Prepared, doc: int) =
  ## [SPEC COMMITMENT §4] [IMPL] (DECISIONS G1076) The identity of every node of
  ## every type, request, response and event body of `p.base.docs[doc]`, by the
  ## walk `planned` ran for every document before.
  let m = p.base.docs[doc]
  for decl in m.declarations:
    if decl.kind != dkMethod:
      var path: seq[PathSegment]
      p.addIds(doc, m, decl, path, decl.body)
  p.filled[doc] = true

var foreignLookups: Atomic[int]
  ## identity lookups on a thread other than the planned set's builder

proc foreignIdentityLookups*(): int =
  ## [IMPL] (DECISIONS G1076) How many identity lookups this process made on a
  ## thread other than the one that built the planned set: each computed its
  ## identity for the call and filled nothing. A set belongs to one thread at a
  ## time, so this stays 0; a test can check that it does.
  foreignLookups.load(moRelaxed)

func identitiesFilled*(p: PlannedSet, doc: int): bool =
  ## [IMPL] (DECISIONS G1076) Whether the identities of `p.schemaSet.docs[doc]`
  ## have been computed.
  p.data.filled[doc]

func schemaSet*(p: PlannedSet): lent SchemaSet =
  ## The set `p` was built from.
  p.data.base

func selectorOf*(p: PlannedSet, doc: int, n: SchemaNode): Opt[Selector] =
  ## The selector `planned` prepared for the choice `n` of
  ## `p.schemaSet.docs[doc]`; none for a choice it did not reach.
  let (node, sel) = p.data.selectors.getOrDefault((doc, cast[pointer](n)))
  if node.isNil or cast[pointer](node) != cast[pointer](n):
    return Opt.none(Selector)
  Opt.some(sel)

func schemaRootOf*(p: PlannedSet, doc: int): Digest =
  ## [SPEC COMMITMENT §9.1] The schema root of `p.schemaSet.docs[doc]`, as
  ## `schemaRoot` computes it.
  p.data.roots[doc]

func identityAt*(p: PlannedSet, doc: int, n: SchemaNode): Opt[Digest] =
  ## [SPEC COMMITMENT §4] The schema identity of the node `n` of
  ## `p.schemaSet.docs[doc]`; none for a node of no declaration body, or one met
  ## at more than one path. [IMPL] (DECISIONS G1076) The first lookup in a
  ## document computes its identities, on the thread that built `p` only: any
  ## other gets none, and its caller computes the identity itself.
  {.cast(noSideEffect).}:
    if p.data.owner != getThreadId():
      discard foreignLookups.fetchAdd(1, moRelaxed)
      return Opt.none(Digest)
  if not p.data.filled[doc]:
    p.data[].fill(doc)
  let (node, id) = p.data.ids.getOrDefault((doc, cast[pointer](n)))
  if node.isNil or cast[pointer](node) != cast[pointer](n):
    return Opt.none(Digest)
  Opt.some(id)

func aliasEnd*(p: PlannedSet, doc: int, n: SchemaNode): Opt[int] =
  ## [IMPL] (DECISIONS G1073) The index in `p.schemaSet.docs[doc].declarations`
  ## of the declaration the local reference `n`'s chain of aliases ends at, as
  ## `planned` found it: the first whose body is not a local reference. None
  ## for a node it did not reach, or a chain that names nothing or cycles.
  let (node, at) = p.data.ends.getOrDefault((doc, cast[pointer](n)), (nil, -1))
  if node.isNil or cast[pointer](node) != cast[pointer](n):
    return Opt.none(int)
  Opt.some(at)

func held*(p: PlannedSet): Held =
  ## [IMPL] (DECISIONS G1073 item 11) What the set's selectors hold, counted
  ## for tests (`Held`).
  if not p.data.isNil:
    for (_, sel) in p.data.selectors.values:
      result.add(sel)
    result.wasted = p.data.wasted

func selectorIn*(
    p: ptr PlannedSet, s: SchemaSet, cache: var WalkCache, doc: int, n: SchemaNode
): Selector =
  ## The selector of the choice `n`: the one `p` prepared, else (no planned
  ## set, or a node it did not reach) built for this call.
  if not p.isNil:
    let sel = p[].selectorOf(doc, n)
    if sel.isSome:
      return sel.get
  cache.selectorFor(s, doc, n)

func selectArm*(p: PlannedSet, doc: int, n: SchemaNode, v: CborValue): Opt[int] =
  ## [SPEC COMMITMENT §3.1] The arm of the choice `n` of `p.schemaSet.docs[doc]`
  ## the decoded value `v` selects, if any; the caller validates `v` against it.
  var cache = initWalkCache()
  let sel = selectorIn(addr p, p.data.base, cache, doc, n)
  sel.select(v, cache)

# Plans, for describing -------------------------------------------------------------

func locate(s: SchemaSet, doc: int, n: SchemaNode): string =
  ## Where the node `n` sits in `s.docs[doc]`, for messages: the first
  ## declaration whose body holds it, and the path to it.
  var path: seq[PathSegment]
  proc find(x: SchemaNode, path: var seq[PathSegment]): bool =
    if cast[pointer](x) == cast[pointer](n):
      return true
    case x.kind
    of snMap:
      for f in x.fields:
        path.add(PathSegment(kind: psField, field: f.name))
        if find(f.node, path):
          return true
        path.setLen(path.len - 1)
    of snList:
      path.add(PathSegment(kind: psListElement))
      if find(x.element, path):
        return true
      path.setLen(path.len - 1)
    of snTuple:
      for i, y in x.items:
        path.add(PathSegment(kind: psTuplePosition, index: uint64(i)))
        if find(y, path):
          return true
        path.setLen(path.len - 1)
    of snChoice:
      for i, y in x.arms:
        path.add(PathSegment(kind: psChoiceArm, index: uint64(i)))
        if find(y, path):
          return true
        path.setLen(path.len - 1)
    else:
      discard
    false

  for d in s.docs[doc].declarations:
    if d.kind != dkMethod and find(d.body, path):
      return d.name & " " & toDiag(toCbor(path))
  "a node of no declaration"

func choiceAt*(s: SchemaSet, doc: int, n: SchemaNode): string =
  ## "the choice at" the first declaration of `s.docs[doc]` whose body holds
  ## `n`, and the path to it: how refusals name a choice.
  "the choice at " & s.locate(doc, n)

func planTree*(
    s: SchemaSet, doc: int, n: SchemaNode, maxNodes = MaxPlanNodes
): Result[SelectionPlan, string] =
  ## [SPEC COMMITMENT §3.1] The structural selection plan of the choice node `n`
  ## of `s.docs[doc]`, as the description format carries it. An error naming
  ## the choice when no plan separates its arms, or [IMPL-DECISION G1073] when
  ## the plan has more than `maxNodes` nodes. Validation and selection never
  ## build it.
  doAssert n.kind == snChoice
  var a = initAnalyzer()
  let plan = a.analyze(s, doc, n).planTree(maxNodes)
  if plan.isErr:
    return err(s.choiceAt(doc, n) & ": " & plan.error)
  plan

func selectionPlan*(s: SchemaSet, doc: int, n: SchemaNode): Opt[SelectionPlan] =
  ## [SPEC COMMITMENT §3.1] As `planTree`: none when no plan separates the arms
  ## (the choice is invalid), or when the plan has more than `MaxPlanNodes` nodes.
  let t = s.planTree(doc, n)
  if t.isErr:
    return Opt.none(SelectionPlan)
  Opt.some(t.get)

# Validation ------------------------------------------------------------------------

type ValidateFrame = object ## A map, list or tuple whose members are being validated.
  doc: int
  n: SchemaNode
  v: CborValue
  depth: int ## the maps and arrays above `v`
  next: int ## the next schema field or array element
  at: seq[FieldAt] ## map: the fields the value has, in schema order
  seen: int ## map: how many of `at` were taken
  member: bool ## entered as a member: its segment is the last one on the path

type Entered = enum
  eFailed ## the value is invalid here
  eValid ## a scalar that is valid
  ePushed ## a container whose frame was pushed

func enterValidate(
    s: SchemaSet,
    plans: ptr PlannedSet,
    cache: var WalkCache,
    stack: var seq[ValidateFrame],
    doc: int,
    n: SchemaNode,
    v: CborValue,
    depth: int,
    member: bool,
    path: var seq[CborValue],
): Entered =
  ## Follows references and choice arms from `n`, then validates a scalar or
  ## checks a container's own shape and pushes its frame.
  if v.isNil:
    return eFailed
  var
    doc = doc
    n = n
    followed: seq[SchemaNode] # since the last container, to refuse a cycle
  while n.kind in {snChoice, snLocalRef, snImportedRef}:
    if followed.anyIt(cast[pointer](it) == cast[pointer](n)):
      return eFailed # references and arms that cycle without a container
    followed.add(n)
    if n.kind == snChoice:
      # [IMPL] (DECISIONS I101, G1073) The selector `planned` built from this
      # same set, else one built for this call; either way it only picks the
      # arm the whole value is then validated against.
      let sel = selectorIn(plans, s, cache, doc, n)
      let arm = sel.select(v, cache)
      if arm.isNone:
        return eFailed
      n = n.arms[arm.get]
    else:
      if n.kind == snLocalRef and not plans.isNil:
        # [IMPL] (DECISIONS G1073) The end of its chain of aliases, as
        # `planned` found it: one lookup, not a step and a comparison with
        # every earlier node per alias. The aliases skipped are references
        # only, so a cycle through one still meets its end again.
        let e = plans[].aliasEnd(doc, n)
        if e.isSome:
          n = s.docs[doc].declarations[e.get].body
          continue
      let t = s.resolveRef(doc, n)
      if t.isNone:
        return eFailed
      doc = t.get[0]
      n = t.get[1].body
  if n.kind in {snMap, snList, snTuple} and depth >= DefaultMaxDepth:
    return eFailed
  case n.kind
  of snPrimitive:
    if n.primitiveAccepts(v): eValid else: eFailed
  of snLiteral:
    if v.isScalar and matches(v, literalValue(n.literal)): eValid else: eFailed
  of snMap:
    if v.kind != ckMap:
      return eFailed
    var at = n.fieldsAt(v)
    if at.len != v.entries.len: # an unknown key, or one given twice
      for (k, _) in v.entries:
        if k.kind == ckText and n.fieldIndex(k.text) >= 0:
          continue
        # [DECISIONS G278, G1074] The unknown key comes from the payload: it
        # enters the path only as valid UTF-8 text without U+0000, and never for
        # a marked one (the marked scope, S4b3b-2 (b)); otherwise the path
        # stops at the map.
        if not inMarkedScope() and k.kind == ckText and k.validUtf8 and '\0' notin k.text:
          path.add(k)
        return eFailed
    stack.add(
      ValidateFrame(doc: doc, n: n, v: v, depth: depth, at: move(at), member: member)
    )
    ePushed
  of snList:
    if v.kind != ckArray:
      return eFailed
    stack.add(ValidateFrame(doc: doc, n: n, v: v, depth: depth, member: member))
    ePushed
  of snTuple:
    if v.kind != ckArray or v.items.len != n.items.len:
      return eFailed
    stack.add(ValidateFrame(doc: doc, n: n, v: v, depth: depth, member: member))
    ePushed
  of snChoice, snLocalRef, snImportedRef:
    raiseAssert "followed above"

func validateAt(
    s: SchemaSet,
    plans: ptr PlannedSet,
    doc: int,
    n: SchemaNode,
    v: CborValue,
    depth: int,
    path: var seq[CborValue],
): bool =
  ## As `validates`; on failure `path` locates the first offending item from the
  ## value's root: a text key for a map entry, an index for an array element.
  ##
  ## `depth` counts the maps and arrays above `v`; references and choice arms add
  ## no level. Members are validated depth first in order, with the frames on the
  ## heap, so the native stack does not grow with the payload depth and every
  ## depth up to `DefaultMaxDepth` is supported on any thread
  ## [SPEC INTERFACE §4.5.1] (DECISIONS I51).
  var stack: seq[ValidateFrame]
  var cache = initWalkCache()
  if s.enterValidate(plans, cache, stack, doc, n, v, depth, false, path) == eFailed:
    return false
  while stack.len > 0:
    let t = stack.high
    let (d, c, cv, i) = (stack[t].doc, stack[t].n, stack[t].v, stack[t].next)
    var
      found = false
      child: SchemaNode
      x: CborValue
    case c.kind
    of snMap:
      # The next present field in schema order; a required one must be present.
      # [IMPL] (DECISIONS G1073 item 13) From the value's entries by field,
      # found once when the map was entered (`fieldsAt`): looked up for each
      # field, a map cost its fields times its entries.
      let seen = stack[t].seen
      found = seen < stack[t].at.len
      let j =
        if found:
          stack[t].at[seen].field
        else:
          c.fields.len
      for k in i ..< j:
        if not c.fields[k].optional:
          return false
      stack[t].next = j + 1
      if found:
        x = cv.entries[stack[t].at[seen].entry][1]
        inc stack[t].seen
        child = c.fields[j].node
        path.add(cbor(c.fields[j].name))
    of snList:
      if i < cv.items.len:
        found = true
        (child, x) = (c.element, cv.items[i])
        path.add(cbor(uint64(i)))
      stack[t].next = i + 1
    of snTuple:
      if i < cv.items.len:
        found = true
        (child, x) = (c.items[i], cv.items[i])
        path.add(cbor(uint64(i)))
      stack[t].next = i + 1
    else:
      raiseAssert "frames hold maps, lists and tuples"
    if not found:
      # Every member is valid: the container is, and its own segment goes.
      if stack.pop().member:
        discard path.pop()
      continue
    case s.enterValidate(
      plans, cache, stack, d, child, x, stack[t].depth + 1, true, path
    )
    of eFailed:
      return false
    of eValid:
      discard path.pop()
    of ePushed:
      discard
  true

func validatePath*(
    s: SchemaSet, doc: int, n: SchemaNode, v: CborValue
): Result[void, seq[CborValue]] =
  ## Whether `v` is valid under `n` of `s.docs[doc]`; the error is the path to the
  ## first offending item (INTERFACE §5.1 `invalid_params_path_segment`s).
  var path: seq[CborValue]
  if s.validateAt(nil, doc, n, v, 0, path):
    ok()
  else:
    err(path)

func validatePath*(
    p: PlannedSet, doc: int, n: SchemaNode, v: CborValue
): Result[void, seq[CborValue]] =
  ## As `validatePath` over `p.schemaSet`, with the selectors `planned` built
  ## [IMPL] (DECISIONS I101, G1073): the same checks, and the same result.
  var path: seq[CborValue]
  if p.data.base.validateAt(addr p, doc, n, v, 0, path):
    ok()
  else:
    err(path)

func validates*(s: SchemaSet, doc: int, n: SchemaNode, v: CborValue, depth = 0): bool =
  ## Whether the decoded value `v` is valid under the schema node `n` of
  ## `s.docs[doc]`. Maps are closed; a choice selects its one candidate arm by its
  ## structural selection plan and then validates the whole value against that arm
  ## [SPEC COMMITMENT §3.1]. A choice's selector is built once per call
  ## [IMPL]; a decoder that validates many values validates over a
  ## `PlannedSet` (DECISIONS I101, G1073).
  var path: seq[CborValue]
  s.validateAt(nil, doc, n, v, depth, path)

func validates*(p: PlannedSet, doc: int, n: SchemaNode, v: CborValue, depth = 0): bool =
  ## As `validates` over `p.schemaSet`, with the selectors `planned` built.
  var path: seq[CborValue]
  p.data.base.validateAt(addr p, doc, n, v, depth, path)

# Every choice in a document ----------------------------------------------------------

func walk(
    s: SchemaSet, a: var Analyzer, n: SchemaNode, path: var seq[PathSegment], at: string
): Result[void, string] =
  case n.kind
  of snMap:
    for f in n.fields:
      path.add(PathSegment(kind: psField, field: f.name))
      ?s.walk(a, f.node, path, at)
      path.setLen(path.len - 1)
  of snList:
    path.add(PathSegment(kind: psListElement))
    ?s.walk(a, n.element, path, at)
    path.setLen(path.len - 1)
  of snTuple:
    for i, x in n.items:
      path.add(PathSegment(kind: psTuplePosition, index: uint64(i)))
      ?s.walk(a, x, path, at)
      path.setLen(path.len - 1)
  of snChoice:
    # [IMPL-DECISION G1073] Decided without building the plan.
    case a.analyze(s, 0, n).verdict
    of vValid:
      discard
    of vInseparable:
      return err(
        "no structural selection plan separates the choice at " & at & " " &
          toDiag(toCbor(path))
      )
    of vTooManySets:
      return err(
        "deciding the choice at " & at & " " & toDiag(toCbor(path)) & " needs more than " &
          searchBounds & " (DECISIONS G1073)"
      )
    for i, x in n.arms:
      path.add(PathSegment(kind: psChoiceArm, index: uint64(i)))
      ?s.walk(a, x, path, at)
      path.setLen(path.len - 1)
  else:
    discard
  ok()

func checkImports(s: SchemaSet, n: SchemaNode, at: string): Result[void, string] =
  case n.kind
  of snImportedRef:
    if s.resolveImport(n.imported).isNone:
      return err(at & " imports a root pair that names no supplied named type")
  of snMap:
    for f in n.fields:
      ?s.checkImports(f.node, at)
  of snList:
    ?s.checkImports(n.element, at)
  of snTuple:
    for x in n.items:
      ?s.checkImports(x, at)
  of snChoice:
    for x in n.arms:
      ?s.checkImports(x, at)
  else:
    discard
  ok()

func checkImports*(s: SchemaSet): Result[void, string] =
  ## [SPEC COMMITMENT §9.1] Every imported reference in `s.docs[0]` resolves to
  ## exactly one named type of a supplied document.
  for d in s.docs[0].declarations:
    if d.kind != dkMethod:
      ?s.checkImports(d.body, d.name)
  ok()

func checkChoices*(s: SchemaSet): Result[void, string] =
  ## [SPEC COMMITMENT §3.1] Every choice node in `s.docs[0]` has a selection
  ## plan; [IMPL-DECISION G1073] decided without building it.
  var a = initAnalyzer()
  for d in s.docs[0].declarations:
    if d.kind != dkMethod:
      var path: seq[PathSegment]
      ?s.walk(a, d.body, path, d.name)
  ok()

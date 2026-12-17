## COMMITMENT §3.1: whether a choice's arms are separable, and the arm a value
## selects, without building the selection-plan tree.
##
## A choice schema is valid only when a structural selection plan separates its
## arms: a finite decision tree over the decoded value's CBOR major type, exact
## scalar literal, fixed tuple length, and closed-map fields (absent, or present
## with an exact scalar literal or another value), whose every leaf holds at most
## one arm [SPEC COMMITMENT §3.1]. The plan is derived from the canonical arm
## nodes and is never an identity input; a decoder follows it to the one
## candidate arm and then validates the whole value against that arm.
##
## [IMPL-DECISION G1073] That tree can have a number of nodes exponential in the
## number of arms, for a choice well within the INTERFACE §5.3 limits; the
## specification fixes which choices are valid and which arm a value selects,
## and lets an implementation use "another behaviorally equivalent dispatcher"
## (COMMITMENT l.399). So:
##
## - **Validity.** A test that makes progress on a pair of arms (with the
##   pair's own literals) makes progress on every larger set that holds the pair:
##   a larger set's outcomes only split finer, and each still drops one of the
##   two. So when every pair of arms is separable, construction succeeds at every
##   node, and the choice is valid without building anything. When some pair is
##   not, and no test separates it even with every arm's literals, no node can,
##   and the choice is invalid. Otherwise (the rare shape: two arms that only
##   other arms' literals separate) the construction is followed from the root,
##   only into the branches that hold such a pair, remembering each arm set's
##   answer; past `MaxArmSets` arm sets, or `MaxSearchWork` units of step
##   work, the choice is refused.
## - **Selection.** The construction is walked for the value at hand: the first
##   test that makes progress on the current arms, the one outcome the value
##   has, and again. That is the path the tree would take, so it gives the same
##   arm and the same failure point. A planned set builds the first steps once,
##   within a work budget, as tables keyed by literal encoding (`Dispatcher`).
##   Past them a call keeps the one step it builds next, while the arms the
##   kept steps list stay within `MaxKeptArms`; the rest of the way is walked
##   for that value alone (`walk`), and nothing of it is kept. The walk
##   goes through the map fields once, in order: it keeps its field queue from
##   one step to the next and drops the arms the value rules out, so it costs
##   about the candidates' fields however many steps the path has.
## - **Describing.** `planTree` builds the tree itself, for the description
##   format, and refuses one of more than a given number of nodes.
##
## Structural outcomes are conservative: an arm stays a candidate unless its
## schema proves it rejects the observation. References and nested choices are
## followed to the structural nodes they reach (an arm's *closure*); a reference
## cycle, or a reference that names nothing, proves nothing, so an arm that
## reaches one keeps every outcome. Named references stay terminal nodes in every
## identity. [IMPL-DECISION G9] The literals that create outcomes are those on the
## observed value itself (or on the observed field's value), following
## references and nested choices; literals deeper in an arm do not.
##
## Literals are interned once per analysis by their deterministic encoding, so
## comparing, sorting and looking them up never encodes them again.

{.push raises: [].}

import std/[algorithm, bitops, heapqueue, sets, tables]
import ../cbor
import ./[schema, schemaset]

type
  PlanTest* = enum
    ptMajorType = "major type"
    ptScalarLiteral = "scalar literal"
    ptTupleLength = "tuple length"
    ptFieldLiteral = "map-field literal"

  OutcomeKind* = enum
    ocMajor ## the value's CBOR major type is `major`
    ocLiteral ## the observed scalar is exactly `literal`
    ocLength ## the array has `length` elements
    ocAbsent ## the map has no such field
    ocOther ## any other scalar, array length or present field value
    ocNotApplicable ## the observation does not exist for this value

  Outcome* = object
    case kind*: OutcomeKind
    of ocMajor:
      major*: uint8
    of ocLiteral:
      literal*: CborValue
    of ocLength:
      length*: uint64
    else:
      discard

  SelectionPlan* = ref object
    ## [SPEC COMMITMENT §3.1] A leaf holds one canonical arm index. A test node
    ## lists every outcome of its test; an outcome that retains no candidate has a
    ## nil child.
    case leaf*: bool
    of true:
      arm*: int
    of false:
      test*: PlanTest
      field*: string ## the map field the map-field-literal test observes
      branches*: seq[(Outcome, SelectionPlan)]

const
  MaxArmSets* = 65_536
    ## [IMPL-DECISION G1073] The arm sets the rare shape's search may decide
    ## before the choice is refused.
  MaxSearchWork* = 134_217_728
    ## [IMPL-DECISION G1073] The work (2^27 units) one document's choice
    ## analysis may spend before the choice being analysed is refused: the
    ## closures' merges, the literals and keys looked at, each pair of arms
    ## and the literals it merges, and the rare shape's steps as `stepAt`
    ## counts them (a step can cost arms × literals, so the arm sets alone do
    ## not bound the search). Fable's addendum A3.1: bounding the rare search
    ## alone left valid shapes that cost an hour.
  StepCost = 8
    ## [IMPL] (DECISIONS G1073) The units of work a step of the closure walk,
    ## or a field an arm lists, counts: each builds keys and tables, some ten
    ## times what a literal merged costs, the unit. Counted as one, they let a
    ## document spend tens of seconds within `MaxSearchWork` (on the Mac in
    ## release, about 350 ns a unit for Fable's third shape).
  MaxAnalysisHeld* = 16_777_216
    ## [IMPL-DECISION G1073] The entries (2^24) one document's choice analysis
    ## may hold: its closures' lists, each choice's tables and refinement's
    ## keys. Past it the choice being analysed is refused (Fable's addendum
    ## A3.1: shapes within INTERFACE §5.3 held gigabytes).
  MaxPlanNodes* = 4_096
    ## [IMPL-DECISION G1073] The nodes a described selection plan may have
    ## (`planTree`, the description format's limit).
  PrepareBudget* = 4_194_304
    ## [IMPL] The step work a planned set spends building dispatchers ahead of
    ## time; steps past it are built per call.
  MaxKeptArms* = 1_048_576
    ## [IMPL-DECISION G1073] What the steps and spines one call keeps may
    ## hold: the arms and fields they list, and `KeptOverhead` for each one.
    ## Past it a step is built for its value and not kept, so a long list
    ## whose elements take different paths cannot grow the call's memory
    ## without limit (Fable's review, §4 item 2).
  KeptOverhead* = 256
    ## [IMPL-DECISION G1073] What a kept step or spine counts towards
    ## `MaxKeptArms` besides its lists: its own tables, some kilobytes, so
    ## that the limit bounds the memory and not only the count (Fable's
    ## addendum A3.2).
  RootRatio* = 64
    ## [IMPL-DECISION G1073 item 11] What a choice's root step may hold past
    ## `PrepareBudget`, in entries for each arm, besides `KeptOverhead`
    ## (`tableEntries`); a larger root is compact. So the tables past the
    ## budget hold at most 64 x 65,536 x 8 bytes, 32 MiB, and their
    ## overheads, for a set: its 65,536 nodes bound its arms (Fable's review of
    ## item 11's plan, change 1, and its check of draft 2).

# Closures ----------------------------------------------------------------------------

type
  LitTable = ref object ## Literals by id, interned by deterministic encoding.
    ids: Table[string, int]
    values: seq[CborValue]
    encs: seq[string]

  Closure = ref object
    ## The structural nodes a schema node reaches through references and choice
    ## arms, as the facts §3.1's questions ask of them.
    wild: bool ## a reference cycle or a reference naming nothing: any outcome
    majors: uint8 ## bit `m`: a node accepts major type `m`
    lits: seq[int] ## the literal ids, ascending
    prims: seq[SchemaNode]
      ## the primitive nodes, one per kind and size bounds: `isAcc` and
      ## `othAcc`, which read them, answer alike for equal ones, and one per
      ## node made a union of 200 maps list `tstr` 200 times (Fable's second
      ## addendum B2)
    nonScalar: bool ## a map, list or tuple node
    lens: seq[uint64] ## the tuple lengths, ascending
    hasList: bool
    nonArray: bool ## a node that is neither a list nor a tuple
    maps: seq[(int, SchemaNode)] ## the map nodes, with their documents
    nonMap: bool ## a node that is not a map

  Budget = ref object
    ## [IMPL-DECISION G1073] What one document's choice analysis has spent:
    ## the entries it holds and its units of work (`MaxAnalysisHeld`,
    ## `MaxSearchWork`). Past either, the choice being analysed is refused.
    held, work: int
    maxHeld, maxWork: int

  Analyzer* = object
    ## Shared by the choices of one schema set while they are analysed: the
    ## literal table, the closures of references and choices, and the budget
    ## of the document being analysed.
    lits: LitTable
    memo: Table[string, Closure]
    leaves: Table[pointer, Closure]
      ## [IMPL] (DECISIONS G1073) the closure of a node that is not a reference
      ## or a choice, such as a field's value written inline, shared by every
      ## choice that reaches it: made for each, they were most of what a set's
      ## kept analyses held (Fable's review of item 11's plan, change 4). A
      ## node is one document's, so it names its closure alone.
    merged: Table[(pointer, string), (Closure, Closure)]
      ## [IMPL] (DECISIONS G1073 item 11) an arm's value of a field that several
      ## of its maps have, by the arm's closure and the field's name, with that
      ## closure kept so its address names it: merged anew for each choice that
      ## names the arm, they were most of what an arm of several maps held
      ## (Fable's check of item 11's draft 2, point 2).
    wasted: int
      ## [IMPL] (DECISIONS G1073 item 11) the work of steps built past the
      ## budget and taken out again, over the set: past `PrepareBudget` no
      ## choice gets that allowance any more (Fable's check of draft 2, point 3)
    budget: Budget

  FieldLits = ref object
    ## Each field's literals over every arm, built when a pair first needs
    ## them (Fable's addendum A3.1: built for every field, they held
    ## gigabytes that only the rare pairs read).
    lists: seq[seq[int]]
    done: seq[bool]

  FieldProfile = object
    field: int ## its id in `Analysis.fieldNames`
    absent: bool ## a map node lacks the field or has it optional
    value: Closure ## the field's value over the map nodes that have it

  ArmProfile = ref object
    ## A ref: steps and pair checks look at arms by index, and a copy would
    ## copy every field.
    top: Closure
    fields: seq[FieldProfile] ## by field id
    required: seq[int] ## the ids of the fields every map node requires

  Analysis* = object ## One choice's arms, as §3.1's tests see them.
    lits: LitTable
    arms: seq[ArmProfile]
    fieldNames: seq[string] ## ids in canonical field-name order
    withField: seq[seq[int]] ## field id -> the arms that have it, ascending
    allLits: seq[int] ## every arm's literals, ascending by id
    allLens: seq[uint64]
    fieldLits: FieldLits ## field id -> every arm's literals for it, by id
    budget: Budget

func newBudget(maxHeld, maxWork: int): Budget =
  Budget(maxHeld: maxHeld, maxWork: maxWork)

func initAnalyzer*(maxHeld = MaxAnalysisHeld, maxWork = MaxSearchWork): Analyzer =
  Analyzer(lits: LitTable(), budget: newBudget(maxHeld, maxWork))

func wasted*(a: Analyzer): int =
  ## [IMPL] (DECISIONS G1073 item 11) The work of the steps `prepare` built
  ## past the budget and took out again, over the set.
  a.wasted

func startDocument*(a: var Analyzer) =
  ## A new budget, for the next document's choices: each document is bounded
  ## on its own, as its acceptance bounded it (DECISIONS G1073).
  a.budget = newBudget(a.budget.maxHeld, a.budget.maxWork)

func spend(b: Budget, work = 0, held = 0) {.inline.} =
  b.work += work
  b.held += held

func over(b: Budget): bool {.inline.} =
  b.work > b.maxWork or b.held > b.maxHeld

func intern(t: LitTable, v: CborValue): int =
  let k = encodedKey(v)
  t.ids.withValue(k, found):
    return found[]
  result = t.values.len
  t.ids[k] = result
  t.values.add(v)
  t.encs.add(k)

func size(c: Closure): int =
  1 + c.lits.len + c.prims.len + c.lens.len + c.maps.len

func hasMajor(c: Closure, m: uint8): bool =
  c.wild or (c.majors and (1'u8 shl m)) != 0

func ns(c: Closure): bool =
  c.wild or c.nonScalar

func na(c: Closure): bool =
  c.wild or c.nonArray

func nm(c: Closure): bool =
  c.wild or c.nonMap

func hasMaps(c: Closure): bool =
  c.wild or c.maps.len > 0

func primMajors(k: ScalarKind): uint8 =
  case k
  of skBool:
    1'u8 shl 7
  of skUint8 .. skUint64:
    1'u8
  of skInt8 .. skInt64:
    3'u8
  of skTstr:
    1'u8 shl 3
  of skBstr:
    1'u8 shl 2

type
  PrimKey = (ScalarKind, uint64, uint64) ## a primitive's kind and size bounds

  Collector = object
    c: Closure
    leaves: HashSet[pointer]
    primSeen: HashSet[PrimKey]
    litSeen: HashSet[int]
    lenSeen: HashSet[uint64]

func primKey(n: SchemaNode): PrimKey =
  let (lo, hi) = (if n.size.isSome: n.size.get else: (0'u64, high(uint64)))
  (n.scalar, lo, hi)

func addLeaf(a: var Analyzer, k: var Collector, doc: int, n: SchemaNode) =
  if k.leaves.containsOrIncl(cast[pointer](n)):
    return
  case n.kind
  of snPrimitive:
    if not k.primSeen.containsOrIncl(primKey(n)):
      k.c.prims.add(n)
    k.c.majors = k.c.majors or primMajors(n.scalar)
    k.c.nonArray = true
    k.c.nonMap = true
  of snLiteral:
    let v = literalValue(n.literal)
    let id = a.lits.intern(v)
    if not k.litSeen.containsOrIncl(id):
      k.c.lits.add(id)
    k.c.majors = k.c.majors or (1'u8 shl majorOf(v))
    k.c.nonArray = true
    k.c.nonMap = true
  of snMap:
    k.c.maps.add((doc, n))
    k.c.majors = k.c.majors or (1'u8 shl 5)
    k.c.nonScalar = true
    k.c.nonArray = true
  of snList:
    k.c.hasList = true
    k.c.majors = k.c.majors or (1'u8 shl 4)
    k.c.nonScalar = true
    k.c.nonMap = true
  of snTuple:
    if not k.lenSeen.containsOrIncl(uint64(n.items.len)):
      k.c.lens.add(uint64(n.items.len))
    k.c.majors = k.c.majors or (1'u8 shl 4)
    k.c.nonScalar = true
    k.c.nonMap = true
  of snChoice, snLocalRef, snImportedRef:
    raiseAssert "references and choices are followed, not collected"

func merge(k: var Collector, o: Closure) =
  ## Adds what another closure reaches.
  k.c.wild = k.c.wild or o.wild
  k.c.majors = k.c.majors or o.majors
  for id in o.lits:
    if not k.litSeen.containsOrIncl(id):
      k.c.lits.add(id)
  for p in o.prims:
    if not k.primSeen.containsOrIncl(primKey(p)):
      k.c.prims.add(p)
  k.c.nonScalar = k.c.nonScalar or o.nonScalar
  for n in o.lens:
    if not k.lenSeen.containsOrIncl(n):
      k.c.lens.add(n)
  k.c.hasList = k.c.hasList or o.hasList
  k.c.nonArray = k.c.nonArray or o.nonArray
  for (d, m) in o.maps:
    if not k.leaves.containsOrIncl(cast[pointer](m)):
      k.c.maps.add((d, m))
  k.c.nonMap = k.c.nonMap or o.nonMap

func finish(k: var Collector): Closure =
  k.c.lits.sort()
  k.c.lens.sort()
  k.c

type GraphNode = object ## A reference or choice, followed for a closure.
  key: string
  succ: seq[(int, SchemaNode)]
  next: int

func graphNode(s: SchemaSet, doc: int, n: SchemaNode): Opt[GraphNode] =
  ## The reference (keyed by the declaration it names) or choice `n` as a node
  ## of the graph closures follow; none for a reference that names nothing.
  if n.kind == snChoice:
    var g = GraphNode(key: "c" & $doc & ":" & $cast[uint](n))
    for x in n.arms:
      g.succ.add((doc, x))
    return Opt.some(g)
  let t = s.resolveRef(doc, n)
  if t.isNone:
    return Opt.none(GraphNode)
  let (d, decl) = t.get
  Opt.some(GraphNode(key: "d" & $d & ":" & decl.name, succ: @[(d, decl.body)]))

func closureOf(a: var Analyzer, s: SchemaSet, doc: int, n: SchemaNode): Closure =
  ## [SPEC COMMITMENT §3.1] What `n` can be, following references and choice
  ## arms without unbounded expansion: a depth-first walk over the reference
  ## and choice nodes it reaches, on the heap. A cycle among them, or a
  ## reference naming nothing, makes the closure wild. Each node and merge is
  ## work, and the closure is held, in the analyzer's budget; past it the walk
  ## stops, and the budget refuses the choice (`verdict`).
  var k = Collector(c: Closure())
  if n.kind notin {snChoice, snLocalRef, snImportedRef}:
    a.leaves.withValue(cast[pointer](n), found):
      return found[]
    a.addLeaf(k, doc, n)
    result = k.finish
    a.leaves[cast[pointer](n)] = result
    return
  let root = graphNode(s, doc, n)
  if root.isNone:
    k.c.wild = true
    return k.finish
  a.memo.withValue(root.get.key, found):
    return found[]
  var
    stack = @[root.get]
    onStack = [root.get.key].toHashSet
    visited = onStack
  while stack.len > 0:
    a.budget.spend(work = StepCost)
    if a.budget.over:
      k.c.wild = true # unfinished: the budget refuses the choice
      return k.finish
    let t = stack.high
    if stack[t].next >= stack[t].succ.len:
      onStack.excl(stack[t].key)
      stack.setLen(t)
      continue
    let (d, x) = stack[t].succ[stack[t].next]
    inc stack[t].next
    if x.kind notin {snChoice, snLocalRef, snImportedRef}:
      a.addLeaf(k, d, x)
      continue
    let g = graphNode(s, d, x)
    if g.isNone:
      k.c.wild = true # nothing proves a rejection
    elif g.get.key in onStack:
      k.c.wild = true # a cycle gives no finite outcome
    elif not visited.containsOrIncl(g.get.key):
      let known = a.memo.getOrDefault(g.get.key)
      if known.isNil:
        onStack.incl(g.get.key)
        stack.add(g.get)
      else:
        # A closure built earlier: if it reaches back to a node on this path,
        # it is in that cycle and already wild.
        a.budget.spend(work = known.size)
        k.merge(known)
  result = k.finish
  a.budget.spend(held = result.size)
  a.memo[root.get.key] = result

# Questions of one closure ------------------------------------------------------------

func hasLit(c: Closure, id: int): bool =
  c.lits.binarySearch(id) >= 0

func isAcc(t: LitTable, c: Closure, id: int): bool =
  ## [SPEC COMMITMENT §3.1] `c` can be exactly the literal `id`.
  if c.wild or c.hasLit(id):
    return true
  for p in c.prims:
    if p.primitiveAccepts(t.values[id]):
      return true
  false

func othAcc(t: LitTable, c: Closure, ls: openArray[int]): bool =
  ## `c` can be a scalar that is none of `ls`, which holds `c`'s own literals.
  if c.wild:
    return true
  for p in c.prims:
    let cap = p.capacity
    if cap > uint64(ls.len):
      return true
    var taken = 0'u64
    for id in ls:
      if p.primitiveAccepts(t.values[id]):
        inc taken
    if taken < cap:
      return true
  false

func lenAcc(c: Closure, n: uint64): bool =
  c.wild or c.hasList or c.lens.binarySearch(n) >= 0

func lenOth(c: Closure): bool =
  ## `c` can be an array of a length none of the test's lengths, which hold `c`'s own.
  c.wild or c.hasList

func fieldIndex(a: ArmProfile, f: int): int =
  var (lo, hi) = (0, a.fields.high)
  while lo <= hi:
    let mid = (lo + hi) div 2
    if a.fields[mid].field == f:
      return mid
    if a.fields[mid].field < f:
      lo = mid + 1
    else:
      hi = mid - 1
  -1

func absAcc(a: ArmProfile, i: int): bool =
  ## The arm can be a map without the field whose index in `a.fields` is `i`
  ## (-1: the arm has no map node with it).
  if i < 0:
    a.top.hasMaps
  else:
    a.top.wild or a.fields[i].absent

func valueOth(t: LitTable, c: Closure, ls: openArray[int]): bool =
  ## A present field value that is none of `ls`: another scalar, or not one.
  t.othAcc(c, ls) or c.ns

func mergeIds(a, b: openArray[int]): seq[int] =
  ## The union of two ascending lists.
  var (i, j) = (0, 0)
  while i < a.len or j < b.len:
    if j >= b.len or (i < a.len and a[i] < b[j]):
      result.add(a[i])
      inc i
    elif i >= a.len or b[j] < a[i]:
      result.add(b[j])
      inc j
    else:
      result.add(a[i])
      inc i
      inc j

func mergeLens(a, b: openArray[uint64]): seq[uint64] =
  var (i, j) = (0, 0)
  while i < a.len or j < b.len:
    if j >= b.len or (i < a.len and a[i] < b[j]):
      result.add(a[i])
      inc i
    elif i >= a.len or b[j] < a[i]:
      result.add(b[j])
      inc j
    else:
      result.add(a[i])
      inc i
      inc j

# Analysis ----------------------------------------------------------------------------

type FieldGather = object
  ## A field's value over an arm's map nodes, as `analyze` gathers it.
  required: int ## the map nodes that require it
  first: Closure ## its value in the first map node that has it
  many: bool ## more map nodes have it: their values are in `k`
  k: Collector

func analyze*(a: var Analyzer, s: SchemaSet, doc: int, n: SchemaNode): Analysis =
  ## The arms of the choice `n` of `s.docs[doc]`, as §3.1's tests see them.
  ##
  ## Its arms, fields and tables are held, and the unions it builds are work,
  ## in the analyzer's budget; past it the analysis stops where it is, and
  ## `verdict` refuses the choice.
  doAssert n.kind == snChoice
  result.lits = a.lits
  result.budget = a.budget
  result.fieldLits = FieldLits()
  var names: HashSet[string]
  for x in n.arms:
    a.budget.spend(work = 1, held = 1)
    if a.budget.over:
      return
    let top = a.closureOf(s, doc, x)
    result.arms.add(ArmProfile(top: top))
    for (_, m) in top.maps:
      a.budget.spend(work = StepCost * m.fields.len)
      for f in m.fields:
        names.incl(f.name)
    if a.budget.over:
      return
  for name in names:
    result.fieldNames.add(name)
  result.fieldNames.sort() # canonical field-name order: UTF-8 bytes
  var ids: Table[string, int]
  for i, name in result.fieldNames:
    ids[name] = i
  result.withField.setLen(result.fieldNames.len)
  result.fieldLits.lists.setLen(result.fieldNames.len)
  result.fieldLits.done.setLen(result.fieldNames.len)
  # Sorting and indexing the names: a comparison or more each, per bit.
  a.budget.spend(work = names.len * (1 + fastLog2(names.len + 1)), held = names.len)
  var litSeen: HashSet[int]
  var lenSeen: HashSet[uint64]
  for i, arm in result.arms.mpairs:
    a.budget.spend(work = arm.top.lits.len + arm.top.lens.len)
    for id in arm.top.lits:
      if not litSeen.containsOrIncl(id):
        result.allLits.add(id)
    for l in arm.top.lens:
      if not lenSeen.containsOrIncl(l):
        result.allLens.add(l)
    # Per field: how many map nodes require it, and its value over those that
    # have it, gathered in one collector and held once. Merged one map at a
    # time, each union was held and freed by the next: a field of E maps
    # cost E^2/2 entries, and a union of 200 tagged maps used in 205 choices
    # was refused (Fable's second addendum B2). A field of one map keeps its
    # value's closure.
    var byField: Table[int, FieldGather]
    for (d, m) in arm.top.maps:
      for f in m.fields:
        a.budget.spend(work = StepCost, held = 1)
        if a.budget.over:
          return
        let id = ids.getOrDefault(f.name)
        let v = a.closureOf(s, d, f.node)
        byField.withValue(id, g):
          if not g.many:
            g.many = true
            g.k = Collector(c: Closure())
            a.budget.spend(work = g.first.size)
            g.k.merge(g.first)
          a.budget.spend(work = v.size)
          g.k.merge(v)
          if not f.optional:
            inc g.required
        do:
          byField[id] = FieldGather(required: ord(not f.optional), first: v)
    arm.fields = newSeqOfCap[FieldProfile](byField.len)
    for id, g in byField.mpairs:
      var value = g.first
      if g.many:
        value = g.k.finish
        a.budget.spend(held = value.size)
        # The charges stay: the verdict is the same whether it is shared.
        let key = (cast[pointer](arm.top), result.fieldNames[id])
        a.merged.withValue(key, found):
          value = found[][1]
        do:
          a.merged[key] = (arm.top, value)
      arm.fields.add(
        FieldProfile(field: id, absent: g.required < arm.top.maps.len, value: value)
      )
    arm.fields.sort(
      proc(x, y: FieldProfile): int =
        cmp(x.field, y.field)
    )
    for f in arm.fields:
      result.withField[f.field].add(i)
      if not f.absent and not arm.top.wild:
        arm.required.add(f.field)
  result.allLits.sort()
  result.allLens.sort()
  a.budget.spend(held = result.allLits.len + result.allLens.len)

func fieldLitsOf(an: Analysis, f: int): lent seq[int] =
  ## Field `f`'s literals over every arm that has it, ascending by id: built
  ## the first time a pair needs them, in the budget.
  if not an.fieldLits.done[f]:
    var ls: seq[int]
    var seen: HashSet[int]
    for i in an.withField[f]:
      let v = an.arms[i].fields[an.arms[i].fieldIndex(f)].value
      an.budget.spend(work = v.lits.len)
      for id in v.lits:
        if not seen.containsOrIncl(id):
          ls.add(id)
    ls.sort()
    an.budget.spend(held = ls.len)
    an.fieldLits.lists[f] = ls
    an.fieldLits.done[f] = true
  an.fieldLits.lists[f]

func len*(an: Analysis): int =
  ## The number of arms.
  an.arms.len

# Separating two arms -----------------------------------------------------------------

func primWork(lits: int, x: Closure, y: Closure = nil): int =
  ## The work of asking `lits` literals of `x` and `y`: one unit a literal,
  ## and one for each primitive it is tried against (`isAcc`, `othAcc`). An
  ## arm that is a union of many maps can have a primitive for each: a
  ## 443 KB document within the budget made 6.4 x 10^10 checks, 440 s on
  ## the Mac in release (Fable's second addendum B4).
  lits * (1 + x.prims.len + (if y.isNil: 0 else: y.prims.len))

func scalarSplits(t: LitTable, x, y: Closure, ls: openArray[int]): bool =
  ## The scalar-literal test, with outcomes for `ls`, drops `x` or `y` under
  ## every outcome.
  if x.ns and y.ns:
    return false
  if t.othAcc(x, ls) and t.othAcc(y, ls):
    return false
  for id in ls:
    if t.isAcc(x, id) and t.isAcc(y, id):
      return false
  true

func tupleSplits(x, y: Closure, ls: openArray[uint64]): bool =
  if x.na and y.na:
    return false
  if x.lenOth and y.lenOth:
    return false
  for n in ls:
    if x.lenAcc(n) and y.lenAcc(n):
      return false
  true

func fieldSplits(
    an: Analysis, a, b: ArmProfile, f: int, ls: openArray[int], pairFacts: bool
): bool =
  ## The map-field-literal test of field `f` drops arm `a` or `b` under every
  ## outcome. With `pairFacts` its literals are the pair's own; otherwise `ls`.
  let (ia, ib) = (a.fieldIndex(f), b.fieldIndex(f))
  if a.absAcc(ia) and b.absAcc(ib):
    return false
  if a.top.nm and b.top.nm:
    return false
  if ia < 0 or ib < 0:
    # One arm has no map node with the field: it keeps no present outcome.
    return true
  let (va, vb) = (a.fields[ia].value, b.fields[ib].value)
  # `isAcc` and `valueOth` try each primitive for each literal (`primWork`).
  an.budget.spend(
    work = primWork(
      if pairFacts:
        va.lits.len + vb.lits.len
      else:
        ls.len,
      va,
      vb,
    )
  )
  let own = (if pairFacts: mergeIds(va.lits, vb.lits) else: @ls)
  if an.lits.valueOth(va, own) and an.lits.valueOth(vb, own):
    return false
  for id in own:
    if an.lits.isAcc(va, id) and an.lits.isAcc(vb, id):
      return false
  true

func splits(an: Analysis, i, j: int, pairFacts: bool): bool =
  ## Some test separates arms `i` and `j`: with the pair's own literals, tuple
  ## lengths and fields (`pairFacts`), or with every arm's.
  let (a, b) = (an.arms[i], an.arms[j])
  an.budget.spend(work = 1)
  if (a.top.majors and b.top.majors) == 0 and not a.top.wild and not b.top.wild:
    return true
  an.budget.spend(
    work =
      if pairFacts:
        primWork(a.top.lits.len + b.top.lits.len, a.top, b.top) + a.top.lens.len +
          b.top.lens.len
      else:
        primWork(an.allLits.len, a.top, b.top) + an.allLens.len
  )
  let ls =
    if pairFacts:
      mergeIds(a.top.lits, b.top.lits)
    else:
      an.allLits
  if scalarSplits(an.lits, a.top, b.top, ls):
    return true
  let ns =
    if pairFacts:
      mergeLens(a.top.lens, b.top.lens)
    else:
      an.allLens
  if tupleSplits(a.top, b.top, ns):
    return true
  if a.top.nm and b.top.nm:
    return false # both keep the not-applicable outcome of every field test
  # The pair's unit covers its first field test; each further one is a unit
  # of work, so arms with many fields cannot make pairs cost more than the
  # budget counts.
  var tests = 0
  template look() =
    if tests > 0:
      an.budget.spend(work = 1)
    inc tests
    if an.budget.over:
      return false # the caller refuses the choice

  # A field one arm requires and the other has no map node with separates them
  # (`fieldSplits`): looked up first, by the arms' required fields, so that a
  # pair costs a lookup and not the walk over every field the two arms list.
  for (x, y) in [(a, b), (b, a)]:
    for f in x.required:
      look()
      if y.fieldIndex(f) < 0:
        return true
  # Fields that neither arm has never separate them where the major type does
  # not: both arms can then be absent, or neither is a map.
  var (p, q) = (0, 0)
  while p < a.fields.len or q < b.fields.len:
    var f: int
    if q >= b.fields.len or (p < a.fields.len and a.fields[p].field < b.fields[q].field):
      f = a.fields[p].field
      inc p
    elif p >= a.fields.len or b.fields[q].field < a.fields[p].field:
      f = b.fields[q].field
      inc q
    else:
      f = a.fields[p].field
      inc p
      inc q
    look()
    if pairFacts:
      if an.fieldSplits(a, b, f, [], true):
        return true
    elif an.fieldSplits(a, b, f, an.fieldLitsOf(f), false):
      return true
  false

# Partition refinement ----------------------------------------------------------------
#
# A cheap first pass. For one test, each arm has keys that two arms must share
# for the test not to separate them (with the pair's own literals): an outcome
# without a literal (absent, not applicable, ...), one of its own literals or
# lengths, and "other" when the arm can be a value beyond its own literals or
# lengths (it can then share another arm's literal, or the other outcome).
# Arms the test's keys do not connect are separated by it, so the arms split
# into blocks, and only pairs within a block are checked one by one.

type
  KeyKind = enum
    kkLit
    kkLen
    kkMajor
    kkAbsent
    kkNotMap
    kkNotScalar
    kkNotArray
    kkOther
    kkRest

  UnionFind = object
    parent: seq[int]

func initUnionFind(n: int): UnionFind =
  result.parent = newSeq[int](n)
  for i in 0 ..< n:
    result.parent[i] = i

func find(u: var UnionFind, x: int): int =
  var x = x
  while u.parent[x] != x:
    u.parent[x] = u.parent[u.parent[x]]
    x = u.parent[x]
  x

func join(u: var UnionFind, a, b: int) =
  let (ra, rb) = (u.find(a), u.find(b))
  if ra != rb:
    u.parent[max(ra, rb)] = min(ra, rb)

type Keys = object
  items: seq[(KeyKind, uint64)]
  other: bool ## the arm can be a value beyond its own literals or lengths
  literal: bool ## the arm has a literal or length key

func components(keys: openArray[Keys]): seq[int] =
  ## The component of each element, as the root element's index.
  var u = initUnionFind(keys.len)
  var first: Table[(KeyKind, uint64), int]
  var anyOther = false
  for k in keys:
    anyOther = anyOther or k.other
  for i, k in keys:
    for key in k.items:
      let at = first.mgetOrPut(key, i)
      u.join(i, at)
    if anyOther and (k.other or k.literal):
      let at = first.mgetOrPut((kkOther, 0'u64), i)
      u.join(i, at)
  for i in 0 ..< keys.len:
    result.add(u.find(i))

func scalarKeys(an: Analysis, i: int): Keys =
  let c = an.arms[i].top
  if c.ns:
    result.items.add((kkNotScalar, 0'u64))
  for id in c.lits:
    result.items.add((kkLit, uint64(id)))
  result.literal = c.lits.len > 0
  an.budget.spend(work = primWork(c.lits.len, c) - c.lits.len)
  result.other = an.lits.othAcc(c, c.lits)

func tupleKeys(an: Analysis, i: int): Keys =
  let c = an.arms[i].top
  if c.na:
    result.items.add((kkNotArray, 0'u64))
  for n in c.lens:
    result.items.add((kkLen, n))
  result.literal = c.lens.len > 0
  result.other = c.lenOth

func majorKeys(an: Analysis, i: int): Keys =
  for m in 0'u8 .. 7'u8:
    if an.arms[i].top.hasMajor(m):
      result.items.add((kkMajor, uint64(m)))

func fieldKeys(an: Analysis, i, f: int, values = true): Keys =
  ## Without `values`, only the keys without a literal: all that can join an
  ## arm to arms without the field.
  let a = an.arms[i]
  let at = a.fieldIndex(f)
  if a.absAcc(at):
    result.items.add((kkAbsent, 0'u64))
  if a.top.nm:
    result.items.add((kkNotMap, 0'u64))
  if at >= 0 and values:
    let v = a.fields[at].value
    for id in v.lits:
      result.items.add((kkLit, uint64(id)))
    result.literal = v.lits.len > 0
    an.budget.spend(work = primWork(v.lits.len, v) - v.lits.len)
    result.other = an.lits.valueOth(v, v.lits)

type
  Blocks = object
    ## The arms in blocks. A block's list may still hold arms moved out of it
    ## since (`blockOf` says where each arm is); `live` drops them.
    members: seq[seq[int]]
    size: seq[int]
    withMaps, notMaps: seq[int] ## arms with a map node; with another node
    blockOf: seq[int]

  WholeTest = enum
    wtMajor
    wtScalar
    wtTuple

func live(bs: var Blocks, b: int): seq[int] =
  var kept: seq[int]
  for i in bs.members[b]:
    if bs.blockOf[i] == b:
      kept.add(i)
  bs.members[b] = kept
  kept

func moveOut(bs: var Blocks, an: Analysis, b: int, part: seq[int]) =
  ## Moves the arms of `part` out of block `b` into a new block.
  let idx = bs.members.len
  bs.members.add(part)
  bs.size.add(part.len)
  bs.withMaps.add(0)
  bs.notMaps.add(0)
  for i in part:
    bs.blockOf[i] = idx
    let c = an.arms[i].top
    if c.hasMaps:
      dec bs.withMaps[b]
      inc bs.withMaps[idx]
    if c.nm:
      dec bs.notMaps[b]
      inc bs.notMaps[idx]
  bs.size[b] -= part.len

func keysOf(an: Analysis, t: WholeTest, i: int): Keys =
  case t
  of wtMajor:
    an.majorKeys(i)
  of wtScalar:
    an.scalarKeys(i)
  of wtTuple:
    an.tupleKeys(i)

func splitWhole(bs: var Blocks, an: Analysis, b: int, t: WholeTest): bool =
  ## Splits block `b` by the components of test `t`'s keys over all its arms.
  let members = bs.live(b)
  var keys: seq[Keys]
  var held = 0
  for i in members:
    keys.add(an.keysOf(t, i))
    let k = keys[^1].items.len + 1
    an.budget.spend(work = k, held = k)
    held += k
    if an.budget.over:
      an.budget.spend(held = -held)
      return false # the caller refuses the choice
  let comp = components(keys)
  an.budget.spend(held = -held)
  var parts: Table[int, seq[int]]
  var roots: seq[int]
  for k, i in members:
    if comp[k] notin parts:
      roots.add(comp[k])
    parts.mgetOrPut(comp[k], @[]).add(i)
  for r in roots[1 .. ^1]:
    bs.moveOut(an, b, parts.getOrDefault(r))
  roots.len > 1

func splitByField(bs: var Blocks, an: Analysis, b, f: int, present: seq[int]): bool =
  ## Splits block `b` by field `f`'s keys, reading only the arms `present`
  ## that have the field: the rest of the block is one element, which can be
  ## absent (an arm with a map node) or not a map. The values' literals only
  ## join present arms to each other, so one present arm needs none of them
  ## (Fable's addendum A3.1: 16,000 arms each with a field of 33,500
  ## literals).
  var keys: seq[Keys]
  var notMapsPresent = 0
  var held = 0
  for i in present:
    keys.add(an.fieldKeys(i, f, values = present.len > 1))
    let k = keys[^1].items.len + 1
    an.budget.spend(work = k, held = k)
    held += k
    if an.budget.over:
      an.budget.spend(held = -held)
      return false # the caller refuses the choice
    if an.arms[i].top.nm:
      inc notMapsPresent
  let restLen = bs.size[b] - present.len
  if restLen > 0:
    var rest = Keys(items: @[(kkRest, 0'u64)])
    if bs.withMaps[b] - present.len > 0:
      rest.items.add((kkAbsent, 0'u64))
    if bs.notMaps[b] - notMapsPresent > 0:
      rest.items.add((kkNotMap, 0'u64))
    keys.add(rest)
  let comp = components(keys)
  an.budget.spend(held = -held)
  let restRoot = (if restLen > 0: comp[^1] else: -1)
  var parts: Table[int, seq[int]]
  var roots: seq[int]
  for k, i in present:
    if comp[k] notin parts:
      roots.add(comp[k])
    parts.mgetOrPut(comp[k], @[]).add(i)
  # The rest's component stays; without a rest, so does the first.
  var stays = restRoot
  if stays < 0 and roots.len > 0:
    stays = roots[0]
  var split = false
  for r in roots:
    if r != stays:
      bs.moveOut(an, b, parts.getOrDefault(r))
      split = true
  split

func refine(an: Analysis): Blocks =
  ## Blocks of arms such that arms in different blocks are separable.
  let n = an.arms.len
  result.members = @[newSeq[int]()]
  result.size = @[n]
  result.withMaps = @[0]
  result.notMaps = @[0]
  result.blockOf = newSeq[int](n)
  for i in 0 ..< n:
    result.members[0].add(i)
    if an.arms[i].top.hasMaps:
      inc result.withMaps[0]
    if an.arms[i].top.nm:
      inc result.notMaps[0]
  for pass in 0 ..< 8:
    if an.budget.over:
      return
    var changed = false
    for t in WholeTest:
      var b = 0
      while b < result.members.len:
        if result.size[b] >= 2:
          changed = result.splitWhole(an, b, t) or changed
        inc b
    for f in 0 ..< an.fieldNames.len:
      an.budget.spend(work = 1 + an.withField[f].len)
      if an.budget.over:
        return
      var byBlock: Table[int, seq[int]]
      var order: seq[int]
      for i in an.withField[f]:
        let b = result.blockOf[i]
        if b notin byBlock:
          order.add(b)
        byBlock.mgetOrPut(b, @[]).add(i)
      for b in order:
        if result.size[b] >= 2:
          changed = result.splitByField(an, b, f, byBlock.getOrDefault(b)) or changed
    if not changed:
      break

# Steps of the construction -------------------------------------------------------------

type
  StepFrom* = object
    ## [IMPL] (DECISIONS G1073) Where the construction starts looking for a
    ## node's test: at its parent's test and field. A test under which one
    ## outcome keeps every arm of a set keeps every arm of a subset too (fewer
    ## candidates have fewer literals and lengths, and a value no outcome lists
    ## is `other`), so no test before the parent's makes progress below it.
    test: PlanTest
    field: int ## with `ptFieldLiteral`: the first field id to look at

  Step* = object
    ## One node of the §3.1 construction: the first test that makes progress on
    ## the candidate arms, its outcomes in the plan's order, and the arms each
    ## keeps (ascending).
    test*: PlanTest
    field*: string
    outcomes*: seq[Outcome]
    kept*: seq[seq[int]]
    at*: StepFrom ## where the steps below it start looking
    big*: bool
      ## [IMPL] (DECISIONS G1073) its tables would list more than `stepAt`'s
      ## `maxEntries`: only the outcomes that are not a literal or a length are
      ## listed (absent, other, not applicable), and the value's own outcome is
      ## found in the arms (`compactOutcome`)

func tableEntries(s: Step): int =
  ## [IMPL] (DECISIONS G1073) What a step's tables hold, in entries of 8
  ## bytes: 16 for each outcome, one for each arm an outcome keeps, and
  ## `KeptOverhead`.
  result = KeptOverhead + 16 * s.outcomes.len
  for k in s.kept:
    result += k.len

func sortedByEncoding(an: Analysis, ids: var seq[int]) =
  ## [SPEC COMMITMENT §3.1] Outcomes in a fixed order, so the plan never
  ## depends on arm order: literals by their encoded bytes.
  let t = an.lits
  ids.sort(
    proc(a, b: int): int =
      cmp(t.encs[a], t.encs[b])
  )

func progress(kept: openArray[seq[int]], n: int): bool =
  for k in kept:
    if k.len == n:
      return false
  true

func lowerField(a: ArmProfile, f: int): int =
  ## The index of the first of `a.fields` whose id is at least `f`.
  var (lo, hi) = (0, a.fields.len)
  while lo < hi:
    let mid = (lo + hi) div 2
    if a.fields[mid].field < f:
      lo = mid + 1
    else:
      hi = mid
  lo

func stepAt*(
    an: Analysis,
    cands: openArray[int],
    work: var int,
    start = StepFrom(),
    fields = true,
    maxEntries = high(int),
): Opt[Step] =
  ## [SPEC COMMITMENT §3.1] The construction's node for the candidate arms
  ## `cands` (ascending, at least two): none when no test makes progress.
  ## `start` is the parent node's `at`, or the default at the root. `work`
  ## grows by the arm-test pairs looked at. Without `fields`, none also when
  ## only a map-field test would make progress: a call walks those steps
  ## (`fieldWalk`, `spineWalk`) and never builds one. A literal or length step
  ## whose tables would list more than `maxEntries` (`tableEntries` without
  ## `KeptOverhead`) is `big`: its
  ## size is counted from the arms' own lists before anything is built, and
  ## its literal and length outcomes are not built.
  let n = cands.len
  # 1. The CBOR major type.
  if start.test == ptMajorType:
    var majors: array[8, seq[int]]
    for i in cands:
      for m in 0'u8 .. 7'u8:
        if an.arms[i].top.hasMajor(m):
          majors[m].add(i)
    work += n
    if progress(majors, n):
      var s = Step(test: ptMajorType, at: StepFrom(test: ptMajorType))
      for m in 0'u8 .. 7'u8:
        s.outcomes.add(Outcome(kind: ocMajor, major: m))
        s.kept.add(majors[m])
      return Opt.some(s)
  # 2. The scalar literal.
  block scalar:
    if start.test > ptScalarLiteral:
      break scalar
    var notScalar: seq[int]
    for i in cands:
      if an.arms[i].top.ns:
        notScalar.add(i)
    work += n
    if notScalar.len == n:
      break scalar
    var ls: seq[int]
    var seen: HashSet[int]
    for i in cands:
      for id in an.arms[i].top.lits:
        if not seen.containsOrIncl(id):
          ls.add(id)
    # [IMPL] (DECISIONS G1073) The tables' size, from the arms' own lists: an
    # open arm counted once for each literal. Past `maxEntries`, only whether
    # the step makes progress is found: no literal every arm can be.
    var bound = 16 * (ls.len + 2) + 2 * n
    for i in cands:
      let c = an.arms[i].top
      bound += (if c.wild or c.prims.len > 0: ls.len else: c.lits.len)
    if bound > maxEntries:
      ls.sort()
      var count = newSeq[int](ls.len)
      var other: seq[int]
      for i in cands:
        let c = an.arms[i].top
        if c.wild:
          for p in 0 ..< ls.len:
            inc count[p]
          other.add(i)
          continue
        if c.prims.len == 0:
          for id in c.lits:
            inc count[ls.binarySearch(id)]
        else:
          for p, id in ls:
            if an.lits.isAcc(c, id):
              inc count[p]
          work += primWork(ls.len, c)
          if an.lits.othAcc(c, ls):
            other.add(i)
      work += n
      if n in count or other.len == n:
        break scalar
      return Opt.some(
        Step(
          test: ptScalarLiteral,
          outcomes: @[Outcome(kind: ocOther), Outcome(kind: ocNotApplicable)],
          kept: @[other, notScalar],
          at: StepFrom(test: ptScalarLiteral),
          big: true,
        )
      )
    an.sortedByEncoding(ls)
    var at: Table[int, int]
    for p, id in ls:
      at[id] = p
    var byLit = newSeq[seq[int]](ls.len)
    var other: seq[int]
    var sorted = ls
    sorted.sort()
    for i in cands:
      let c = an.arms[i].top
      if c.wild:
        for p in 0 ..< ls.len:
          byLit[p].add(i)
        other.add(i)
        continue
      if c.prims.len == 0:
        for id in c.lits:
          byLit[at.getOrDefault(id)].add(i)
      else:
        for p, id in ls:
          if an.lits.isAcc(c, id):
            byLit[p].add(i)
        work += primWork(ls.len, c)
        if an.lits.othAcc(c, sorted):
          other.add(i)
    work += n
    var kept = byLit
    kept.add(other)
    kept.add(notScalar)
    if progress(kept, n):
      var s =
        Step(test: ptScalarLiteral, kept: kept, at: StepFrom(test: ptScalarLiteral))
      for id in ls:
        s.outcomes.add(Outcome(kind: ocLiteral, literal: an.lits.values[id]))
      s.outcomes.add(Outcome(kind: ocOther))
      s.outcomes.add(Outcome(kind: ocNotApplicable))
      return Opt.some(s)
  # 3. The fixed tuple length.
  block lengths:
    if start.test > ptTupleLength:
      break lengths
    var notArray: seq[int]
    for i in cands:
      if an.arms[i].top.na:
        notArray.add(i)
    work += n
    if notArray.len == n:
      break lengths
    var ls: seq[uint64]
    var seen: HashSet[uint64]
    for i in cands:
      for l in an.arms[i].top.lens:
        if not seen.containsOrIncl(l):
          ls.add(l)
    ls.sort()
    # [IMPL] (DECISIONS G1073) As the scalar step: the size first.
    var bound = 16 * (ls.len + 2) + 2 * n
    for i in cands:
      let c = an.arms[i].top
      bound += (if c.lenOth: ls.len else: c.lens.len)
    if bound > maxEntries:
      var count = newSeq[int](ls.len)
      var other: seq[int]
      for i in cands:
        let c = an.arms[i].top
        if c.lenOth:
          for p in 0 ..< ls.len:
            inc count[p]
          other.add(i)
        else:
          for l in c.lens:
            inc count[ls.binarySearch(l)]
      work += n * (ls.len + 1)
      if n in count or other.len == n:
        break lengths
      return Opt.some(
        Step(
          test: ptTupleLength,
          outcomes: @[Outcome(kind: ocOther), Outcome(kind: ocNotApplicable)],
          kept: @[other, notArray],
          at: StepFrom(test: ptTupleLength),
          big: true,
        )
      )
    var kept = newSeq[seq[int]](ls.len)
    var other: seq[int]
    for i in cands:
      let c = an.arms[i].top
      for p, l in ls:
        if c.lenAcc(l):
          kept[p].add(i)
      if c.lenOth:
        other.add(i)
    work += n * (ls.len + 1)
    kept.add(other)
    kept.add(notArray)
    if progress(kept, n):
      var s = Step(test: ptTupleLength, kept: kept, at: StepFrom(test: ptTupleLength))
      for l in ls:
        s.outcomes.add(Outcome(kind: ocLength, length: l))
      s.outcomes.add(Outcome(kind: ocOther))
      s.outcomes.add(Outcome(kind: ocNotApplicable))
      return Opt.some(s)
  # 4. Map fields, in canonical field-name order (field ids are in that
  # order): the candidates' fields merged as they are needed, so that a step
  # costs what it looks at, not the size of every candidate's maps.
  if not fields:
    return Opt.none(Step)
  let first = (if start.test == ptFieldLiteral: start.field else: 0)
  var withMaps, notMaps = 0
  var next: HeapQueue[(int, int, int)] # (field, arm, its index in the arm's fields)
  for i in cands:
    let a = an.arms[i]
    if a.top.hasMaps:
      inc withMaps
    if a.top.nm:
      inc notMaps
    let at = a.lowerField(first)
    if at < a.fields.len:
      next.push((a.fields[at].field, i, at))
  work += n
  if notMaps == n:
    return Opt.none(Step)
  while next.len > 0:
    let f = next[0][0]
    var present: seq[int]
    var absentPresent = 0
    while next.len > 0 and next[0][0] == f:
      let (_, i, at) = next.pop()
      present.add(i)
      if an.arms[i].absAcc(at):
        inc absentPresent
      if at + 1 < an.arms[i].fields.len:
        next.push((an.arms[i].fields[at + 1].field, i, at + 1))
    work += present.len + 1
    # The absent outcome keeps the arms with a map node lacking the field.
    if withMaps - present.len + absentPresent == n:
      continue
    var ls: seq[int]
    var prims = 0 ## the present arms' values' primitives, each tried per literal
    if present.len == n:
      # Every arm has the field: a literal or other outcome may keep them all.
      var seen: HashSet[int]
      for i in present:
        let a = an.arms[i]
        let v = a.fields[a.fieldIndex(f)].value
        prims += v.prims.len
        for id in v.lits:
          if not seen.containsOrIncl(id):
            ls.add(id)
      var sorted = ls
      sorted.sort()
      var all = true
      for i in present:
        let a = an.arms[i]
        if not an.lits.valueOth(a.fields[a.fieldIndex(f)].value, sorted):
          all = false
          break
      if all:
        continue
      var blocked = false
      for id in ls:
        var every = true
        for i in present:
          let a = an.arms[i]
          if not an.lits.isAcc(a.fields[a.fieldIndex(f)].value, id):
            every = false
            break
        if every:
          blocked = true
          break
      work += (n + prims) * (ls.len + 1)
      if blocked:
        continue
    else:
      var seen: HashSet[int]
      for i in present:
        let a = an.arms[i]
        let v = a.fields[a.fieldIndex(f)].value
        prims += v.prims.len
        for id in v.lits:
          if not seen.containsOrIncl(id):
            ls.add(id)
    # Progress: build the outcomes, if their tables are within `maxEntries`,
    # counted first from the present arms' own lists (an open value once for
    # each literal) [IMPL] (DECISIONS G1073). A big step lists only the
    # absent, other and not-applicable arms.
    var bound = 16 * (ls.len + 3) + 3 * n
    for i in present:
      let a = an.arms[i]
      let v = a.fields[a.fieldIndex(f)].value
      bound += (if v.wild or v.prims.len > 0: ls.len else: v.lits.len)
    let big = bound > maxEntries
    if not big:
      an.sortedByEncoding(ls)
    var sorted = ls
    sorted.sort()
    var s = Step(
      test: ptFieldLiteral,
      field: an.fieldNames[f],
      at: StepFrom(test: ptFieldLiteral, field: f),
      big: big,
    )
    var absent, other, notMap: seq[int]
    var byLit = newSeq[seq[int]](if big: 0 else: ls.len)
    for i in cands:
      let a = an.arms[i]
      let at = a.fieldIndex(f)
      if a.absAcc(at):
        absent.add(i)
      if a.top.nm:
        notMap.add(i)
      if at >= 0:
        let v = a.fields[at].value
        if not big:
          for p, id in ls:
            if an.lits.isAcc(v, id):
              byLit[p].add(i)
        if an.lits.valueOth(v, sorted):
          other.add(i)
    # A big step looks each arm up once; the outcomes cost arms x literals.
    work += (if big: 2 * n + present.len else: (n + prims) * (ls.len + 2))
    s.outcomes.add(Outcome(kind: ocAbsent))
    s.kept.add(absent)
    if not big:
      for p, id in ls:
        s.outcomes.add(Outcome(kind: ocLiteral, literal: an.lits.values[id]))
        s.kept.add(byLit[p])
    s.outcomes.add(Outcome(kind: ocOther))
    s.kept.add(other)
    s.outcomes.add(Outcome(kind: ocNotApplicable))
    s.kept.add(notMap)
    return Opt.some(s)
  Opt.none(Step)

# Validity ------------------------------------------------------------------------------

type Verdict* = enum
  vValid ## a selection plan separates the arms
  vInseparable ## no selection plan separates them
  vTooManySets
    ## [IMPL-DECISION G1073] deciding needs more than `MaxArmSets` arm sets or
    ## `MaxSearchWork` units of work

const searchBounds* =
  $MaxArmSets & " arm sets, " & $MaxSearchWork & " units of work or " & $MaxAnalysisHeld &
  " held entries" ## The bounds of the choice analysis, as refusals name them.

func setKey(cands: openArray[int]): string =
  result = newStringOfCap(cands.len * 4)
  for i in cands:
    for shift in [24, 16, 8, 0]:
      result.add(char((i shr shift) and 0xff))

func verdict*(an: Analysis, maxSets = MaxArmSets): Verdict =
  ## [SPEC COMMITMENT §3.1] Whether the plan construction succeeds, without
  ## building the plan (G1073). Refused (`vTooManySets`) past `maxSets` arm
  ## sets in the rare search, or once the document's analysis has spent its
  ## budget, here or before.
  if an.budget.over:
    return vTooManySets
  let n = an.arms.len
  if n <= 1:
    return vValid
  for a in an.arms:
    if a.top.wild:
      return vInseparable # it keeps every outcome of every test
  # The pairs no test separates with their own facts.
  var blocks = an.refine()
  if an.budget.over:
    return vTooManySets
  var partners = newSeq[seq[int]](n)
  var bad = false
  for b in 0 ..< blocks.members.len:
    let members = blocks.live(b)
    for x in 0 ..< members.len:
      for y in x + 1 ..< members.len:
        let (i, j) = (members[x], members[y])
        let split = an.splits(i, j, pairFacts = true)
        if an.budget.over:
          return vTooManySets
        if split:
          continue
        let anyLits = an.splits(i, j, pairFacts = false)
        if an.budget.over:
          return vTooManySets
        if not anyLits:
          # Not even every arm's literals separate them: no node can.
          return vInseparable
        partners[i].add(j)
        partners[j].add(i)
        an.budget.spend(held = 2)
        bad = true
  if not bad:
    return vValid
  # The rare shape: follow the construction into the branches that hold such a
  # pair, deciding each arm set once.
  var decided: HashSet[string]
  var stack: seq[(seq[int], StepFrom)]
  var all: seq[int]
  for i in 0 ..< n:
    all.add(i)
  stack.add((all, StepFrom()))
  while stack.len > 0:
    let (cands, start) = stack.pop()
    let key = setKey(cands)
    if decided.containsOrIncl(key):
      continue
    an.budget.spend(held = cands.len)
    if decided.len > maxSets or an.budget.over:
      return vTooManySets
    let step = an.stepAt(cands, an.budget.work, start)
    if step.isNone:
      return vInseparable
    for kept in step.get.kept:
      if kept.len < 2:
        continue
      var inKept: HashSet[int]
      for i in kept:
        inKept.incl(i)
      var holds = false
      for i in kept:
        for j in partners[i]:
          if j in inKept:
            holds = true
            break
        if holds:
          break
      if holds:
        stack.add((kept, step.get.at))
  vValid

# The plan tree, for describing ---------------------------------------------------------

func buildPlan(
    an: Analysis,
    cands: seq[int],
    start: StepFrom,
    count: var int,
    maxNodes: int,
    work: var int,
): Result[SelectionPlan, Verdict] =
  inc count
  if count > maxNodes:
    return err(vTooManySets)
  if cands.len == 1:
    return ok(SelectionPlan(leaf: true, arm: cands[0]))
  let step = an.stepAt(cands, work, start).valueOr:
    return err(vInseparable)
  var node = SelectionPlan(leaf: false, test: step.test, field: step.field)
  for k, o in step.outcomes:
    if step.kept[k].len == 0:
      node.branches.add((o, SelectionPlan(nil)))
    else:
      let child = ?an.buildPlan(step.kept[k], step.at, count, maxNodes, work)
      node.branches.add((o, child))
  ok(node)

func planTree*(an: Analysis, maxNodes = MaxPlanNodes): Result[SelectionPlan, string] =
  ## [SPEC COMMITMENT §3.1] The selection plan itself, as the description
  ## format carries it; refused past `maxNodes` nodes [IMPL-DECISION G1073].
  case an.verdict
  of vInseparable:
    return err("no structural selection plan separates its arms")
  of vTooManySets:
    return err("deciding it needs more than " & searchBounds & " (DECISIONS G1073)")
  of vValid:
    discard
  var all: seq[int]
  for i in 0 ..< an.arms.len:
    all.add(i)
  var count, work = 0
  let plan = an.buildPlan(all, StepFrom(), count, maxNodes, work)
  if plan.isErr:
    # Only a valid choice gets here: the cap is the description format's.
    return err(
      "its selection plan has more than " & $maxNodes &
        " nodes, the description format's limit (DECISIONS G1073). The contract " &
        "is valid; its description cannot carry the plan. A field with its own " &
        "literal in each arm keeps a plan small"
    )
  ok(plan.get)

# Dispatching a value -------------------------------------------------------------------

type
  Dispatcher* = ref object
    ## [IMPL] (DECISIONS G1073) One step of the construction compiled into
    ## tables: the outcome a value has, by its major type, its literal's
    ## encoding or its length, and the arms each outcome keeps.
    test: PlanTest
    field: string
    at: StepFrom ## where the steps below it start looking
    byLiteral: Table[string, int] ## encoding -> outcome
    byLength: Table[uint64, int]
    absent, other, notApplicable: int ## outcomes; -1 when the test has none
    children: seq[DispatchChild]
    compact: bool
      ## a big step (`Step.big`): `children` holds the absent, other and
      ## not-applicable outcomes, and a literal or length outcome's arms are
      ## found among `cands` for each value (`compactOutcome`)
    cands: seq[int] ## with `compact`: the step's candidate arms

  DispatchChild = object
    arms: seq[int] ## the arms the outcome keeps
    next: Dispatcher ## built ahead for two arms or more; else nil

func compile*(an: Analysis, s: Step, cands: seq[int] = @[]): Dispatcher =
  ## `s` as tables; a big step keeps its candidates, `cands`, instead.
  result = Dispatcher(
    test: s.test,
    field: s.field,
    at: s.at,
    absent: -1,
    other: -1,
    notApplicable: -1,
    compact: s.big,
  )
  if s.big:
    result.cands = cands
  for k, o in s.outcomes:
    case o.kind
    of ocMajor:
      discard # outcome `m` is major type `m`
    of ocLiteral:
      result.byLiteral[encodedKey(o.literal)] = k
    of ocLength:
      result.byLength[o.length] = k
    of ocAbsent:
      result.absent = k
    of ocOther:
      result.other = k
    of ocNotApplicable:
      result.notApplicable = k
    result.children.add(DispatchChild(arms: s.kept[k]))

func lookupLiteral(d: Dispatcher, v: CborValue): int =
  ## The literal outcome of the scalar `v`, else the other outcome. In the
  ## marked scope the encoding is zeroed after the lookup [DECISIONS G276].
  var mine = encodedKey(v)
  result = d.byLiteral.getOrDefault(mine, d.other)
  wipeIfMarked(mine)

func outcomeOf(d: Dispatcher, v: CborValue): int =
  ## The one outcome of `d`'s test the decoded value `v` falls in.
  case d.test
  of ptMajorType:
    int(majorOf(v))
  of ptScalarLiteral:
    if not v.isScalar:
      d.notApplicable
    else:
      d.lookupLiteral(v)
  of ptTupleLength:
    if v.kind != ckArray:
      d.notApplicable
    else:
      d.byLength.getOrDefault(uint64(v.items.len), d.other)
  of ptFieldLiteral:
    if v.kind != ckMap:
      return d.notApplicable
    var value: CborValue = nil
    for (k, x) in v.entries:
      if k.kind == ckText and k.text == d.field:
        value = x
    if value.isNil:
      d.absent
    elif not value.isScalar:
      d.other # a literal is a scalar
    else:
      d.lookupLiteral(value)

func literalId(an: Analysis, x: CborValue): int =
  ## The id of the scalar `x` in the literal table, else -1. In the marked
  ## scope the encoding is zeroed after the lookup [DECISIONS G276].
  var mine = encodedKey(x)
  result = an.lits.ids.getOrDefault(mine, -1)
  wipeIfMarked(mine)

func compactKey(an: Analysis, d: Dispatcher, v: CborValue): (int, int) =
  ## [IMPL] (DECISIONS G1073 item 11) At a compact step, the outcome of `v`:
  ## `(k, -1)` for the outcome `d.children[k]` (absent, other or not
  ## applicable), else `(-1, key)` for the literal id or length `key` some
  ## candidate lists, as the step's tables would give it. Looks each candidate
  ## up once, in place.
  case d.test
  of ptMajorType:
    raiseAssert "a major-type step is never compact"
  of ptScalarLiteral:
    if not v.isScalar:
      return (d.notApplicable, -1)
    let id = an.literalId(v)
    if id >= 0:
      for i in d.cands:
        if an.arms[i].top.hasLit(id):
          return (-1, id)
  of ptTupleLength:
    if v.kind != ckArray:
      return (d.notApplicable, -1)
    let n = uint64(v.items.len)
    for i in d.cands:
      if an.arms[i].top.lens.binarySearch(n) >= 0:
        return (-1, v.items.len)
  of ptFieldLiteral:
    if v.kind != ckMap:
      return (d.notApplicable, -1)
    var value: CborValue = nil
    for (k, x) in v.entries:
      if k.kind == ckText and k.text == d.field:
        value = x
    if value.isNil:
      return (d.absent, -1)
    if value.isScalar:
      let id = an.literalId(value)
      if id >= 0:
        for i in d.cands:
          let a = an.arms[i]
          let at = a.fieldIndex(d.at.field)
          if at >= 0 and a.fields[at].value.hasLit(id):
            return (-1, id)
  (d.other, -1)

func compactArms(an: Analysis, d: Dispatcher, key: int): seq[int] =
  ## The arms a compact step's outcome `key` keeps (`compactKey`): those of
  ## its candidates that can be that literal or have that length.
  case d.test
  of ptMajorType:
    raiseAssert "a major-type step is never compact"
  of ptScalarLiteral:
    for i in d.cands:
      if an.lits.isAcc(an.arms[i].top, key):
        result.add(i)
  of ptTupleLength:
    for i in d.cands:
      if an.arms[i].top.lenAcc(uint64(key)):
        result.add(i)
  of ptFieldLiteral:
    for i in d.cands:
      let a = an.arms[i]
      let at = a.fieldIndex(d.at.field)
      if at >= 0 and an.lits.isAcc(a.fields[at].value, key):
        result.add(i)

type
  Selector* = object
    ## [IMPL] (DECISIONS G1073) How a choice selects an arm: its verdict and
    ## the first steps of its construction, built ahead.
    doc: int
    choice: SchemaNode
    verdict*: Verdict
    root: Dispatcher ## nil for a choice of one arm or an invalid one
    an: ref Analysis
      ## the choice's arms, for the steps past those built ahead; nil when
      ## every step is built ahead

  Spine = ref object
    ## [IMPL] (DECISIONS G1073) The map-field steps from a set of candidate
    ## arms for a map that has none of their fields: the path every map value
    ## takes until the first step whose field it has. Step `j` is at field
    ## `fields[j]`; its present arms are `arms[starts[j] ..< starts[j + 1]]`,
    ## with their field indices in `armAt`. A step's literals are not kept:
    ## a value collects them at the step it leaves the path at (`keptAt`).
    fields, starts, arms, armAt: seq[int]
    others: Table[int, seq[int]]
      ## a step -> the arms its other outcome keeps, stored the first time a
      ## value takes it: no longer than the step's own arms, which `size`
      ## counts. Collected for each value, a value outside an enumeration with
      ## one open arm cost an element 0.2 s (Fable's second addendum B3).
    firstAt: Table[int, int] ## a field id -> its first step
    byLit: Table[(int, int), seq[int]]
      ## [IMPL] (DECISIONS G1073 item 12) a step and a literal id -> the arms
      ## that outcome keeps, stored the first time a value takes it while the
      ## call's limit has room, 16 and its arms each: collected for every
      ## element, a list of 100,000 elements over 12,000 arms took 52 s
      ## (Fable's check of item 11's draft 2, point 4)
    notMaps: seq[int] ## the arms the first step keeps for a value not a map
    last: int ## the arm the path ends at; -1 when it keeps none
    room: int ## the size past which recording stops
    over: bool ## recording stopped

  WalkCache* = object
    ## Steps built during one validation or normalization: the one each value
    ## builds past the steps built ahead (a later value on the same path
    ## follows it), the spines of the map-field steps (built once per path,
    ## followed by every later value), and the selectors of choices no planned
    ## set prepared. Local to the call; nothing shared changes. The kept steps
    ## and spines list at most `maxKept` arms, fields and literals; past that,
    ## they are built and not kept. The selectors are one per choice of the
    ## schema, so the schema bounds them.
    analyzer: Analyzer
    steps: Table[(pointer, int), Dispatcher]
    spines: Table[(pointer, int, int), Spine]
      ## by the step and outcome the map-field steps start at, or by the spine,
      ## step and outcome a value left it at
    selectors: Table[(int, pointer), Selector]
    outcomes: Table[(pointer, int), seq[int]]
      ## a compact step's outcome, by the step and the literal or length: the
      ## arms it keeps, found once per call while the limit has room
    kept: int ## the arms (and spines' fields and literals) kept
    maxKept: int

func initWalkCache*(maxKept = MaxKeptArms): WalkCache =
  WalkCache(analyzer: initAnalyzer(), maxKept: maxKept)

func size(p: Spine): int =
  KeptOverhead + p.fields.len + p.arms.len + p.notMaps.len

func keptArms*(c: WalkCache): int =
  ## What the steps and spines `c` keeps count towards its limit: the arms and
  ## fields they list, and `KeptOverhead` each.
  c.kept

func expand(
    an: Analysis,
    d: Dispatcher,
    work: var int,
    budget: int,
    built: var seq[(Dispatcher, int)],
): bool =
  ## Builds the steps below `d` that are not built yet, breadth first, while
  ## `work` stays within `budget`: whether every outcome of two arms or more
  ## got its step. Each step is charged the work of finding it and its
  ## entries (`tableEntries`). [IMPL] (DECISIONS G1073) A step whose entries do not
  ## fit what is left is not built: its entries are not charged, so a later
  ## small step still is (Fable's review of item 11's plan, change 2). Each
  ## step built is recorded in `built`, by its parent and outcome.
  var queue = @[d]
  var head = 0
  result = true
  while head < queue.len:
    let x = queue[head]
    inc head
    for k in 0 ..< x.children.len:
      if x.children[k].arms.len < 2:
        continue
      if not x.children[k].next.isNil:
        queue.add(x.children[k].next)
        continue
      if work >= budget:
        result = false
        continue
      let s = an.stepAt(
        x.children[k].arms, work, x.at, maxEntries = budget - work - KeptOverhead
      )
      if s.isNone or s.get.big or work + s.get.tableEntries > budget:
        result = false
        continue
      work += s.get.tableEntries
      x.children[k].next = an.compile(s.get)
      built.add((x, k))
      queue.add(x.children[k].next)

func heldSize(an: Analysis): int =
  ## [IMPL] (DECISIONS G1073) About what a kept analysis holds, in entries: 8
  ## for each field of each arm (Fable's review of item 11's plan, change 4).
  for x in an.arms:
    result += 8 * x.fields.len

func prepare*(
    a: var Analyzer,
    s: SchemaSet,
    doc: int,
    n: SchemaNode,
    work: var int,
    budget: int,
    rootRatio = RootRatio,
): Selector =
  ## The selector of the choice `n` of `s.docs[doc]`: its verdict, and its
  ## first steps built while `work` stays within `budget`. The root step is
  ## always built. When every step is built, the analysis is dropped: only
  ## steps past those built ahead read it (Fable's addendum A3.3).
  ##
  ## [IMPL] (DECISIONS G1073 item 11) The root's tables are built when they fit
  ## what is left of `budget`, or `rootRatio` entries an arm and
  ## `KeptOverhead`; else the root is compact (`Dispatcher.compact`), which
  ## holds its arms and no table. Steps below it count against `budget`, and
  ## may go past it by what the analysis would hold, which they replace; if
  ## the choice still is not complete, those steps are dropped and the
  ## analysis kept, without the lists only the verdict reads. Once the steps
  ## dropped so add up to `budget` over the set (`Analyzer.wasted`), no choice
  ## gets that allowance.
  let an = new Analysis
  an[] = a.analyze(s, doc, n)
  result = Selector(doc: doc, choice: n, verdict: an[].verdict)
  if result.verdict != vValid or an.arms.len < 2:
    return
  result.an = an
  var all: seq[int]
  for i in 0 ..< an.arms.len:
    all.add(i)
  # Compact exactly when its entries (`tableEntries`) fit neither what is
  # left of the budget nor `rootRatio` an arm and `KeptOverhead`: `stepAt`
  # counts them without `KeptOverhead` (Fable's check of draft 2, point 1).
  let limit = max(budget - work - KeptOverhead, rootRatio * all.len)
  let first = an[].stepAt(all, work, maxEntries = limit)
  doAssert first.isSome, "a valid choice has a first step"
  result.root = an[].compile(first.get, all)
  if not first.get.big:
    work += first.get.tableEntries
    var built: seq[(Dispatcher, int)]
    if an[].expand(result.root, work, budget, built):
      result.an = nil
    elif budget > 0 and a.wasted < budget:
      let mark = work
      built.setLen(0)
      if an[].expand(result.root, work, max(budget, work) + an[].heldSize, built):
        result.an = nil
      else:
        for (x, k) in built:
          x.children[k].next = nil
        a.wasted += work - mark
        work = mark
  if not result.an.isNil:
    an.allLits = @[]
    an.allLens = @[]
    an.fieldLits = nil
    an.withField = @[]
    for x in an.arms:
      x.required = @[]

type Held* = object
  ## [IMPL] (DECISIONS G1073 item 11) What selectors hold, counted for tests:
  ## the choices, their roots (compact or with tables), the steps built ahead,
  ## their outcomes and kept arms, and the analyses kept, with their arms and
  ## fields; for a planned set, the work of steps built past its budget and
  ## taken out again (`Analyzer.wasted`).
  choices*, compactRoots*, tableRoots*, steps*, outcomes*, kept*: int
  analyses*, arms*, fields*: int
  wasted*: int

func add*(h: var Held, sel: Selector) =
  inc h.choices
  if not sel.an.isNil:
    inc h.analyses
    h.arms += sel.an.arms.len
    for x in sel.an.arms:
      h.fields += x.fields.len
  if sel.root.isNil:
    return
  if sel.root.compact:
    inc h.compactRoots
  else:
    inc h.tableRoots
  var queue = @[sel.root]
  while queue.len > 0:
    let d = queue.pop()
    inc h.steps
    h.outcomes += d.children.len
    for c in d.children:
      h.kept += c.arms.len
      if not c.next.isNil:
        queue.add(c.next)

func selectorFor*(c: var WalkCache, s: SchemaSet, doc: int, n: SchemaNode): Selector =
  ## The selector of a choice no planned set prepared, built once per call,
  ## with a budget of its own, since a call can meet choices of several
  ## documents. Analysed alone, a choice can cost more than in its document,
  ## whose choices share the closures of the declarations they name, so a
  ## selector built here can refuse a choice its document's acceptance
  ## passed (Fable's second addendum B6).
  let k = (doc, cast[pointer](n))
  c.selectors.withValue(k, found):
    return found[]
  c.analyzer.startDocument()
  var work = 0
  result = c.analyzer.prepare(s, doc, n, work, 0)
  c.selectors[k] = result

func liveArm(mark: openArray[int], gen: int, cands: openArray[int]): int =
  ## The one arm of `cands` still marked `gen`.
  for i in cands:
    if mark[i] == gen:
      return i
  -1

func literalsOf(vals: openArray[Closure]): seq[int] =
  ## The literals of `vals`, ascending by id. Arms whose field names one
  ## declaration share its closure, which is read once: read for each arm,
  ## 490 arms naming one 33,500-literal enumeration cost each new path
  ## 1.6 x 10^7 literals (Fable's second addendum B7).
  var seen: HashSet[int]
  var read: HashSet[pointer]
  for w in vals:
    if read.containsOrIncl(cast[pointer](w)):
      continue
    for l in w.lits:
      if not seen.containsOrIncl(l):
        result.add(l)
  result.sort()

func stepLiteral(an: Analysis, vals: openArray[Closure], x: CborValue): int =
  ## [SPEC COMMITMENT §3.1] At a map-field step whose present arms' values are
  ## `vals`, the outcome of `x`, the field's value: its literal id among the
  ## step's literals (the values' own), else -1 (another value).
  result = -1
  if x.isScalar:
    # In the marked scope the encoding is zeroed after the lookup [DECISIONS G276].
    var mine = encodedKey(x)
    result = an.lits.ids.getOrDefault(mine, -1)
    wipeIfMarked(mine)
    if result >= 0:
      for v in vals:
        if v.lits.binarySearch(result) >= 0:
          return
      result = -1 # not one of the step's literals: the other outcome

func otherKept(an: Analysis, vals: openArray[Closure]): seq[int] =
  ## The indices of the values `vals` of a map-field step's present arms that
  ## its other outcome keeps: the same for every value that takes it. The
  ## step's literals are collected only when a value with primitives needs
  ## them: collected for every step, they cost each element an enumeration's
  ## literals (16,000 arms of a 33,500-literal field took 2.4 ms an element in
  ## debug).
  var ls: seq[int]
  var collected = false
  for k, v in vals:
    # Without primitives, `valueOth` reads no literals: a value of literals
    # alone is never another scalar.
    if not collected and not v.wild and v.prims.len > 0:
      ls = vals.literalsOf()
      collected = true
    if an.lits.valueOth(v, ls):
      result.add(k)

func fieldOutcome(
    an: Analysis, vals: openArray[Closure], x: CborValue
): (seq[int], int) =
  ## [SPEC COMMITMENT §3.1] At a map-field step whose present arms' values are
  ## `vals`, the indices of those `x`, the field's value, keeps, and its
  ## outcome (`stepLiteral`).
  let id = an.stepLiteral(vals, x)
  if id < 0:
    return (an.otherKept(vals), id)
  for k, v in vals:
    if an.lits.isAcc(v, id):
      result[0].add(k)
  result[1] = id

func fieldWalk(
    an: Analysis, cands: openArray[int], first: int, v: CborValue, spine: Spine = nil
): Opt[int] =
  ## [IMPL] (DECISIONS G1073) The map-field steps of the construction from the
  ## candidate arms `cands` (ascending, at least two), starting at field id
  ## `first`, for the value `v` alone: the arm the steps lead to, as `stepAt`
  ## and `outcomeOf` would, step by step.
  ##
  ## `stepAt` builds every outcome of a step and starts the next step's field
  ## queue again, so a path of many steps costs arms × steps (Fable §4 item 1:
  ## arms `{f0: uint8} / {f1: uint8} / ...`, each step dropping one). Here one
  ## queue serves every step: the arms the value rules out are marked dead and
  ## their entries skipped, and only the outcome `v` takes is computed. Each
  ## candidate's field is looked at about once.
  ##
  ## The next step after a map-field step starts at the same field
  ## (`StepFrom`), so after progress the field is looked at again with the arms
  ## left, as `stepAt` would; only then does the queue move on.
  ##
  ## With `spine`, `v` is not read: the walk is a map's with none of the
  ## fields, and each step is recorded in `spine` (`spineWalk`), until it
  ## passes `spine.room`.
  var
    mark = newSeq[int](an.arms.len) ## `gen`: a live candidate
    gen = 1
    n, withMaps, notMaps = 0
    noMaps: seq[int] ## live candidates without a map node
    next: HeapQueue[(int, int, int)] # (field, arm, its index in the arm's fields)

  template enter(i: int) =
    mark[i] = gen
    inc n
    if an.arms[i].top.hasMaps:
      inc withMaps
    else:
      noMaps.add(i)
    if an.arms[i].top.nm:
      inc notMaps

  template kill(i: int) =
    mark[i] = 0
    dec n
    if an.arms[i].top.hasMaps:
      dec withMaps
    if an.arms[i].top.nm:
      dec notMaps

  template keepOnly(ks: seq[int]) =
    inc gen
    n = 0
    withMaps = 0
    notMaps = 0
    noMaps.setLen(0)
    for i in ks:
      enter(i)

  for i in cands:
    enter(i)
    let a = an.arms[i]
    let at = a.lowerField(first)
    if at < a.fields.len:
      next.push((a.fields[at].field, i, at))
  # The value's fields by id; the last of a repeated key, as `outcomeOf`.
  let isMap = not spine.isNil or v.kind == ckMap
  var given: Table[int, CborValue]
  if spine.isNil and isMap:
    for (k, x) in v.entries:
      if k.kind == ckText:
        let f = an.fieldNames.binarySearch(k.text)
        if f >= 0:
          given[f] = x
  doAssert notMaps != n, "a valid choice has a step at every node"
  var present, presentAt: seq[int]
  while true:
    doAssert next.len > 0, "a valid choice has a step at every node"
    let f = next[0][0]
    present.setLen(0)
    presentAt.setLen(0)
    while next.len > 0 and next[0][0] == f:
      let (_, i, at) = next.pop()
      if mark[i] != gen:
        continue # ruled out by an earlier step
      present.add(i)
      presentAt.add(at)
      if at + 1 < an.arms[i].fields.len:
        next.push((an.arms[i].fields[at + 1].field, i, at + 1))
    # The steps at `f`, as `stepAt` decides them for the live arms.
    while present.len > 0:
      var absentPresent = 0
      for j, i in present:
        if an.arms[i].absAcc(presentAt[j]):
          inc absentPresent
      if withMaps - present.len + absentPresent == n:
        break # the absent outcome keeps every arm
      # The step's literals decide whether it makes progress only when every
      # live arm has the field (the value's outcome reads them as it needs,
      # `fieldOutcome`): collected at every step, they cost each value an
      # enumeration's literals for every arm that has one (Fable's addendum
      # A3.1).
      var sorted: seq[int]
      if present.len == n:
        var vals: seq[Closure]
        for j, i in present:
          vals.add(an.arms[i].fields[presentAt[j]].value)
        sorted = vals.literalsOf()
      if present.len == n:
        var all = true
        for j, i in present:
          if not an.lits.valueOth(an.arms[i].fields[presentAt[j]].value, sorted):
            all = false
            break
        if all:
          break # the other outcome keeps every arm
        var blocked = false
        for id in sorted:
          var every = true
          for j, i in present:
            if not an.lits.isAcc(an.arms[i].fields[presentAt[j]].value, id):
              every = false
              break
          if every:
            blocked = true
            break
        if blocked:
          break # a literal outcome keeps every arm
      if not spine.isNil:
        if spine.fields.len == 0:
          for i in cands:
            if an.arms[i].top.nm:
              spine.notMaps.add(i)
        discard spine.firstAt.hasKeyOrPut(f, spine.fields.len)
        spine.fields.add(f)
        spine.starts.add(spine.arms.len)
        spine.arms.add(present)
        spine.armAt.add(presentAt)
        if spine.size > spine.room:
          spine.over = true
          return Opt.none(int)
      # Progress: the outcome `v` takes, and the arms it keeps.
      var one = -1 ## the arm left, when the kept arms are listed
      if not isMap:
        var ks: seq[int]
        for i in cands:
          if mark[i] == gen and an.arms[i].top.nm:
            ks.add(i)
        keepOnly(ks)
        if ks.len > 0:
          one = ks[0]
      elif f notin given:
        for j, i in present:
          if not an.arms[i].absAcc(presentAt[j]):
            kill(i)
        for i in noMaps:
          if mark[i] == gen:
            kill(i)
        noMaps.setLen(0)
      else:
        var vals: seq[Closure]
        for j, i in present:
          vals.add(an.arms[i].fields[presentAt[j]].value)
        var ks: seq[int]
        for k in an.fieldOutcome(vals, given.getOrDefault(f))[0]:
          ks.add(present[k])
        keepOnly(ks)
        if ks.len > 0:
          one = ks[0]
      if n <= 1:
        let arm =
          if n == 0:
            -1
          elif one >= 0:
            one
          else:
            liveArm(mark, gen, cands)
        if not spine.isNil:
          spine.starts.add(spine.arms.len)
          spine.last = arm
        return (if arm < 0: Opt.none(int) else: Opt.some(arm))
      doAssert notMaps != n, "a valid choice has a step at every node"
      var kept = 0
      for j in 0 ..< present.len:
        if mark[present[j]] == gen:
          present[kept] = present[j]
          presentAt[kept] = presentAt[j]
          inc kept
      present.setLen(kept)
      presentAt.setLen(kept)

func walk(an: Analysis, cands: seq[int], start: StepFrom, v: CborValue): Opt[int] =
  ## [IMPL] (DECISIONS G1073) The construction from the candidate arms `cands`
  ## (ascending, at least two) and the step position `start`, for `v` alone,
  ## with nothing kept: the arm `select` reaches. The steps before the map
  ## fields are `stepAt`'s (a major type, scalar or length test makes progress
  ## at most once on a path); the map-field steps are `fieldWalk`'s.
  var
    cands = cands
    start = start
    work = 0
  while start.test != ptFieldLiteral:
    # [IMPL] (DECISIONS G1073) Not the map-field step: built for one value, it
    # can cost arms x literals (Fable's item 11 review, "a related cost").
    # After a major type, scalar or length step the map fields start at the
    # first field.
    let s = an.stepAt(cands, work, start, fields = false)
    if s.isNone:
      return an.fieldWalk(cands, 0, v)
    let k = an.compile(s.get).outcomeOf(v)
    cands = s.get.kept[k]
    if cands.len == 0:
      return Opt.none(int)
    if cands.len == 1:
      return Opt.some(cands[0])
    start = s.get.at
  an.fieldWalk(cands, start.field, v)

func keptAt(
    an: Analysis, cache: var WalkCache, p: Spine, j: int, x: CborValue
): (seq[int], int) =
  ## The arms step `j` of `p` keeps for a map whose field there is `x`, as
  ## `fieldWalk` decides them, and the outcome: `x`'s literal id among the
  ## step's literals, else -1 (another value).
  var lit = -1
  if x.isScalar:
    lit = an.literalId(x)
    if lit >= 0:
      p.byLit.withValue((j, lit), found):
        return (found[], lit)
  var vals: seq[Closure]
  for q in p.starts[j] ..< p.starts[j + 1]:
    vals.add(an.arms[p.arms[q]].fields[p.armAt[q]].value)
  var id = -1 # `stepLiteral`, from `lit`
  if lit >= 0:
    for v in vals:
      if v.lits.binarySearch(lit) >= 0:
        id = lit
        break
  var kept: seq[int]
  if id < 0:
    p.others.withValue(j, found):
      return (found[], id)
    for k in an.otherKept(vals):
      kept.add(p.arms[p.starts[j] + k])
    p.others[j] = kept
    return (kept, id)
  for k, v in vals:
    if an.lits.isAcc(v, id):
      kept.add(p.arms[p.starts[j] + k])
  if cache.kept + 16 + kept.len <= cache.maxKept:
    p.byLit[(j, id)] = kept
    cache.kept += 16 + kept.len
  (kept, id)

func spineOf(
    an: Analysis,
    cache: var WalkCache,
    key: (pointer, int, int),
    cands: openArray[int],
    first: int,
): Spine =
  ## The spine from `cands` at field `first` this call keeps under `key`,
  ## built now if the cache has room for it; else nil.
  result = cache.spines.getOrDefault(key)
  if result.isNil and cache.kept < cache.maxKept:
    let p = Spine(room: cache.maxKept - cache.kept)
    discard an.fieldWalk(cands, first, CborValue(nil), p)
    if not p.over:
      cache.spines[key] = p
      cache.kept += p.size
      result = p

func spineWalk(
    an: Analysis,
    cache: var WalkCache,
    key: (pointer, int, int),
    cands: openArray[int],
    first: int,
    v: CborValue,
): Opt[int] =
  ## [IMPL] (DECISIONS G1073) `fieldWalk` over the call's spines: the spine
  ## from `cands` at field `first`, kept under `key`, then the step where `v`
  ## leaves it, then the spine from there, and so on. A list whose elements
  ## walk one long path builds it once, not once per element (Fable §4: 32,000
  ## one-field arms cost 7.6 ms an element). Past the cache's room the rest is
  ## `fieldWalk`'s.
  var p = an.spineOf(cache, key, cands, first)
  if p.isNil:
    return an.fieldWalk(cands, first, v)
  # The value's fields by id, once; the last of a repeated key, as `outcomeOf`.
  var given: Table[int, CborValue]
  if v.kind == ckMap:
    for (k, x) in v.entries:
      if k.kind == ckText:
        let f = an.fieldNames.binarySearch(k.text)
        if f >= 0:
          given[f] = x
  while true:
    # The step `v` leaves the path at: the first, for a value not a map; for a
    # map, the first step at a field it has.
    var
      j = -1
      code = -2
      kept: seq[int]
    if v.kind != ckMap:
      if p.fields.len > 0:
        j = 0
        kept = p.notMaps
    else:
      for f in given.keys:
        let at = p.firstAt.getOrDefault(f, -1)
        if at >= 0 and (j < 0 or at < j):
          j = at
      if j >= 0:
        (kept, code) = an.keptAt(cache, p, j, given.getOrDefault(p.fields[j]))
    if j < 0:
      return (if p.last < 0: Opt.none(int) else: Opt.some(p.last))
    if kept.len <= 1:
      return (if kept.len == 0: Opt.none(int) else: Opt.some(kept[0]))
    # The next step starts at the same field, with the arms kept (`StepFrom`).
    let at = p.fields[j]
    let q = an.spineOf(cache, (cast[pointer](p), j, code), kept, at)
    if q.isNil:
      return an.fieldWalk(kept, at, v)
    p = q

func select*(sel: Selector, v: CborValue, cache: var WalkCache): Opt[int] =
  ## [SPEC COMMITMENT §3.1] The one candidate arm the construction leads `v`
  ## to, if any: the arm and failure point the plan tree gives. The caller then
  ## validates all of `v` against that arm.
  if sel.verdict != vValid:
    return Opt.none(int)
  if sel.root.isNil:
    return Opt.some(0)
  var d = sel.root
  var built = false
  var stable = true ## `d` is built ahead or kept: its address names it
  var found: seq[int] ## a compact step's outcome, when the call keeps none
  while true:
    # The outcome's arms, in place: a copy cost a step's arm list per value.
    var k: int
    var arms: ptr seq[int]
    var ahead: Dispatcher ## its step built ahead, if any
    if d.compact:
      # [IMPL] (DECISIONS G1073 item 11) A compact root's literal or length
      # outcome: its arms are found among the candidates, once per call while
      # the call's limit has room. `k` below -1 names it among the step's
      # outcomes, for the steps and spines past it.
      let (c, key) = sel.an[].compactKey(d, v)
      if c >= 0:
        k = c
      else:
        k = -2 - key
        let at = (cast[pointer](d), k)
        if at notin cache.outcomes:
          found = sel.an[].compactArms(d, key)
          if cache.kept + 16 + found.len <= cache.maxKept:
            cache.kept += 16 + found.len
            cache.outcomes[at] = move(found)
        cache.outcomes.withValue(at, kept):
          arms = kept
        do:
          arms = addr found
    else:
      k = d.outcomeOf(v)
    if arms.isNil:
      arms = addr d.children[k].arms
      ahead = d.children[k].next
    if arms[].len == 0:
      return Opt.none(int)
    if arms[].len == 1:
      return Opt.some(arms[][0])
    if not ahead.isNil:
      d = ahead
      stable = true
      continue
    # Past the steps built ahead: map-field steps over the call's spines;
    # other steps (a major type, scalar or length test), one this call built
    # for an earlier value, else one built for this value and kept while the
    # cache stays within `maxKept`, then the walk, which keeps nothing. Where
    # only the map fields make progress, they are walked, never built.
    let key = (cast[pointer](d), k)
    var next = cache.steps.getOrDefault(key)
    if next.isNil:
      if d.at.test == ptFieldLiteral and stable:
        return sel.an[].spineWalk(
          cache, (cast[pointer](d), k, low(int)), arms[], d.at.field, v
        )
      # [IMPL] (DECISIONS G1073 item 12) A spine this call keeps here means
      # no other test makes progress: `stepAt` found none for an earlier
      # value. Looked for again, it cost each element every arm twice (Fable's
      # check of item 11's draft 2, point 4).
      let way = (cast[pointer](d), k, low(int))
      if stable and way in cache.spines:
        return sel.an[].spineWalk(cache, way, arms[], 0, v)
      if built or cache.kept >= cache.maxKept:
        return sel.an[].walk(arms[], d.at, v)
      var work = 0
      # [IMPL] (DECISIONS G1073) A map-field step is never built per call:
      # one that did not fit the cache was built again for every element of a
      # list: 14.5 s for four 6-byte elements whose step listed some 85 million
      # arms (Fable's item 11 review, "a related cost"). The walk from the step's
      # field, or the first after another test, gives the same arm, over the
      # call's spines when `d` has an address that names it.
      let step = sel.an[].stepAt(arms[], work, d.at, fields = false)
      if step.isNone:
        let first = (if d.at.test == ptFieldLiteral: d.at.field else: 0)
        if stable:
          return sel.an[].spineWalk(cache, way, arms[], first, v)
        return sel.an[].fieldWalk(arms[], first, v)
      next = sel.an[].compile(step.get)
      let size = step.get.tableEntries
      stable = cache.kept + size <= cache.maxKept
      if stable:
        cache.steps[key] = next
        cache.kept += size
      built = true
    else:
      stable = true
    d = next

func observe(test: PlanTest, field: string, v: CborValue, o: Outcome): bool =
  ## Whether the decoded value `v` falls in outcome `o` of `test`.
  case test
  of ptMajorType:
    o.kind == ocMajor and majorOf(v) == o.major
  of ptScalarLiteral:
    case o.kind
    of ocLiteral:
      v.isScalar and matches(v, o.literal)
    of ocNotApplicable:
      not v.isScalar
    else:
      v.isScalar
  of ptTupleLength:
    case o.kind
    of ocLength:
      v.kind == ckArray and uint64(v.items.len) == o.length
    of ocNotApplicable:
      v.kind != ckArray
    else:
      v.kind == ckArray
  of ptFieldLiteral:
    if v.kind != ckMap:
      return o.kind == ocNotApplicable
    var value: CborValue = nil
    for (k, x) in v.entries:
      if k.kind == ckText and k.text == field:
        value = x
    case o.kind
    of ocAbsent:
      value.isNil
    of ocOther:
      not value.isNil
    of ocLiteral:
      not value.isNil and matches(value, o.literal)
    else:
      false

func select*(plan: SelectionPlan, v: CborValue): Opt[int] =
  ## [SPEC COMMITMENT §3.1] The one candidate arm the plan leads `v` to, if any.
  ## The caller then validates all of `v` against that arm.
  var node = plan
  while not node.leaf:
    # The outcomes partition all values: `other` is what no listed literal or
    # length takes.
    var
      found = false
      next: SelectionPlan = nil # firstwrite: written in the loop and after it
      other: SelectionPlan
    for (o, child) in node.branches:
      if o.kind == ocOther:
        other = child
      elif observe(node.test, node.field, v, o):
        next = child
        found = true
        break
    if not found and observe(node.test, node.field, v, Outcome(kind: ocOther)):
      next = other
    if next.isNil:
      return Opt.none(int)
    node = next
  Opt.some(node.arm)

func inseparablePairs*(an: Analysis): int =
  ## The pairs of arms no test separates with their own facts: the pairs the
  ## rare shape's search is for. For tests and measurements.
  var blocks = an.refine()
  for b in 0 ..< blocks.members.len:
    let members = blocks.live(b)
    for x in 0 ..< members.len:
      for y in x + 1 ..< members.len:
        if not an.splits(members[x], members[y], pairFacts = true):
          inc result

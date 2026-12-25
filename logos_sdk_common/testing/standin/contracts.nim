## The stand-in's contract checks (SDK-2a, I181; `stepSDK-2a-plan.md` §3 row
## 10) [IMPL]. The stage checks against what the Runtime checks against, with
## the same functions: a provider's call surface accepted through
## `iface/provider`, and a route's construction input accepted as
## `materialize_route` accepts it (`iface/surface.acceptSchemaResponse`). A
## route's access list is checked against the contract it is for, too, and says
## which methods and events the route carries (`allowsMethod`, `allowsPublish`,
## `allowsSubscribe`).
##
## Validators are GC'd, so each thread builds its own from the shared bytes
## the first time it needs one, and keeps it in a thread variable: the stage
## holds no GC'd value across threads (refc).

{.push raises: [], gcsafe.}

import std/[sequtils, strutils]
import results
import ../../commitment
import ../../contracts/rc_types
import ../../iface/[accept, payload, provider, surface]
import ./core

export payload, results

type
  Named = tuple[name: string, root: seq[byte]] ## a declaration and its root

  Lists = object
    ## [SPEC RUNTIME l.3133-3148] What a route's access lists hold, by the names a
    ## call and an event use. No list: everything its contract declares.
    methods, publish, subscribe: Opt[seq[string]]

  Cached = ref object ## a ref: its address stays while the cache grows
    key: int
    v: ContractValidator
    lists: Lists ## a handle's

var cache {.threadvar.}: seq[Cached]

proc routeValidator*(
    schema: openArray[byte], root: ContractRoot
): Result[ContractValidator, string] =
  ## What a route to the contract `root` carries, from its construction input.
  ## [SPEC RUNTIME l.878-886; DECISIONS G1425] That contract alone: the input also
  ## holds the documents of the interfaces it implements, and what they declare is
  ## no part of the route, as in the Runtime.
  let set = ?acceptSchemaResponse(schema, root, AcceptOptions(system: true))
  var v = validator(set)
  v.surface.methods.keepItIf(it.contract == root)
  v.surface.events.keepItIf(it.contract == root)
  ok(v)

proc declared(
    b: ModuleBinding, root: ContractRoot
): tuple[methods, events: seq[Named]] =
  ## What an access list for the contract `root` of the provider `b` may hold: the
  ## well-known methods, and what that contract declares.
  let common = b.context.commonModel
  for d in common.methods:
    result.methods.add((d.name.split('.')[^1], @(declarationRoot(common, d))))
  for c in b.documents:
    if c.root == root:
      for d in c.model.methods:
        result.methods.add((d.name.split('.')[^1], @(declarationRoot(c.model, d))))
      for d in c.model.events:
        result.events.add((d.name, @(declarationRoot(c.model, d))))

proc accessRefusal*(
    b: ModuleBinding, root: ContractRoot, a: LogosNSRuntimeControlRouteAccess
): Opt[InvocationFailure] =
  ## [SPEC RUNTIME l.3139-3141; DECISIONS G1425] INVALID_PARAMS for an access list
  ## that names what the contract `root` of the provider `b` does not declare, an
  ## interface's method or event among them, with the Runtime's messages (core
  ## `routes.checkAccessRoots`). A method list may also hold the root of a
  ## well-known method.
  let known = b.declared(root)
  let methods = known.methods.mapIt(it.root)
  let events = known.events.mapIt(it.root)
  if a.methods.get(@[]).anyIt(it notin methods):
    return Opt.some(
      failure(ecInvalidParams, "a method root is not a method of the selected contract")
    )
  for list in [a.publish_events, a.subscribe_events]:
    if list.get(@[]).anyIt(it notin events):
      return Opt.some(
        failure(
          ecInvalidParams, "an event root is not an event of the selected contract"
        )
      )
  Opt.none(InvocationFailure)

proc surfaceLocked(p: int): ModuleBinding =
  ## Under the lock: the call surface of provider `p`.
  let
    x = addr stage.providers[p]
    module = $x.module
  acceptCallSurfaceDescriptor(x.surface.bytes, module).valueOr:
    fault("provider " & module & "'s call surface no longer accepts: " & error)

proc accessRefusal*(
    p: int, root: ContractRoot, a: LogosNSRuntimeControlRouteAccess
): Opt[InvocationFailure] =
  ## Under the lock: as above, for a route to provider `p` that selects `root`.
  if a.methods.isNone and a.publish_events.isNone and a.subscribe_events.isNone:
    return
  surfaceLocked(p).accessRefusal(root, a)

proc markedRefusal*(
    p: int, root: ContractRoot, a: LogosNSRuntimeControlRouteAccess
): Opt[InvocationFailure] =
  ## Under the lock: [SPEC RUNTIME l.1877, l.3149-3153; TRANSPORT l.1315-1319]
  ## INVALID_PARAMS for a route between two Runtimes to provider `p` whose access
  ## lets through a method of the contract `root` with a payload that `_sensitive`
  ## marks, with the Runtime's message (core `remotemarked.refusesMarked`): no
  ## remote profile may carry one (DECISIONS G1354). Without a list every method
  ## is let through.
  for c in surfaceLocked(p).documents:
    if c.root != root:
      continue
    for d in c.model.methods:
      if (d.sensitiveRequest or d.sensitiveResponse) and
          (a.methods.isNone or @(declarationRoot(c.model, d)) in a.methods.get):
        return Opt.some(
          failure(
            ecInvalidParams,
            "the route permits a marked method that the remote profile cannot carry",
          )
        )
  Opt.none(InvocationFailure)

proc build(
    bytes: seq[byte], module: string, schema: bool, root: ContractRoot
): Result[ContractValidator, string] =
  {.cast(gcsafe).}:
    if schema:
      routeValidator(bytes, root)
    else:
      let b = ?acceptCallSurfaceDescriptor(bytes, module)
      ok(validator(b))

proc surfaceOf(h: int): ModuleBinding =
  ## The call surface of handle `h`'s provider.
  var bytes: seq[byte]
  var module: string
  locked:
    let p = addr stage.providers[stage.handles[h].provider]
    bytes = p.surface.bytes
    module = $p.module
  acceptCallSurfaceDescriptor(bytes, module).valueOr:
    fault("provider " & module & "'s call surface no longer accepts: " & error)

func held(list: Opt[seq[seq[byte]]], known: seq[Named]): Opt[seq[string]] =
  ## The names of `list`'s roots.
  if list.isNone:
    return Opt.none(seq[string])
  Opt.some(known.filterIt(it.root in list.get).mapIt(it.name))

proc listsOf(h: int): Lists =
  ## What the access lists of handle `h`'s route hold.
  var bytes: seq[byte]
  var root: ContractRoot
  locked:
    bytes = stage.routes[stage.handles[h].route].access.bytes
    root = stage.handles[h].root
  let a = LogosNSRuntimeControlRouteAccess.decode(bytes).valueOr:
    fault("handle " & $h & "'s access lists do not decode: " & error)
  if a.methods.isNone and a.publish_events.isNone and a.subscribe_events.isNone:
    return Lists()
  let known = surfaceOf(h).declared(root)
  Lists(
    methods: a.methods.held(known.methods),
    publish: a.publish_events.held(known.events),
    subscribe: a.subscribe_events.held(known.events),
  )

proc cached(key: int): ptr ContractValidator =
  for i in 0 ..< cache.len:
    if cache[i].key == key:
      return addr cache[i].v
  nil

proc providerValidator*(p: int): ptr ContractValidator =
  ## Provider `p`'s call surface, as the Runtime accepted it (row 10).
  let key = p
  result = cached(key)
  if not result.isNil:
    return
  var bytes: seq[byte]
  var module: string
  locked:
    bytes = stage.providers[p].surface.bytes
    module = $stage.providers[p].module
  let v = build(bytes, module, false, default(ContractRoot)).valueOr:
    fault("provider " & module & "'s call surface no longer accepts: " & error)
  cache.add(Cached(key: key, v: v))
  result = addr cache[^1].v

proc consumerValidator*(c: int): ptr ContractValidator =
  ## Consumer `c`'s own call surface, for its own publications; nil when it
  ## has none the stage accepted.
  let key = 1000 + c
  result = cached(key)
  if not result.isNil:
    return
  var bytes: seq[byte]
  var module: string
  locked:
    bytes = stage.consumers[c].surface.bytes
    module = $stage.consumers[c].module
  if bytes.len == 0:
    return nil
  let v = build(bytes, module, false, default(ContractRoot)).valueOr:
    return nil
  cache.add(Cached(key: key, v: v))
  result = addr cache[^1].v

proc handleValidator*(h: int): ptr ContractValidator =
  ## Handle `h`'s selected contract, from the construction input its consumer
  ## gave `materialize_route`.
  let key = 2000 + h
  result = cached(key)
  if not result.isNil:
    return
  var bytes: seq[byte]
  var root: ContractRoot
  locked:
    bytes = stage.handles[h].schema.bytes
    root = stage.handles[h].root
  let v = build(bytes, "", true, root).valueOr:
    fault("handle " & $h & "'s construction input no longer accepts: " & error)
  cache.add(Cached(key: key, v: v, lists: listsOf(h)))
  result = addr cache[^1].v

proc heldLists(h: int): Lists =
  discard handleValidator(h) # the lists are read with it, once: a route keeps them
  for c in cache:
    if c.key == 2000 + h:
      return c.lists

func holds(list: Opt[seq[string]], name: string): bool =
  list.isNone or name in list.get

proc allowsMethod*(h: int, bare: string): bool =
  ## [SPEC RUNTIME l.3133-3148; INTERFACE l.3248] Whether handle `h`'s route may
  ## call `bare`, a method it knows: `logos.schema` too needs its root in a list.
  heldLists(h).methods.holds(bare)

proc allowsPublish*(h: int, name: string): bool =
  ## [SPEC RUNTIME l.3133] Whether the provider may deliver the event on it.
  heldLists(h).publish.holds(name)

proc allowsSubscribe*(h: int, name: string): bool =
  ## [SPEC RUNTIME l.3134] Whether its consumer may subscribe to the event.
  heldLists(h).subscribe.holds(name)

const SchemaMethod* = "schema"
  ## `logos.schema` [SPEC INTERFACE l.3244-3247]: the boundary answers it, and no
  ## contract declares a method of this name.

proc schemaAnswer*(h: int): seq[byte] =
  ## [SPEC INTERFACE l.3250-3257] The `logos.schema_response` of handle `h`'s
  ## route, from its provider's call surface: the contract it selected and what is
  ## needed to rebuild that one. For an interface that is the interface alone.
  var root: ContractRoot
  locked:
    root = stage.handles[h].root
  let b = surfaceOf(h)
  let v = schemaResponse(b, root).valueOr:
    fault("provider " & b.module & " has no schema response for its route: " & error)
  encodeCbor(v)

proc knowsMethod*(v: ptr ContractValidator, bare: string): bool =
  bare == SchemaMethod or v.surface.findMethod(bare).isSome

proc knowsEvent*(v: ptr ContractValidator, name: string): bool =
  v.surface.findEvent(name).isSome

proc requestFailure*(
    v: ptr ContractValidator, bare: string, params: openArray[byte]
): Opt[InvocationFailure] =
  ## [SPEC RUNTIME §4.1 l.833-841] METHOD_NOT_FOUND or INVALID_PARAMS with
  ## its detail, before provider code runs.
  if bare == SchemaMethod:
    # `logos.schema_request = {}`
    if params != [0xA0'u8]:
      return Opt.some(failure(ecInvalidParams, "not a logos.schema_request value"))
    return Opt.none(InvocationFailure)
  let r = v[].checkParams(bare, params)
  if r.isErr:
    return Opt.some(toFailure(r.error))
  Opt.none(InvocationFailure)

proc responseFailure*(
    v: ptr ContractValidator, bare: string, bytes: openArray[byte]
): Opt[InvocationFailure] =
  ## [SPEC RUNTIME §4.1 l.838-840] MODULE_ERROR for a response outside its
  ## schema, as `callcheck.checkResponse` answers.
  let r = v[].checkResult(bare, bytes)
  if r.isErr:
    return
      Opt.some(failure(ecModule, "the provider's response does not match its schema"))
  Opt.none(InvocationFailure)

proc eventFailure*(
    v: ptr ContractValidator, name: string, data: openArray[byte]
): Opt[InvocationFailure] =
  let r = v[].checkEvent(name, data)
  if r.isErr:
    return Opt.some(toFailure(r.error))
  Opt.none(InvocationFailure)

{.pop.}

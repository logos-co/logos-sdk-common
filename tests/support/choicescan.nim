## [IMPL-DECISION G1073] Every contract below the given directories, built as a
## schema document, and every choice in it compared with the reference model
## (`choicecheck.nim`): verdict, plan tree and the arm a value selects.
##
##   choicescan [--list:FILE] DIR...
##
## Each `.cddl` file is built once (copies count once) against the pinned
## common schema and the supporting and interface documents it uses, taken
## from the same files: for each namespace it references, the copy nearest to
## it in the tree. A file that names a type of its own namespace it does not
## define (core's configuration documents and the spec's mirrored sections are
## split across files) is joined with the nearest file defining it. `--list` writes one line per file, `accepted` or the error,
## so that the run of another common revision can be compared with it.
## Built with `-d:choiceScanOld` it only writes that list (for the revision
## before G1073, which has no reference model to compare with).

import std/[algorithm, os, random, sequtils, strutils, tables]
import logos_sdk_common/commitment
import logos_sdk_common/cddl/syntax
import logos_sdk_common/iface/accept
when not defined(choiceScanOld):
  import ./choicecheck

type Doc = object
  path, source: string
  defines: seq[string] ## the rule names of the file as found
  joined: seq[string] ## the files joined to it
  role: SchemaRole
  copies: int
  built: bool
  model: SchemaModel
  ctx: SchemaContext
  error: string

const Skipped = ["nimbledeps", "node_modules", "target", ".git", "nimcache", "build"]

proc files(dirs: openArray[string]): seq[string] =
  var stack = @dirs
  while stack.len > 0:
    let d = stack.pop()
    for (kind, path) in walkDir(d):
      case kind
      of pcDir:
        if path.extractFilename notin Skipped:
          stack.add(path)
      of pcFile:
        if path.endsWith(".cddl"):
          result.add(path)
      else:
        discard
  result.sort()

func shared(a, b: string): int =
  ## The length of the path prefix `a` and `b` share.
  while result < min(a.len, b.len) and a[result] == b[result]:
    inc result

proc nearest(docs: seq[Doc], candidates: seq[int], path: string): int =
  result = candidates[0]
  for c in candidates:
    if shared(docs[c].path, path) > shared(docs[result].path, path):
      result = c

type Scan* = object
  found*, unique*, built*: int ## files, distinct texts, of them built
  lines*: seq[string] ## per distinct file: accepted, or the error
  when not defined(choiceScanOld):
    check*: ChoiceCheck ## the choices of the built ones (and of common)
    held*: Held ## what their prepared sets hold, summed

func add(t: var Held, h: Held) =
  t.choices += h.choices
  t.compactRoots += h.compactRoots
  t.tableRoots += h.tableRoots
  t.steps += h.steps
  t.outcomes += h.outcomes
  t.kept += h.kept
  t.analyses += h.analyses
  t.arms += h.arms
  t.fields += h.fields
  t.wasted += h.wasted

proc scan*(dirs: openArray[string]): Scan =
  ## Every `.cddl` file below `dirs` built, and the choices of those that build
  ## compared with the reference model.
  var docs: seq[Doc]
  var bySource: Table[string, int]
  for f in files(dirs):
    inc result.found
    let src =
      try:
        readFile(f)
      except IOError:
        continue
    if src in bySource:
      inc docs[bySource[src]].copies
      continue
    bySource[src] = docs.len
    var defines: seq[string]
    let rules = parseSource(src)
    if rules.isOk:
      for r in rules.get:
        defines.add(r.name)
    docs.add(
      Doc(path: f, source: src, role: declaredRole(src), copies: 1, defines: defines)
    )
  var definedBy: Table[string, seq[int]]
  for i, d in docs:
    for name in d.defines:
      definedBy.mgetOrPut(name, @[]).add(i)
  proc namespace(name: string): string =
    let dot = name.rfind('.')
    if dot < 0:
      ""
    else:
      name[0 ..< dot]

  proc build(i: int, ctx: SchemaContext): Result[SchemaModel, string] =
    ## `docs[i]` built against `ctx`, joined with the files that define the
    ## names of its own namespace it leaves undefined.
    var src = docs[i].source
    var names = docs[i].defines
    for _ in 0 ..< 16:
      let m = buildSchema(src, ctx)
      if m.isOk or "undefined name " notin m.error:
        return m
      let name = m.error[m.error.find("undefined name ") + "undefined name ".len .. ^1]
      let own = names.mapIt(namespace(it))
      if namespace(name) notin own:
        return m
      let candidates = definedBy.getOrDefault(name).filterIt(it != i)
      if candidates.len == 0:
        return m
      let j = docs.nearest(candidates, docs[i].path)
      if docs[j].path in docs[i].joined:
        return m
      docs[i].joined.add(docs[j].path)
      src.add("\n" & docs[j].source)
      names.add(docs[j].defines)
    buildSchema(src, ctx)

  # Supporting documents against the common schema alone.
  var byName: Table[string, seq[int]]
  for i in 0 ..< docs.len:
    if docs[i].role != srSupporting:
      continue
    docs[i].ctx = pinnedContext()
    let m = build(i, docs[i].ctx)
    if m.isOk:
      docs[i].built = true
      docs[i].model = m.get
      for decl in m.get.declarations:
        byName.mgetOrPut(decl.name, @[]).add(i)
    else:
      docs[i].error = m.error
  proc supportingFor(i: int): seq[SchemaModel] =
    var byNs: Table[string, seq[int]]
    let own = docs[i].defines.mapIt(namespace(it))
    for name in docs[i].source.split(AllChars - IdentChars - {'.', '-'}):
      if namespace(name) in own:
        continue
      for c in byName.getOrDefault(name):
        byNs.mgetOrPut(docs[c].model.namespace, @[]).add(c)
    var nss = byNs.keys.toSeq
    nss.sort()
    for ns in nss:
      result.add(docs[docs.nearest(byNs[ns], docs[i].path)].model)

  # Interfaces against the common schema and the supporting documents they use;
  # then modules, with the interfaces their `_implements` names.
  for role in [srInterface, srModule]:
    for i in 0 ..< docs.len:
      if docs[i].role != role:
        continue
      var ctx = pinnedContext()
      ctx.supporting = supportingFor(i)
      if role == srModule:
        for root in implementsOf(docs[i].source):
          var candidates: seq[int]
          for j, d in docs:
            if d.built and d.role == srInterface and schemaRoot(d.model) == root:
              candidates.add(j)
          if candidates.len > 0:
            let j = docs.nearest(candidates, docs[i].path)
            ctx.interfaces.add(docs[j].model)
            for m in docs[j].ctx.supporting:
              if not ctx.supporting.anyIt(it.namespace == m.namespace):
                ctx.supporting.add(m)
      docs[i].ctx = ctx
      let m = build(i, ctx)
      if m.isOk:
        docs[i].built = true
        docs[i].model = m.get
      else:
        docs[i].error = m.error
  var lines: seq[string]
  result.unique = docs.len
  for d in docs:
    if d.built:
      inc result.built
    var line = d.path & ": " & (if d.built: "accepted" else: "refused: " & d.error)
    if d.joined.len > 0:
      line.add(" (joined with " & d.joined.join(", ") & ")")
    result.lines.add(line)
  when not defined(choiceScanOld):
    var r = initRand(1073)
    var total: ChoiceCheck
    proc add(c: ChoiceCheck, path: string) =
      total.choices += c.choices
      total.valid += c.valid
      total.values += c.values
      for f in c.failures:
        total.failures.add(path & ": " & f)

    let common = pinnedContext().commonModel
    add(r.checkChoices(schemaSetFor(common, pinnedContext()), 0), "common")
    result.held.add(planned(schemaSetFor(common, pinnedContext())).held)
    for d in docs:
      if d.built:
        add(r.checkChoices(schemaSetFor(d.model, d.ctx), 0), d.path)
        # [IMPL] (DECISIONS G1073 item 11) What each file's prepared set holds.
        result.held.add(planned(schemaSetFor(d.model, d.ctx)).held)
    result.check = total

when isMainModule:
  var dirs: seq[string]
  var list = ""
  for a in commandLineParams():
    if a.startsWith("--list:"):
      list = a["--list:".len .. ^1]
    else:
      dirs.add(a)
  let r = scan(dirs)
  if list.len > 0:
    writeFile(list, r.lines.join("\n") & "\n")
  echo "files ",
    r.found,
    ", distinct ",
    r.unique,
    ", built ",
    r.built,
    ", refused ",
    r.unique - r.built
  when not defined(choiceScanOld):
    echo "choices ",
      r.check.choices, " (valid ", r.check.valid, "), values ", r.check.values,
      ", differences ", r.check.failures.len
    echo "prepared: ", r.held
    for f in r.check.failures:
      echo "  ", f
    if r.check.failures.len > 0:
      quit 1

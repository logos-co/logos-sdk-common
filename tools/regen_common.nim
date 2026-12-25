## Regenerate the committed language-neutral outputs of `logos-sdk-common`:
## C headers, binding descriptions (`.lcnbd`), canonical linker export lists
## (`.exports`, `.map`), bridge files (`.bridge`), `lcn_storage_fetch_root.nim`, and the refused names'
## fixtures (`testing/generated/bad_names/`, DECISIONS G1072).

import std/os
import results
import ../tests/support/genfixtures_common
import ../logos_sdk_common/testing/badnames

proc writeGenerated(path, text: string) =
  createDir(path.parentDir)
  writeFile(path, text)
  echo path

for f in headerFixtures:
  let r = f.generated
  if r.isErr:
    stderr.writeLine f.header & ": " & r.error
    quit 1
  writeGenerated(f.fixturePath, r.get)

for f in descriptionFixtures:
  let r = f.generated
  if r.isErr:
    stderr.writeLine f.file & ": " & r.error
    quit 1
  writeGenerated(f.fixturePath, r.get)

for f in commonExportFixtures:
  let r = f.generated(descriptionFixtures)
  if r.isErr:
    stderr.writeLine f.fixtureName & ": " & r.error
    quit 1
  writeGenerated(f.fixturePath(descriptionFixtures), r.get)

for f in bridgeFixtures:
  let r = f.generated
  if r.isErr:
    stderr.writeLine f.module & ": " & r.error
    quit 1
  writeGenerated(f.fixturePath, r.get)

let storageFetchRoot = generatedStorageFetchRoot()
if storageFetchRoot.isErr:
  stderr.writeLine storageFetchRootPath & ": " & storageFetchRoot.error
  quit 1
writeGenerated(storageFetchRootPath, storageFetchRoot.get)

let bad = badNames()
if bad.isErr:
  stderr.writeLine "bad_names: " & bad.error
  quit 1
for (b, bytes) in bad.get:
  writeGenerated(badNamesDir / b.file, asText(bytes))
writeGenerated(badNamesDir / badNamesManifest, manifest(bad.get))

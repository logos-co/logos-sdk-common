## Regenerate the committed language-neutral outputs of `logos-sdk-common`:
## C headers, binding descriptions (`.lcnbd`), canonical linker export lists
## (`.exports`, `.map`), and `lcn_storage_fetch_root.nim`.

import std/os
import results
import ../tests/support/genfixtures_common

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

let storageFetchRoot = generatedStorageFetchRoot()
if storageFetchRoot.isErr:
  stderr.writeLine storageFetchRootPath & ": " & storageFetchRoot.error
  quit 1
writeGenerated(storageFetchRootPath, storageFetchRoot.get)

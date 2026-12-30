# `logos-sdk-common` Architecture Guide

> **Audience:** authors of a Logos SDK in any language, contributors to this repository, and maintainers of the packages that depend on it (`logos-sdk-nim`, `logos-core-nim`, `logosd-nim`, `logos-sdk-rust`, `logos-sdk-cpp`).
>
> **Specification baseline:** logos-lips `draft/logos-core-module-specs` at `91b1e4cd` (`SpecRevision` in `logos_sdk_common/pins.nim`) **plus** provisional overlay `spec/overlay/shared-module-host.patch` (`SpecOverlayName` / `SpecOverlayDigest`, `D32`; proposed amendment `logos-lips` `98328ef0` rebased onto `91b1e4cd`, with its Appendix E on admission into a running host). Until the spec owner accepts the amendment, `v0.2.0-rc` builds from `master` do **not** conform to the published `513c8faa` Module Loader, Capability Authority, or Runtime Control contracts.
>
> **Companion documents:** [ROUTE-LEASE.md](ROUTE-LEASE.md) (route-lease rules for every SDK) and the [README](../README.md).

---

## Table of Contents

1. [Purpose, Scope & Position](#1-purpose-scope--position)
2. [Specification-to-Code Traceability](#2-specification-to-code-traceability)
3. [Source Layout](#3-source-layout)
4. [Build: Nimble & Nix](#4-build-nimble--nix)
5. [Code Generation, Spec Data & Tools](#5-code-generation-spec-data--tools)
6. [The SDK Author's View](#6-the-sdk-authors-view)
7. [Nim Specifics of the Implementation](#7-nim-specifics-of-the-implementation)
8. [Known Limits](#8-known-limits)
9. [Deep-Dive Documentation Index](#9-deep-dive-documentation-index)

---

## 1. Purpose, Scope & Position

### What This Repository Is

`logos-sdk-common` is the language-neutral base of every Logos SDK. It turns the Layer-1 specifications (cdCDDLe, COMMITMENT, HASH and INTERFACE) into code once, so that each language SDK only renders what this repository has already derived. It has four kinds of output:

- **A Nim library**, package `logos_sdk_common` (the sources sit at the repository root; there is no `src/`): Logos deterministic CBOR, cdCDDLe, the commitment model, the hash profile, BLAKE3, the INTERFACE acceptance and validation rules, the C mapping and its reverse, and the ABI types.
- **Two command-line tools.** `lcn-common` writes the C ABI headers, binding descriptions (`.lcnbd`), linker export lists and `direct_static` tables, and lints C callbacks. `lcn-conform` checks a built module library against the SDK conformance rows and prints shared validation vectors.
- **Data:** the spec mirrors and pins (`spec/`), the conformance ledgers and claims for cdCDDLe, COMMITMENT, HASH and INTERFACE (`conformance/`), committed descriptions and headers, and test vectors from independent Python oracles (`oracle/`).
- **Shared tooling:** `spectrace`, the lints, the Nix library (`lib`) and overlay, the CI layout, and the release helpers `bump.py` and `overrides.py`.

### What It Is Not

- **Not a Runtime and not a transport.** There is no event loop, no socket code and no async runtime. The Nimble file requires only `nim`, `results` and `unittest2`, with the comment "Language-neutral base: zero chronos dependency" (`logos_sdk_common.nimble`), and no source file imports `chronos`.
- **Not the Nim module kit.** The `kit`, `nim`, `nim-common` and `calls` generators stay in `logos-sdk-nim`'s `lcn-gen`, which imports this package for the language-neutral commands. `codegen/describe.nim` imports neither the kit nor the Nim emitters.
- **Not a signing library.** `crypto/` holds BLAKE3 only. SLH-DSA, P-256 and COSE are in `logos-core-nim`.
- **Not quite free of Nim-specific code.** The package also carries Nim pieces that the Nim SDK, the core and the daemon share: `codegen/cmirror.nim` and `codegen/nimrt.nim` (support for `lcn-gen`'s Nim output), the generated Nim codecs `codegen/common_types.nim` and `contracts/rc_types.nim`, and runtime helpers such as `base/parentwatch.nim`, `base/clock.nim` and `base/logtext.nim`. "Language-neutral" describes the outputs (C headers, descriptions, vectors, CLIs); the Nim library is the shared Nim base.

### Position Relative to the SDKs and the Core

```mermaid
flowchart TB
  SPEC["logos-lips 91b1e4cd\n(flake input, flake = false)"]

  subgraph Common["logos-sdk-common"]
    LIB["Nim library logos_sdk_common\n(CBOR, cdCDDLe, commitments, hash,\nBLAKE3, INTERFACE, ABI types)"]
    LCNC["lcn-common\n(describe, exports, logos-types,\nlogos-runtime, static-table, bridge, cddl, ...)"]
    LCNF["lcn-conform\n(check, consumer, coload, vectors)"]
    DATA["spec/ mirrors + pins\nconformance/ CDE CMT HSH IFC\ncommitted .lcnbd, headers, vectors"]
    TOOLS["spectrace, lints, Nix lib,\nmobile-audit, bump.py, overrides.py"]
  end

  subgraph Nim["Nim packages (Nimble + flake)"]
    SDKN["logos-sdk-nim\n(lcn-gen, module kit)"]
    CORE["logos-core-nim"]
    DAEMON["logosd-nim"]
  end

  subgraph Other["Other SDKs (flake input only)"]
    RUST["logos-sdk-rust\n(logos-sdk-gen)"]
    CPP["logos-sdk-cpp\n(logos-cpp-gen)"]
  end

  SPEC --> DATA
  DATA --> LIB
  LIB --> LCNC
  LIB --> LCNF
  LIB -->|"Nimble dependency"| SDKN
  LIB -->|"Nimble dependency"| CORE
  LIB -->|"Nimble dependency"| DAEMON
  TOOLS -->|"lib.*, overlays"| SDKN
  TOOLS -->|"lib.*"| CORE
  TOOLS -->|"lib.*"| DAEMON
  LCNC -->|".lcnbd, logos_types.h,\nexport lists"| RUST
  LCNC -->|".lcnbd, logos_types.h,\nexport lists"| CPP
  LCNF -->|"conformance runs"| RUST
  LCNF -->|"conformance runs"| CPP
```

| Dependent | How it takes `logos-sdk-common` |
|---|---|
| `logos-sdk-nim` | Nimble `requires … >= 0.1.3 & < 0.2.0`, locked at `0.1.11` (`e701e580`); flake input; its `nix/sdk.nix` wraps common's `lib` and re-exports its overlays and spec data. `lcn-gen` delegates the language-neutral subcommands to this package. |
| `logos-core-nim` | Same Nimble range and lock; flake input whose `nixpkgs` it follows; uses `lib.forSystem`, `mkDeps`, `repoChecks`, `ciLayout`. Imports mostly `cbor`, `iface/accept`, `crypto/blake3`, `commitment`, `abi/types`, `hash/hashinput`, `pins`, `codegen/common_types`, `contracts/rc_types`. |
| `logosd-nim` | Same Nimble range and lock; flake input; `lib.repoChecks`, `forSystem`, `ciLayout`. |
| `logos-sdk-rust` | Flake input only (`v0.1.11`). No Cargo dependency: it reads the committed `.lcnbd` files and header, the CBOR vectors and export lists, runs `lcn-conform`, and builds two Nim verdict tools inside common's `lcn-common` derivation. |
| `logos-sdk-cpp` | Flake input only (`3686c61`, eight commits after `v0.1.11`). No CMake dependency: it generates `logos_types.h` with `lcn-common logos-types`, renders the committed `.lcnbd` files, and runs `lcn-conform`. |

Neither Rust nor C++ uses common's Nix `lib` (it builds Nim packages); both follow its `nixpkgs`.

---

## 2. Specification-to-Code Traceability

All section headings below exist at `91b1e4cd`.

| Specification | Sections | Implementation |
|---|---|---|
| **cdCDDLe** | §5.1 supported subset, §6, §7 canonicalization (§7.1–§7.4), §8 schema-as-data, §9 deterministic CBOR, §10, §12, App A | `cddl/{syntax,canon,model,codec,emit}.nim`; `oracle/cdcddle.py`; ledger `CDE` |
| **COMMITMENT** | §3, §3.1, §4 schema identity, §5, §6, §7, §8 semantic value tree, §9.1–§9.4, App A, App B | `commitment/{schema,choice,construct,normalize,value,extension}.nim`; ledger `CMT` |
| **HASH** | §2, §4, §5, §6, §6.1 BLAKE3-256, §7.1–§7.6, §8 verified views, App A, App B.1–B.4 | `hash/{hashinput,layout,check,view}.nim`, `crypto/blake3.nim`; `oracle/hashlayout.py`; ledger `HSH` |
| **INTERFACE** | §1 (§1.1–§1.5; §1.4.1 sensitive payloads), §2 (§2.1–§2.9.3), §3 C-to-CDDL mapping (§3.1–§3.9.10), §4.1–§4.6 (§4.4 deterministic CBOR, §4.5.1 nesting), §5.1–§5.3 | `iface/*` (acceptance, payload validation, call surface, provider descriptor, outcomes, `cmap`, reverse mapper `clex`/`cparse`/`rmap`), `abi/*`, `cbor/*`, `base/wipe.nim`; ledger `IFC` |
| **RUNTIME** | §1.3 module naming, §9.3.12–§9.3.16 (route lease, by line cites), §13 host embedding (§13.1, §13.3) | `abi/host.nim`, `codegen/hostgen.nim` (`logos_runtime.h`), `codegen/statictable.nim`, the stand-in in `testing/standin*`; 123 RUN units claimed here, the rest by core |
| **LOADER** | §3 realization descriptors | `codegen/statictable.nim` (`direct_static` tables) |
| **CONFIG** | §2, §6, §8, §9 | the `--configuration` side of `describe`; mirror `CFG/9.configuration-types.cddl` |
| **SYSTEM BCP** | §5.4, §5.5 | `testing/namescan.nim`; unit BCP-0104 claimed here |

Each unit of the four Layer-1 ledgers is claimed in `conformance/claims/{CDE,CMT,HSH,IFC}.toml`; units that only an inspection can show are listed with reasons in `conformance/inspection/*.toml`. `spectrace gate` fails while any claimed unit lacks a live test tag or an inspection item.

---

## 3. Source Layout

| Path | Role |
|---|---|
| `logos_sdk_common.nim` | Root module. Re-exports `cbor`, `cddl`, `commitment`, `hash`, `pins`, `abi/{checks,cstatus,host,types}` and `iface/{accept,outcome}`; not `crypto`, `base`, `codegen`, `contracts` or `testing`. |
| `lcn_common.nim`, `lcn_conform.nim` | The two CLIs (Nimble `namedBin`). |
| `logos_sdk_common/abi/` | INTERFACE §5.2 native ABI as Nim types, the ABI checks, RUNTIME §13 host types, C status and response buffers, `bindingEnter`. |
| `logos_sdk_common/cbor/` | Deterministic CBOR value model, encoder, strict two-pass iterative decoder, UTF-8, diagnostic notation. |
| `logos_sdk_common/cddl/` | cdCDDLe syntax, canonicalization, model, schema-as-data codec, emitter. |
| `logos_sdk_common/commitment/` | Schema model, identities, choice plans, construction, value normalization. |
| `logos_sdk_common/hash/` | Hash inputs, physical layout, verifier checks, verified views. |
| `logos_sdk_common/crypto/` | `blake3.nim` and vendored BLAKE3 C 1.8.7. |
| `logos_sdk_common/iface/` | INTERFACE acceptance, names, payload validation, call surface, provider descriptor, outcomes, the canonical C mapping (`cmap`) and the reverse mapper. |
| `logos_sdk_common/codegen/` | `lcn-common` back ends: `describe` (with `description.cddl`, the format's own `lcn_NS_description.lcnbd`, and the common schema's `logos_common.lcnbd`), `describeh`, `exports`, `hostgen`, `statictable`, `bridge` (with `bridge.cddl` and its own `lcn_NS_bridge.lcnbd`), `cblint`, `sdkroot`; plus the Nim-side `cmirror`, `nimrt`, `common_types`. |
| `logos_sdk_common/contracts/` | System contracts: Runtime Control (`logos_runtime_control.{lcnbd,exports,map}`, `rc_types.nim`), `lcn_storage_fetch.cddl` with its generated description, header and root, and `lcn_metrics_source.cddl`. |
| `logos_sdk_common/base/` | Thread entry, per-thread tables and C thread-exit hooks, wipe, shared-heap pointer set, clock, hex, NFC, UTF-8 clipping, log text, parent watch, host signals, library visibility, test hooks. |
| `logos_sdk_common/pins.nim` | Generated by `spectrace pins --write` (§5). |
| `logos_sdk_common/testing/` | Installed with the package for dependents' tests: the stand-in Runtime, by-path loading, `freshthread`, `testroute`, `fakeprovider`, the `lcn-conform` runner and vectors (`conform/`), `specdata`, `repopaths`, `hosttools`, `lockcheck`, fixtures (`fixtures/*.cddl`) and their committed outputs (`generated/`, including `logos_types.h` and `logos_runtime.h`). The `testing-test-only` layer rule keeps it out of non-test code. |
| `spec/` | `mirrors.toml` and `mirrors/` (verbatim spec blocks: CDE, CFG, CMT, HSH, IFC, RNT), `pins.toml`. Installed with the package. |
| `conformance/` | Ledgers `requirements/{CDE,CMT,HSH,IFC}.jsonl`, claims (also RUN and BCP), the extract of core's RUN and BCP ledgers, inspection items, `every-package.toml`. |
| `oracle/` | Independent Python references and vector generators (§5). |
| `tests/` | 19 unittest2 suites, `support/`, `vectors/`, `generated/`, `mobile.list`. |
| `tools/` | `spectrace/`, `lint/`, `extract/` (`bump.py`, `overrides.py`), `sanitizer/`, `ci/`, `libaudit.py` (`mobile-audit`), `regen_common.nim`, `check_installs.nim`, `update-blake3.sh`. |
| `nix/` | Flake body `common.nix`, Nim overlay, Nimble build, lock reader (`nimble-deps.nix` + `nimble-deps.json`), Android and iOS runners, CI layout. |

---

## 4. Build: Nimble & Nix

### Toolchain and Dependencies

- **Nim** `>= 2.2.14 & < 2.3.0`; the flake overlays Nim 2.2.14 on nixpkgs' 2.2.4 (`nix/nim-overlay.nix`; 2.2.10 has a refc heap bug) and passes `NIX_BUILD_CORES` on as Nim's parallelism. **Nimble** 0.26.2 is built from Nim's `dist/nimble`; the package needs Nimble ≥ 0.26.
- **Nimble dependencies:** `results` 0.5.1 and `unittest2` 0.3.0, locked in `nimble.lock`. `nix/nimble-deps.json` only adds the fixed-output hashes; evaluation fails if it disagrees with the lock. Because Nimble 0.26.2 checks none of the lock's checksums, `tools/check_installs.nim` runs before every build and test.
- **Flake inputs:** `nixpkgs`, `nixpkgs-nph` (for nph 0.7.0, the formatter), and `logos-lips` at `91b1e4cd` (`flake = false`), which supplies the spec text. Python with `cbor2` and `blake3` runs the oracle and `spectrace`.

### Nimble Tasks

`test` (orc), `test_release` (orc with `-d:release`), `test_refc`, `test_asan` (ASan + UBSan), `test_tsan`, `test_msan` (clang, Linux), and `regen`. Suites can be sharded with `LCN_SHARD=k/n`; under a sanitizer they run through `tools/sanitizer/reports.sh`. `config.nims` sets `--noNimblePath` with `nimble.paths` and `styleCheck:error`.

### Flake Outputs

Systems: `x86_64-linux`, `aarch64-linux`, `aarch64-darwin`.

| Output | Contents |
|---|---|
| `packages` | `nim`, `nph`, `spectrace`, `mobile-audit`, `lcn-common`, `lcn-conform`; on x86_64 Linux also `android-sdk`, `android-ndk` and the Android suite bundles. |
| `apps` | `update-nimble-deps`, `spectrace`, `lcn-common`, `lcn-conform`, `bump`, `overrides`; `test-android` and `test-ios` where available. |
| `checks` | One per suite and variant, `<suite>-{orc,refc,orc-release}`, plus `-asan`, `-tsan`, `-msan` on Linux. Lints `nph`, `lint-ctor-try`, `lint-first-write`, `lint-callbacks`, `lint-packaging`, `lint-layers`, `lint-xpkg`. Spec checks `spec-mirrors`, `spec-pins`, `spec-ledger`, `spec-owners`, `spec-gate`. Also `no-test-hooks`, `sanitizer-reports`, `nimble-deps-dirnames`, `nimble-deps-overrides`, `oracle-selftest`, `bump-selftest`, `affected-suites`, `mobile-list`, `mobile-paths`, and on x86_64 Linux `mobile-audit-planted`. |
| `legacyPackages` | `ciGroups`, `ciShards`, `ciShardHeads`, `ciShardTails`: checks grouped by name suffix for CI. |
| `lib` | The shared Nix library for the Nim packages: `forSystem` (toolchain, `mkNimDerivation`, `suiteChecks`, `lintChecks`, `repoChecks`, `noTestHooks`, `android`, `ios`, `spectrace`, `specCheck`, `lcnCommon`, `mobileAudit`), `mkDeps`, `versionOf`, `revOf`, `ciLayout`, `specDataOf`, `specClosedTiers` and others. Dependents call it and never copy it. |
| `overlays.default`, `formatter`, `devShells` | The Nim overlay; nph; a development shell (and an Android one on x86_64 Linux). |

`mkDeps` builds the Nimble dependencies from the lock. Its `overrides` argument lets a dependent supply one of our packages from its own flake input, which must sit at the locked revision; this is how `logos-sdk-nim` and the core supply `logos_sdk_common` itself.

### CI

`.github/workflows/ci.yml` has three jobs: `nix` (Linux x86_64, Linux arm64 and macOS, crossed with the groups `orc-spec`, `refc`, `orc-release` and, on Linux, `asan`, `tsan`, `msan`; each job builds one `ciShards` entry, and `orc-spec` also runs `nix flake check --no-build`; sanitizer legs do not block unless `SANITIZERS_BLOCKING` is set), `nimble` (`test` and `test_refc` on Linux and macOS inside `nix develop`), and `windows` (Nim 2.2.14 with MinGW, `nimble --useSystemNim test`).

`.github/workflows/windows-threads.yml` runs `tests/windows/thread_end.cpp` on Windows: the end of a thread, and a library that is freed before it, with GCC 16 and mcfgthread, the thread runtime of the Windows programs that are given out. The MinGW of the `windows` job has another one. It starts only when one of its files changes, since it builds that compiler first.

---

## 5. Code Generation, Spec Data & Tools

### `lcn-common`

| Command | Output |
|---|---|
| `logos-types` | `logos_types.h`, the fixed INTERFACE §5.2 listing, copied from the mirror and never derived (C mapping revision 8) |
| `logos-runtime` | `logos_runtime.h`, the RUNTIME §13 handle and §13.3 API from the mirrors, plus guard, includes, C++ linkage and the configuration format identifier |
| `types` | `<stem>_types.h` for a contract set |
| `cddl` | Reverse mapping: C headers to `<ns>.cddl` (INTERFACE §3) |
| `describe` | `<stem>.lcnbd`, `<stem>_types.h`, `logos_types.h`; with `--configuration` the configuration roots; `--common` writes `logos_common.lcnbd`; `--check:FILE` verifies a description is current |
| `exports` | `.exports` (ld64) and `.map` (GNU version script), with `--async-api` for the async provider symbol |
| `static-table` | `NAME_static.h/.c`, a `direct_static` symbol table for hosts (RUNTIME §13.3, LOADER §3) |
| `bridge` | `NAME.bridge`, what an app's bridge module needs from other modules: the input of an SDK's bridge generator and of core's permission rules |
| `lint-callbacks` | The foreign-thread C-callback lint (below) |

`logos-sdk-nim`'s `lcn-gen` offers the same commands except `static-table` and `bridge`, by importing these modules.

### The Binding Description (`.lcnbd`)

A binding description is one deterministic-CBOR value of `codegen/description.cddl` (`format: "logos-binding-description"`, `version: 1`). It holds every derivation a renderer needs (the type graph, encoding plans, schema and subtree roots, the call-surface descriptor, configuration roots, C declarations and symbol names), "so a renderer formats and never derives". The format describes itself too: `lcn_NS_description.lcnbd` lets a renderer generate its own reader. A description does not name the program that wrote it. `describeh` re-prints `<stem>_types.h` from a description alone, which checks that the description is complete.

`description.cddl` states the version rule: version 1 freezes once the Rust and C++ renderers have both merged; from `logos-sdk-nim`'s first push on, a later version is a new document beside this one. The repository does not record the freeze itself.

### Committed Outputs

`nimble regen` (`tools/regen_common.nim`) rewrites the committed headers, descriptions, export lists and `lcn_storage_fetch_root.nim` from the fixture list. A test fails when any of them is stale. `common_types.nim` and `rc_types.nim` are written by `logos-sdk-nim`'s `lcn-gen nim-common`, and that repository's tests check them for drift.

### Spec Data, Pins and Mirrors

Pinned identifiers and roots are data recomputed from mirrored spec text, never hand-typed constants:

- `spec/mirrors.toml` lists spec blocks copied verbatim into `spec/mirrors/`; `spectrace mirror` fails when a copy differs from the pinned spec.
- `spec/pins.toml` lists identifiers, roots, lengths and digests, each of which must appear verbatim in its spec section (`spectrace pins`). Pins that code needs are written to `logos_sdk_common/pins.nim` (`SpecRevision`, `HashProfileId`, `CommitmentModelId`, `HashSuiteId`, `CommonSchemaRoot`, `CommonSchemaDocument`, `LogosTypesFixed`, `RuntimeHostHandle`, `RuntimeHostApi`, `CommonRegistry`).
- Recomputation is enforced three times: at load, `commitment/construct.nim` rebuilds the common schema and asserts its root equals `CommonSchemaRoot`; in the tests, every root and digest is recomputed from the mirrors; and in the `spec-pins` and `spec-mirrors` checks.

### `spectrace`

`tools/spectrace/spectrace.py` ledgers twelve spec documents (prefixes TRN, IFC, RUN, CFG, LDR, PKG, CAP, SEC, BCP, CMT, HSH, CDE; the Credential Store is not ledgered). Unit kinds are `kw`, `lc` (not gated), `cddl`, `block` and `heading`. Subcommands: `sync`, `check`, `mirror`, `pins`, `extract`, `deploydoc`, `owners`, `pending`, `gate`, `implementation`. It knows the package order (`common`; `sdk` above it; `core` above both; `daemon` above all three) so that each package's gate counts the units its upstreams claim. This repository owns the CDE, CMT, HSH and IFC ledgers and extracts core's RUN and BCP ledgers for the units it claims.

### Lints

| Lint | Rule |
|---|---|
| `lint-ctor-try` | No `?` inside a half-built constructor (works around an ORC leak in Nim 2.2.14). |
| `lint-first-write` | No local first written in a branch and written again (works around Nim#26725). |
| `lint-layers` | Import direction between layers (`layers.toml`); nine rule kinds shared by the four Nim packages. |
| `lint-packaging` | Nimble install lists, requirements, lock completeness and ranges, Nim pin, version only in the Nimble file. |
| `lint-xpkg` | Installed code reads nothing outside its own source root or from the working directory. |
| `lint-callbacks` | Each C-callable proc carries `{.lcnCallback.}` or `{.lcnModuleThread.}`, a stated exemption, or starts with `kitEnter()`/`bindingEnter()`. |
| `nph` | Formatting. |

`tools/libaudit.py` is `mobile-audit`: it checks a mobile library's exports against the expected list, its dynamic links against the platform's own libraries, Android 16 KiB alignment, and the absence of `dlopen`/`dlsym`/`fork`/`exec*`.

### `lcn-conform`

| Command | What it does |
|---|---|
| `vectors` | Shared validation vectors with the exact error code and `invalid_params_detail` bytes, for the meter, sensor, shapes, coverage, ledger and probe contracts. |
| `check LIB --module:NAME` | Thirteen rows, each in a child process: `exports`, `call_surface`, `init`, `dispatch`, `diagnostics`, `typed`, `async_provider`, `publish`, `destroy_order`, `outstanding_invocations`, `lanes`, `panics`, and `route_refusal` (twice, with `NOT_READY` and `NOT_AUTHORISED`). A row that does not apply is skipped. The module's Runtime Control binding (`testing/routerefusal`) refuses a route request as the Runtime does with no provider ready, and aborts on every other call. `route_refusal` checks that the module lives with that refusal: `_MODULE_init` succeeds, methods answer without `INVALID_PARAMS`, `METHOD_NOT_FOUND` or `NOT_READY`, `_MODULE_destroy` returns within 2 s, and no request comes after it. A module that has made no route request within 2 s of `_MODULE_init` (8 s when lcn-conform itself is a sanitizer build, where a first request from a new thread is far slower; the module's own build does not change this) gets "not applicable", even if one comes later, and a module that made none at all is not run again with the second code. A method with no valid vector is named in the row as not checked, and does not count as passed: a module that asked, with such methods, gets `PARTIAL`, which does not fail the run. The report ends with the number of route requests refused. The `init` row's item 7 starts four inits together. `--one-instance` declares a module that allows one live instance per process: item 7 then expects exactly one of the four to succeed, the other three refused with a null context and a message, the live one still answering, and one more init after its destroy. The report says when this mode ran. |
| `consumer` | A consumer library against a provider library under the stand-in Runtime, across end-report orders and the delivery bound; `--lease` adds the route-lease rows; `--lease-confined` and `--lease-remote` run those of a confined consumer and of a lease over `connect_remote` alone ([ROUTE-LEASE.md](ROUTE-LEASE.md) R10 lists them). |
| `coload` | Two libraries loaded in both orders in one process. Each gets the Runtime Control binding that aborts on every call, so a module that asks for a route in `_MODULE_init` cannot be co-loaded by this tool. |

`check`, `consumer` and `coload` are POSIX only.

### Oracles

`oracle/` holds Python references written without reusing the Nim code: `dcbor.py` (deterministic CBOR), `cdcddle.py` (cdCDDLe §8/§10) and `hashlayout.py` (HASH §4, §5, §7). Generators, each with `--check`, write `tests/vectors/cbor/decode.json`, `tests/vectors/cddl/vectors.cbor` (the cdCDDLe §12 set), `tests/vectors/hash/layout.cbor`, and the NFC tables (Unicode 15.1.0). `selftest.py` checks the oracles against the mirrors and pins. BLAKE3 uses the official test vectors.

### `bump.py` and `overrides.py`

`bump.py` relocks the dependents of one of our packages against a checkout's commit, bottom-up, offline by default and without committing; its gates refuse a moved third-party lock entry or two revisions of one of our packages. `overrides.py` prints `--override-input` flags that point a checkout's flake inputs at sibling checkouts, for local builds before a push.

---

## 6. The SDK Author's View

An SDK for a new language takes the derived data from this repository and implements the runtime itself.

### What an SDK Takes

- **The C ABI header** `logos_types.h` (and `logos_runtime.h` for hosts), from `lcn-common logos-types|logos-runtime` or the committed copies in `testing/generated/`.
- **Binding descriptions** from `lcn-common describe` for its users' contracts, plus the committed ones: `logos_common.lcnbd` (common schema), `lcn_NS_description.lcnbd` (the format itself), `logos_runtime_control.lcnbd`, `lcn_NS_storage_fetch.lcnbd`, and the fixtures. SDKs render these as goldens.
- **Linker export lists** from `lcn-common exports`; an SDK's own lists are compared with them fail-closed. `lcn-common static-table` for `direct_static` hosts.
- **Vectors:** `tests/vectors/cbor/decode.json`, `lcn-conform vectors`, and the Nim reference verdicts.
- **Conformance:** `lcn-conform check`, `consumer` and `coload` on the SDK's built libraries, with fixture contracts from `testing/fixtures/`.
- **Rules:** [ROUTE-LEASE.md](ROUTE-LEASE.md).
- **Mobile:** the `android-ndk` and `mobile-audit` packages.

### What an SDK Implements

Its renderer of descriptions, its own CBOR codec and validators, its ABI mirror, the provider and consumer runtime, its panic or exception policy, and its route lease.

### From Contract to Module

```mermaid
sequenceDiagram
  autonumber
  participant Author as Module author
  participant LC as lcn-common
  participant R as SDK renderer
  participant B as SDK build
  participant LF as lcn-conform

  Author->>LC: describe contract.cddl [--configuration ...]
  LC-->>Author: contract.lcnbd + contract_types.h + logos_types.h
  Author->>LC: exports (same inputs) [--async-api]
  LC-->>Author: .exports / .map
  Author->>R: render contract.lcnbd
  R-->>Author: types, codecs, dispatch, exported symbols
  Author->>B: build the module library
  B->>B: compare export lists with common's
  B->>LF: check LIB --module:NAME (12 rows)
  LF-->>B: per-row verdicts
```

### The Route Lease

[ROUTE-LEASE.md](ROUTE-LEASE.md) states, once for all three SDKs, how a consumer keeps a route alive (rules R1–R12, cited to RUNTIME §9.3.9–§9.3.16 by line, at `513c8faa`). This repository has no lease implementation: it has the rules, what the stand-in does for them (expiry, renewal in place, remote sessions, Open Admission), and the `lcn-conform consumer` rows `--lease`, `--lease-confined` and `--lease-remote`. Each of the three SDKs has a lease under these rules (`RouteLease`). The reference behaviour is `logosd-nim`'s `logos_daemon/cli/routes.nim`.

---

## 7. Nim Specifics of the Implementation

### Memory Managers

Every suite runs under `--mm:orc`, `--mm:refc` and `--mm:orc -d:release`, because refc modules link this code and INTERFACE §4.5 forbids bytes that depend on the build mode. There is no `--mm:arc` variant.

### Errors

Most library modules push `{.raises: [].}`, many with `gcsafe`; the exceptions are re-export facades, generated constants and test support. Errors are `Result[T, E]` from `results`. The CLIs catch `CatchableError` at their edges.

### Sensitive Data

`base/wipe.nim` and `wipe.c` provide `secureZero` (`explicit_bzero`, `memset_s`, `SecureZeroMemory`, or a volatile loop), `wipe`, `freeWiped` and the marked-scope helpers that INTERFACE §1.4.1 needs. Under refc a channel deep-copies each message and frees the copy unerased, so a refc build carries no marked payload.

### Threading

Foreign C threads must register before touching Nim memory (`enterForeignThread`, `{.lcnCallback.}`, `{.lcnModuleThread.}`), which `lint-callbacks` enforces. Immutable tables are per-thread copies, since a shared ORC `ref` or a refc heap cannot serve concurrent provider calls (INTERFACE §2.8); `base/thread_exit.c` releases them when a C thread ends (glibc/bionic `__cxa_thread_atexit_impl`, Apple `_tlv_atexit`, a Windows fiber-local slot and, with mcfgthread, its list of exit functions, else a pthread key). On Windows the library stays loaded from the first such registration on [G1473]. Cross-thread pointer tracking (`ptrset.nim`) lives on the shared heap under a lock.

### FFI and Vendored C

BLAKE3 1.8.7, refreshed by `tools/update-blake3.sh`, with assembly on amd64, NEON on arm64, and the portable C elsewhere and under MSan. The repository's own C is small: `wipe.c`, `thread_exit.c`, and test support (`bypath.c`, `freshthread.c`, `conform_typed.c`, `wipeaudit.c`). `base/libvisibility.nim` builds C hidden so that a library exports only its `dynlib` procs; `base/hostsignals.nim` restores `SIGPIPE` for dependents that use chronos.

### Mobile

All 19 suites run on Android (SDK platform 35, NDK 29, x86_64 emulator; arm64 suites are built, not run; x86_64 Linux hosts only) and on the iOS arm64 simulator (with the host's Xcode, not pinned by Nix; Apple silicon only).

### Testing

19 unittest2 suites, tagged with ledger unit ids (`[PFX-NNNN]`) so `spectrace` can find the test for each claimed unit. Test hooks exist only under `lcnTestHooks`, and the `no-test-hooks` check greps deployment outputs for the marker.

---

## 8. Known Limits

- **refc carries no marked payloads**, and under refc a C thread keeps its per-thread tables unless it calls `releasePerThread` last.
- **`ptrset`** cannot tell a reused address from a stale one.
- **cdCDDLe subset:** group choices, groups, `+`, `n*m` bounds, cuts, `=>` keys, float literals, sockets, generics, `~`, `&`, `#`, named range bounds, `...`, controls other than `.size`, `/=` and `//=`, and multi-line unprefixed byte strings are refused as `unsupported`.
- **Verified views:** `verifyPhysicalProof` is not a full HASH §8 verification and cannot descend a branched map; the App B.1/B.2 synthetic views verify only in test builds.
- **`lcn-conform`** `check`, `consumer` and `coload` are POSIX only; rows without a probe are skipped.
- **`parentwatch`** is POSIX only; the death signal is Linux only, and macOS uses kqueue.
- **Sanitizers** run in Nix on Linux only; macOS runs ASan and TSan through Xcode with Nimble and has no MSan. CI sanitizer legs do not block by default.
- **Mobile** needs an x86_64 Linux host with KVM for Android (arm64 is build-only) and a Mac with Xcode for iOS.
- **Nimble** 0.26.2 checks no lock checksums, hence `check_installs`; the lock check finds mismatches and is not evidence against tampering.
- **Generated outputs** carry "PROVISIONAL (spec 91b1e4cd)"; the C headers do not.
- **The Credential Store** is not ledgered.

### Documentation Drift Noticed While Writing This Guide

These comments disagree with the code and are left for a separate change:

- `README.md` lists `lcn-common` only and omits `lcn-conform` and `--version`.
- `nix/common.nix`'s header calls it the SDK's flake body building `lcn-gen`; it is this repository's own and builds `lcn-common` and `lcn-conform`. Its comment "Tiers 1 to 4b are closed" predates closing Tier 5.
- `spec/pins.toml`, `config.nims`, `claims/RUN.toml`, `inspection/CDE.toml`, `wipe.c`, `bypath.c` and `freshthread.c` still name `logos_sdk/...` paths; `cbor/encode.nim` cites the old pin `f4f83471`; `spectrace.py` and `packaging.py` describe the monorepo layout.
- `codegen/sdkroot.nim` says descriptions record `CommonVersion`; they do not (`description.cddl`), and the version is used only by `--version`.
- Generated banners and module headers say `lcn-gen`; here the producer is `lcn-common` (the code is shared).
- `tests/test_codegen.nim` says C mapping "revision 3"; the code and INTERFACE say 4.
- `contracts/lcn_storage_fetch.cddl` points to a `docs/STORAGE-FETCH.md` that lives in `logos-sdk-nim`.

---

## 9. Deep-Dive Documentation Index

| Document | Topic |
|---|---|
| [ROUTE-LEASE.md](ROUTE-LEASE.md) | Route-lease rules R1–R12 for every SDK, with RUNTIME line cites, and the conformance rows that hold them. |
| [README](../README.md) | Overview and the `lcn-common` command list. |
| `logos_sdk_common/codegen/description.cddl` | The binding-description format, its version rule and its fields. |
| `spec/mirrors.toml`, `spec/pins.toml` | What spec text is mirrored and pinned, and where each pin is used. |
| `conformance/claims/*.toml`, `conformance/inspection/*.toml` | What this package claims, and which units rest on inspection. |
| `logos-sdk-nim`'s `docs/ARCHITECTURE.md`, `logos-sdk-rust`'s and `logos-sdk-cpp`'s | How each language SDK uses this base. |

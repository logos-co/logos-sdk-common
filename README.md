# logos-sdk-common

> [!WARNING]
> **Provisional Spec Overlay (`D32` — `shared-module-host`):** `master` builds on published specs at `91b1e4cd` plus `spec/overlay/shared-module-host.patch` (proposed amendment `logos-lips` `98328ef0` rebased onto `91b1e4cd`, awaiting spec-owner acceptance; with its Appendix E, admission into a running host, by the owner's word of 2026-12-28). Because the overlay extends the Module Loader, Capability Authority, and Runtime Control schemas, builds from `master` (`v0.2.0-rc`) do **not** conform to the published `91b1e4cd` contracts until the amendment is accepted. Conformant `6cac8335` releases live on `release/v0.1.x`.

Language-neutral Logos Core Layer 1 library, schema/ABI tooling, binding-description generator (`lcn-common`), spec mirrors, conformance ledgers, and shared Nix/CI toolchain used by all Logos SDKs (`logos-sdk-nim`, `logos-sdk-rust`, `logos-sdk-cpp`), `logos-core-nim`, and `logosd-nim`.

## Packages and CLI

- Nimble package: `logos_sdk_common` (zero `chronos` dependency; requires only `nim`, `results`, `unittest2`).
- CLI binary: `lcn-common`
  - `lcn-common logos-types [--out:DIR]`
  - `lcn-common logos-runtime [--out:DIR]`
  - `lcn-common types [--out:DIR] ...`
  - `lcn-common cddl [--out:DIR] ...`
  - `lcn-common describe [--out:DIR] [--common | --check:FILE | ...]`
  - `lcn-common exports [--out:DIR] ...`
  - `lcn-common static-table [--out:DIR] [--system] --module:NAME [--binding:ID] LIST`: a module's linker list (`.exports` or `.exp` for ld64, `.map` for a version script) as `NAME_static.h` and `NAME_static.c`, the symbol table a host links and registers `direct_static` without `dlsym` (RUNTIME §13.3)
  - `lcn-common bridge [--out:DIR] --module:NAME --bind:ALIAS=FILE.lcnbd[,...]...`: what an app's bridge module needs from other modules, as `NAME.bridge`, from which its code and its permission rules are both generated
  - `lcn-common lint-callbacks [--self-test] [PATH...]`

## Documents

- [`docs/LCN-COMMON.md`](docs/LCN-COMMON.md): complete reference for the `lcn-common` CLI (schema acceptance, C ABI headers, reverse C-to-CDDL mapping, `.lcnbd` binding descriptions, linker export lists, `direct_static` registration tables, bridge files, and `lint-callbacks`).
- [`docs/ROUTE-LEASE.md`](docs/ROUTE-LEASE.md): the route-lease rules every SDK follows (renewal ahead of expiry,
  subscriptions across a renewal, re-open, retry), and the stand-in's route expiry that tests them.

## Development

```bash
nix develop -c nimble --useSystemNim setup -l
nix develop -c nimble --useSystemNim test
nix develop -c nimble --useSystemNim test_refc
```

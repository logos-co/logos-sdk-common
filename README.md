# logos-sdk-common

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
  - `lcn-common lint-callbacks [--self-test] [PATH...]`

## Development

```bash
nix develop -c nimble --useSystemNim setup -l
nix develop -c nimble --useSystemNim test
nix develop -c nimble --useSystemNim test_refc
```

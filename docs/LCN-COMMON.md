# `lcn-common`: Language-Neutral Schema, ABI, and Codegen CLI

`lcn-common` (`lcn_common.nim`) is the command-line tool shipped by `logos-sdk-common`. It is the single, language-neutral implementation of the Logos Core schema acceptance rules, BLAKE3 commitment derivation, forward and reverse C ABI mappings, binding-description emission (`.lcnbd`), canonical linker export lists, `direct_static` symbol registration tables, and Nim C-callback thread-safety linting.

Spec references in this document refer to `logos-lips` at the pinned baseline in `logos_sdk_common/pins.nim` (`6cac8335`, `LOGOS_C_MAPPING_REVISION 4u`, `LOGOS_RUNTIME_HOST_ABI_VERSION 1u`):
- `INTERFACE` — `spec-module-interface.md`
- `COMMITMENT` — `spec-module-commitment-model.md`
- `CONFIG` — `spec-module-configuration.md`
- `RUNTIME` — `spec-module-runtime.md`
- `LOADER` — `spec-module-loader.md`

---

## 1. Architectural Role

In the Logos SDK architecture (`DECISIONS G341, G600, G601; I180`), language SDKs (`logos-sdk-nim`, `logos-sdk-rust`, `logos-sdk-cpp`) **do not** independently parse CDDL, compute contract roots, construct choice selection plans, or derive canonical C declarations. Instead, `lcn-common` performs all normative derivation once and emits verified artifacts that every SDK, `logos-core-nim`, `logosd-nim`, and embedding host application consumes:

```
  CDDL Schemas (.cddl)                           C Headers (.h)
  (primary, interfaces, supporting,              (for reverse mapping)
   extends, configuration)                              |
           |                                            | lcn-common cddl
           |                                            v
           +<------------------------------------ Reconstructed .cddl
           |
           +---> lcn-common types --------> <stem>_types.h
           |
           +---> lcn-common describe -----> <stem>.lcnbd + <stem>_types.h + logos_types.h
           |                                       |
           |                                       +---> logos-sdk-nim  (lcn-gen)
           |                                       +---> logos-sdk-rust (logos-sdk-gen)
           |                                       +---> logos-sdk-cpp  (logos-cpp-gen)
           |
           +---> lcn-common exports ------> <stem>.exports (ld64) + <stem>.map (GNU/lld)
                                                   |
                                                   +---> lcn-common static-table
                                                             |
                                                             v
                                                   <module>_static.h + <module>_static.c
                                                   (for logos_runtime_register_binding)

  Pinned Spec Mirrors (`pins.nim`):
    - lcn-common logos-types   -----------> logos_types.h   (INTERFACE §5.2)
    - lcn-common logos-runtime -----------> logos_runtime.h (RUNTIME §13, §13.3)

  Nim Source Trees:
    - lcn-common lint-callbacks ----------> verifies foreign-thread safety on C callbacks
```

`logos-sdk-common` has **zero `chronos` or async-runtime dependency** (requiring only `nim`, `results`, and `unittest2`), so `lcn-common` builds quickly and runs identically on Linux, macOS, and CI toolchains.

---

## 2. Global CLI Conventions

```text
lcn-common --version
lcn-common --help | -h
lcn-common <command> [options] [arguments]
```

- **Atomic file writes:** Multi-file commands (`describe`, `exports`, `static-table`, `cddl`) stage outputs to `<file>.tmp` first and atomically rename them into place only after all outputs succeed, removing temporary files on error.
- **Standard streams & exit status:** Every command prints the path of each written file (plus command-specific status lines) to `stdout`. On failure, `lcn-common: <reason>` is written to `stderr` and the process exits with code `1` (`0` on success).
- **Common options:**
  - `--out:DIR` — Output directory (created automatically if missing; defaults to `.`).
  - `--system` — Permits Logos-reserved module prefixes (`logos_`) and schema namespaces (`logos.`) for Logos system contracts and system modules (`INTERFACE §1.3`). Rejected by default for ordinary user contracts and modules.

---

## 3. Subcommand Reference

### 3.1 `logos-types` — Canonical Common C ABI Header

```sh
lcn-common logos-types [--out:DIR]
```

Writes `logos_types.h` from the pinned `INTERFACE §5.2` mirror (`LogosTypesFixed` in `logos_sdk_common/pins.nim`).

**Contents of `logos_types.h`:**
- `LOGOS_C_MAPPING_REVISION` (`4u`) and commitment/hash-profile context macros.
- `logos_error_code_t` (`LOGOS_OK` .. `LOGOS_ERR_CANCELLED`), `logos_result_t`, and common error-detail types (`logos_invalid_params_detail_t`, `logos_schema_commitment_t`).
- `logos_response_owner_t` and `logos_response_owner_clear()`.
- Lifecycle and invocation types: `logos_module_context_t`, `logos_module_init_input_t`, `logos_invocation_context_t`, `logos_async_call_t`, `logos_provider_invocation_t`, `logos_async_provider_api_t`.
- Consumer and Runtime Control vtables: `logos_runtime_control_binding_t` / `logos_runtime_control_vtable_t` and `logos_route_handle_t` / `logos_route_vtable_t` (including `call`, `prepare_call`, `subscribe`, `unsubscribe`, `materialize_route`, `connect_remote`, `observe_end`, and `observe_subscription_end`).

---

### 3.2 `logos-runtime` — Host Embedding API Header

```sh
lcn-common logos-runtime [--out:DIR]
```

Writes `logos_runtime.h` from the pinned `RUNTIME §13` and `§13.3` mirrors (`logos_sdk_common/codegen/hostgen.nim`). Requires `logos_types.h` in the include path.

**Contents of `logos_runtime.h`:**
- `logos_runtime_t` opaque handle and `LOGOS_RUNTIME_HOST_ABI_VERSION` (`1u`).
- `logos_runtime_config_t`, `logos_runtime_native_symbol_t`, `logos_runtime_native_binding_t`, and `LCN_RUNTIME_CONFIG_FORMAT_APP_V1` (`"logos-core-nim.app-config.v1"`, `DECISIONS G76`).
- The six Host Embedding C functions:
  - `logos_runtime_create`
  - `logos_runtime_register_binding`
  - `logos_runtime_start`
  - `logos_runtime_request_shutdown`
  - `logos_runtime_wait_for_shutdown`
  - `logos_runtime_destroy`

---

### 3.3 `types` — Contract and Module C Type Header (`INTERFACE §2`)

```sh
lcn-common types [--out:DIR] [--system] [--module:NAME] [PRIMARY.cddl] \
                 [--interface:FILE]... [--supporting:FILE]...
```

Accepts a CDDL contract set or explicit module binding (`logos_sdk_common/iface/accept.nim`) and emits `<stem>_types.h` via the canonical forward C mapper (`logos_sdk_common/iface/cmap.nim`).

- **Contract-set mode (`PRIMARY.cddl` without `--module`):** Validates `PRIMARY.cddl` against any supplied `--interface` and `--supporting` schemas plus the pinned common schema. If `PRIMARY.cddl` declares a concrete module contract, its module binding is included automatically; if it declares an interface or supporting schema, `<stem>_types.h` emits the C value declarations and schema-role constants for that contract set.
- **Explicit module-binding mode (`--module:NAME`):** Binds runtime module `NAME` to an optional `PRIMARY.cddl`, zero or more implemented `--interface:FILE` contracts, and `--supporting:FILE` schemas (including consumer-only modules with no `PRIMARY.cddl` and interface-only providers).
- **What `<stem>_types.h` contains:**
  - Schema commitment/role macros and C representations of all maps (`struct`), choices (tagged `struct` + `union` + arm constants), tuples, lists/byte slices, and constrained scalars.
  - For module bindings: `logos_<module-C>_MODULE_*` lifecycle prototypes, `logos_<module-C>_CALL_*` provider method prototypes, and `lcn_invoke_*` / `lcn_clear_*` typed caller helper declarations (`INTERFACE Appendix A.5`).

---

### 3.4 `cddl` — Reverse C-Header-to-CDDL Mapper (`INTERFACE §3`)

```sh
lcn-common cddl [--out:DIR] [--system] (--module:NAME | --subject:NS) [--header] \
                [LOGICAL=]HEADER...
```

Reconstructs canonical CDDL documents (and optionally regenerates `<stem>_types.h`) from one or more C headers conforming to `INTERFACE §2` (`logos_sdk_common/iface/rmap.nim`). Total input header size is bounded to 16 MiB (`MaxSetBytes`).

- **Selection (required, mutually exclusive):**
  - `--module:NAME` — Reconstructs the module binding and contract closure of runtime module `NAME`.
  - `--subject:NS` — Reconstructs the schema document of exact namespace `NS` and its included dependency closure.
- **Header arguments (`[LOGICAL=]HEADER`):** Each argument is either a filesystem path `path/to/foo_types.h` (logical include name `foo_types.h`) or `logical_name.h=path/on/disk.h` so `#include "logical_name.h"` directives resolve deterministically without searching host include directories.
- **`--header`:** Also writes the forward-mapped `<stem>_types.h` alongside each reconstructed `<namespace>.cddl`.
- **Five-step verification pipeline (`INTERFACE §3.2–§3.8`):**
  1. **Classify** every C declaration into frame items, constraint typedefs, namespace groups, or `logos_<module-C>_*` module items (rejecting any unrecognized C construct).
  2. **Select** the target module or subject namespace and walk its `#include` closure.
  3. **Reconstruct** schema roles and declarations top-down from aggregate containment and type use.
  4. **Re-accept** the emitted CDDL through `acceptContractSet` / `acceptBinding`, verifying all BLAKE3 roots, interface ordering, and dependencies.
  5. **Compare** the input C declarations against a freshly forward-mapped header `H'`; nothing is written unless all five steps succeed.
- **Summary output:** Prints `module <name>`, `primary <ns>` / `subject <ns>`, and `implements <ns> <root_hex>` lines to `stdout` after writing the files.

---

### 3.5 `describe` — Binding Description Format v1 (`.lcnbd`)

```sh
# 1. Describe a contract set or module binding
lcn-common describe [--out:DIR] [--system] [--module:NAME] [PRIMARY.cddl] \
                    [--interface:FILE]... [--supporting:FILE]... [--extends:FILE]... \
                    [--configuration:FILE --configuration-root:NAME [--live-reconfiguration]]

# 2. Describe the pinned common schema
lcn-common describe --common [--out:DIR]

# 3. Verify that an existing .lcnbd file is valid and current
lcn-common describe --check:FILE
```

Produces or verifies a **Logos Binding Description** (`<stem>.lcnbd`, format `"logos-binding-description"`, version `1`, `DECISIONS G601; I180`; `logos_sdk_common/codegen/describe.nim`).

#### Mode 1: Contract Set or Module Binding
Writes three files atomically to `--out:DIR`:
1. `<stem>.lcnbd` — A single deterministic-CBOR value conforming to `logos_sdk_common/codegen/description.cddl` (self-validated before write).
2. `<stem>_types.h` — The canonical C header for the described set/binding.
3. `logos_types.h` — The pinned common C ABI header.

**Options specific to `describe`:**
- `--extends:FILE` (repeatable) — Earlier contract revisions that this module binding extends (`INTERFACE §2.6`).
- `--configuration:FILE --configuration-root:NAME` — Attaches the module's configuration supporting schema (accepted against itself and the pinned common schema per `CONFIG §2`) and root type name. Both flags must be given together and require a module binding.
- `--live-reconfiguration` — Records that the module supports live `apply_configuration` (`CONFIG §8`; requires `--configuration`).

**What `<stem>.lcnbd` carries for downstream SDK renderers:**
- Every document's canonical schema model (`COMMITMENT §9.1`), source text, BLAKE3 schema root, declaration subtree roots (used for `open_route` `access` lists), resolved cross-document references, and precomputed encoded-key map serialization orders (`INTERFACE §4.4`).
- Every choice's complete structural `SelectionPlan` decision tree (`COMMITMENT §3.1`).
- The module's exported C symbol list and encoded call-surface descriptor (`INTERFACE §2.6`), plus optional configuration binding.
- Every C declaration in `<stem>_types.h` mapped back to its exact schema path.

Because all derivations are precomputed inside `.lcnbd`, `logos-cpp-gen`, `logos-sdk-gen`, and `lcn-gen` only format target-language code and never re-derive commitments or selection plans.

#### Mode 2: `--common`
Writes `logos_common.lcnbd` and `logos_types.h` for the pinned `COMMITMENT §5` common schema. Takes no input documents.

#### Mode 3: `--check:FILE`
Reads an existing `.lcnbd` file, validates its deterministic-CBOR structure against `description.cddl`, rebuilds the `Described` model from its embedded sources, and verifies every schema commitment root and C layout entry against the current `lcn-common` pin. Prints `<FILE>: the description is current` on success.

---

### 3.6 `exports` — Canonical Linker Export Lists (`DECISIONS G341`)

```sh
lcn-common exports [--out:DIR] [--system] [--module:NAME] [PRIMARY.cddl] \
                   [--interface:FILE]... [--supporting:FILE]... [--extends:FILE]... \
                   [--live-reconfiguration] [--async-api]
```

Writes both canonical shared-library linker export lists for a module binding (`logos_sdk_common/codegen/exports.nim`):
- `<stem>.exports` — Darwin `ld64` `-exported_symbols_list` format (one C symbol per line prefixed with `_`).
- `<stem>.map` — GNU ld / gold / LLD `--version-script` format (`{ global: ...; local: *; };`), hiding all internal and language-runtime symbols.

**Exported symbol set (`INTERFACE §2.4, §2.6; CONFIG §8`):**
1. Always present on every native module:
   - `logos_<module-C>_MODULE_name`
   - `logos_<module-C>_MODULE_init`
   - `logos_<module-C>_MODULE_destroy`
2. Present when `--live-reconfiguration` is set:
   - `logos_<module-C>_MODULE_apply_configuration`
3. Present when the module is a provider (has a primary provider contract or `--interface` contracts; omitted for consumer-only modules):
   - `logos_<module-C>_MODULE_call_surface`
   - `logos_<module-C>_MODULE_free`
   - `logos_<module-C>_MODULE_dispatch`
   - `logos_<module-C>_MODULE_async_api` (when `--async-api` is set)
   - Every schema-derived `logos_<module-C>_CALL_<namespace>_<Method>` symbol in canonical layout order.

---

### 3.7 `static-table` — `direct_static` Symbol Table Generator (`RUNTIME §13.3`)

```sh
lcn-common static-table [--out:DIR] [--system] --module:NAME [--binding:ID] LIST
```

Generates `<NAME>_static.h` and `<NAME>_static.c` from a module's linker export list (`LIST`, recognized by extension: `.exports` / `.exp` for Darwin `ld64`, `.map` for GNU/LLD version scripts; `logos_sdk_common/codegen/statictable.nim`, `DECISIONS G905`).

- **`--module:NAME` (required):** Runtime module name (`INTERFACE §1.3`).
- **`--binding:ID` (optional):** Deployment-local `direct_static` binding identifier (1–128 UTF-8 bytes without `U+0000`, `LOADER §3`); defaults to `NAME`.
- **Validation:** Enforces the exact rules `logos_runtime_register_binding()` checks at runtime (`RUNTIME §13.3`): non-empty symbol list, no duplicates, no wildcards or `extern` blocks, every symbol strictly inside `logos_<module-C>_MODULE_*` or `logos_<module-C>_CALL_*`, and all three unconditional symbols (`name`, `init`, `destroy`) present.
- **Generated C symbols (prefixed with `lcn_`, never reserved `logos_`):**
  - `lcn_<module-C>_static_symbols[]` (`const logos_runtime_native_symbol_t[]`)
  - `lcn_<module-C>_static_binding` (`const logos_runtime_native_binding_t`)

An embedding host links the module library plus `<NAME>_static.c` and passes `&lcn_<module-C>_static_binding` to `logos_runtime_register_binding()` before `logos_runtime_start()`, requiring zero `dlopen` or `dlsym` calls.

---

### 3.8 `lint-callbacks` — Foreign-Thread C-Callback Linter (`DECISIONS G464–G467`)

```sh
lcn-common lint-callbacks [--self-test] [PATH...]
```

Scans Nim source files or directories (`PATH...`, defaulting to `.`; skips `nimbledeps`, `build`, `nimcache`, and `.git`) to verify that every C-callable procedure with a body safely handles calls arriving on foreign OS threads (`logos_sdk_common/codegen/cblint.nim`).

- **What counts as C-callable:** Any `proc`, `func`, `method`, `iterator`, or `converter` with a body that carries `cdecl`, `noconv`, `stdcall`, or `exportc` directly or via an enclosing `{.push ...}` pragma (`importc` declarations and proc type aliases have no body and are ignored).
- **Accepted forms (every C-callable body must satisfy at least one):**
  1. Marked `{.lcnCallback.}` or `{.lcnModuleThread.}`.
  2. Explicitly exempted with a documented reason: `{.lcnNoNimHeap: "<why>".}` or `{.lcnOwnRuntime: "<why>".}`.
  3. An ABI entry point whose first statement is `kitEnter()` or `bindingEnter()`.
- **Additional invariant:** Outside `logos_sdk_common/base/entry.nim`, any direct cast or conversion to `Entered[...]` is flagged (`entered(p)` must be used).
- **`--self-test`:** Runs the built-in positive and negative fixture suite before scanning any supplied paths (or exits immediately when no paths are given).

---

## 4. Common Workflows

### Workflow A: Prepare `.lcnbd` and Linker Lists for a Module Implementation
```sh
# 1. Emit binding description + <stem>_types.h + logos_types.h for SDK codegen
lcn-common describe \
  --out:gen \
  --module:greeter_module \
  contracts/greeter.cddl \
  --supporting:contracts/common_types.cddl \
  --configuration:contracts/greeter_config.cddl \
  --configuration-root:greeter.config

# 2. Verify a committed .lcnbd in CI
lcn-common describe --check:gen/greeter_module.lcnbd

# 3. Emit Darwin (.exports) and ELF (.map) linker lists for building the shared library
lcn-common exports \
  --out:gen \
  --module:greeter_module \
  contracts/greeter.cddl \
  --supporting:contracts/common_types.cddl
```

### Workflow B: Register Modules Statically in an Embedded Host (`direct_static`)
```sh
# 1. Emit Host Embedding API headers
lcn-common logos-types --out:host/gen
lcn-common logos-runtime --out:host/gen

# 2. Convert the module's linker list into a C static binding table
lcn-common static-table \
  --out:host/gen \
  --module:greeter_module \
  gen/greeter_module.map
```

### Workflow C: Reconstruct Canonical CDDL from Existing C ABI Headers
```sh
lcn-common cddl \
  --out:reconstructed \
  --module:greeter_module \
  --header \
  greeter_module_types.h=include/greeter_module_types.h
```

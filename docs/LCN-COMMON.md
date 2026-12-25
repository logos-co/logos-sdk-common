# `lcn-common`: Language-Neutral Schema, ABI, and Codegen CLI

`lcn-common` (`lcn_common.nim`) is the command-line tool shipped by `logos-sdk-common`. It is the single, language-neutral implementation of the Logos Core schema acceptance rules, BLAKE3 commitment derivation, forward and reverse C ABI mappings, binding-description emission (`.lcnbd`), canonical linker export lists, `direct_static` symbol registration tables, host-app bridge files, and Nim C-callback thread-safety linting.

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
           |                                       +---> lcn-common bridge ---> <module>.bridge
           |                                               (for an SDK's bridge generator and
           |                                                logos-core-nim's permission rules)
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
                    [--configuration:FILE --configuration-root:NAME [--live-reconfiguration]] \
                    [--accepts-admission-reference]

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
- `--accepts-admission-reference` — Records `accepts_admission_reference: true` on `binding` and in the provider call-surface descriptor (`INTERFACE §2.6`; requires a provider module binding).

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

#### 3.5.1 What a description reader refuses (`DECISIONS G1072`)

Format version 1 types every name as plain text, and its schema language has no patterns. A reader therefore checks every text field of a description against the rule under which `describe` writes it, **in the reader, before anything is rendered**, and its error names the field. Every description `describe` writes passes; the format is unchanged byte for byte. This closes a crafted `.lcnbd` whose names become code in a rendered client (audit-reports 428 to 430: `A428-SR-01`, `A429-SC-01`, `A430-CM-06`).

| Fields | Rule |
|---|---|
| field names (`…fields[].name`, `…path[].field`, a plan's `field`) | one segment: `[a-z](_?[a-z0-9])*` (`INTERFACE` l.268-269) |
| namespaces, declaration, request, response and event names, bare method names, the configuration's `root`, a reference's `target`, a half's `name` | segments joined by `.` (l.270); a namespace, a bare method name and an event name (`surface.events[].id`) at most 128 bytes |
| `binding.module`, a document's `module_name` | `[a-z][a-z0-9_]*`, at most 64 bytes, no `_call_` or `_publish_` (`RUNTIME` l.284-285); `logos_` only when `system` is true |
| `stem`, `c_namespace`, `module_c`, type, tag, kind, case, member, parameter, macro and constant names, `raw`, `local_stem`, `component`, `fn_typedef`, `call`, every symbol, `async_api`, the context markers | C identifier: `[A-Za-z_][A-Za-z0-9_]*` |
| `ctype`, `aliased`, `element` | `(const )?` C identifier `(\*\| const\*)*` |
| a def's `key` and `needs`, a member's `target` and `list_target` | a qualified name, then optionally `#` and `[A-Za-z0-9_]+` |
| a case's `label` | a C identifier or decimal digits |
| `headers` | no pattern: exactly `<stem>_types.h`, `logos_types.h`; for the common schema (one document, of role `common`), `logos_types.h` alone |
| `model_id` | equal to the context's `commitment_model` |
| the context's `spec_revision`, `commitment_model`, `hash_profile`, `hash_suite` | equal to the reader's own pins |
| `source`, a text literal's value | free text: written only through the escaping writer |
| a macro's or constant's `value` | neither generator writes it today; one that starts to must escape or re-derive it |

- **Not `schema_ident` for a module name:** a module name may hold `__` or end in `_`.
- **The stem rule closes path traversal:** a C identifier has no `/` and no `.`, so a reader needs no separate check of output paths. The module rule closes an extra `describe` argument made of a newline.
- **The common reader** (`readDescription`) applies this table (`logos_sdk_common/codegen/descnames.nim`), then the naming rules of contract acceptance on every model it rebuilds: `checkModel` on every document (the configuration's included), the reserved names, `checkModuleName` on `binding.module`, `model_id`, and the shape construction gives a model (`checkConstructed`: request, response and event bodies that are maps or choices of maps, no alias cycle, fields, arms and implemented roots in strict canonical order; and every reference to a named type). The pinned common schema is exempt: its root is compared. Its final comparison with a fresh description covers every derived text.
- **The Rust and C++ readers** derive nothing again, so each text field needs its rule there.
- **Fixtures:** `logos_sdk_common/testing/generated/bad_names/` holds one description per rule that refuses a text. Each is `coverage_module.lcnbd` with one text changed, and with every root that text feeds computed again (the call-surface descriptor's schema root included), so a reader that checks roots first still reaches the name. `bad_names.tsv` lists each file, its rule and the path of the field it changes. Every reader must refuse each one for that field.
- **Complete:** `tests/test_describe.nim` walks `description.cddl` and fails when a text field has no rule, and checks that the list below is the table the common reader applies.

The rule of every text field, by the declaration of `description.cddl` whose map holds it:

<!-- G1072 rules: begin -->
| Declaration | Field | Rule |
|---|---|---|
| `lcn.description.context` | `spec_revision` | pin |
| `lcn.description.context` | `commitment_model` | pin |
| `lcn.description.context` | `hash_profile` | pin |
| `lcn.description.context` | `hash_suite` | pin |
| `lcn.description.context` | `c_context_markers` | C identifier |
| `lcn.description.binding` | `module` | module name |
| `lcn.description.binding` | `module_c` | C identifier |
| `lcn.description.binding` | `async_api` | C identifier |
| `lcn.description.symbol` | `name` | C identifier |
| `lcn.description.document` | `namespace` | qualified name of at most 128 bytes |
| `lcn.description.document` | `c_namespace` | C identifier |
| `lcn.description.document` | `module_name` | module name |
| `lcn.description.document` | `model_id` | model id |
| `lcn.description.document` | `source` | free text |
| `lcn.description.method_declaration` | `name` | qualified name |
| `lcn.description.method_declaration` | `request` | qualified name |
| `lcn.description.method_declaration` | `response` | qualified name |
| `lcn.description.body_declaration` | `name` | qualified name |
| `lcn.description.node` | `target` | qualified name |
| `lcn.description.text_literal` | `value_text` | free text |
| `lcn.description.field` | `name` | field name |
| `lcn.description.plan` | `field` | field name |
| `lcn.description.plan_literal` | `value_text` | free text |
| `lcn.description.configuration` | `root` | qualified name |
| `lcn.description.surface_call` | `bare` | qualified name of at most 128 bytes |
| `lcn.description.surface_call` | `name` | qualified name |
| `lcn.description.surface_call` | `namespace` | qualified name of at most 128 bytes |
| `lcn.description.surface_call` | `request` | qualified name |
| `lcn.description.surface_call` | `response` | qualified name |
| `lcn.description.surface_emit` | `id` | qualified name of at most 128 bytes |
| `lcn.description.surface_emit` | `namespace` | qualified name of at most 128 bytes |
| `lcn.description.c_layout` | `stem` | C identifier |
| `lcn.description.c_layout` | `headers` | header names |
| `lcn.description.c_macro` | `name` | C identifier |
| `lcn.description.c_macro` | `value` | not written |
| `lcn.description.c_doc_macro` | `name` | C identifier |
| `lcn.description.c_doc_macro` | `value` | not written |
| `lcn.description.c_constraint` | `name` | C identifier |
| `lcn.description.c_constraint` | `aliased` | C type |
| `lcn.description.c_def` | `key` | def key |
| `lcn.description.c_def` | `type_name` | C identifier |
| `lcn.description.c_def` | `local_stem` | C identifier |
| `lcn.description.c_def` | `aliased` | C type |
| `lcn.description.c_def` | `needs` | def key |
| `lcn.description.c_def` | `tag` | C identifier |
| `lcn.description.c_def` | `kind_name` | C identifier |
| `lcn.description.c_case` | `name` | C identifier |
| `lcn.description.c_case` | `label` | case label |
| `lcn.description.c_member` | `name` | C identifier |
| `lcn.description.c_member` | `raw` | C identifier |
| `lcn.description.c_member` | `ctype` | C type |
| `lcn.description.c_member` | `element` | C type |
| `lcn.description.c_member` | `target` | def key |
| `lcn.description.c_member` | `list_target` | def key |
| `lcn.description.segment` | `field` | field name |
| `lcn.description.c_half` | `name` | qualified name |
| `lcn.description.c_half` | `local_stem` | C identifier |
| `lcn.description.c_method` | `component` | C identifier |
| `lcn.description.c_method` | `name` | qualified name |
| `lcn.description.c_method` | `bare` | qualified name of at most 128 bytes |
| `lcn.description.c_method` | `request` | qualified name |
| `lcn.description.c_method` | `response` | qualified name |
| `lcn.description.c_method` | `fn_typedef` | C identifier |
| `lcn.description.c_method` | `call` | C identifier |
| `lcn.description.c_param` | `name` | C identifier |
| `lcn.description.c_param` | `ctype` | C type |
<!-- G1072 rules: end -->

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

### 3.8 `bridge` — What a Host-App Bridge Needs (`DECISIONS G1420, G1421`)

```sh
lcn-common bridge [--out:DIR] --module:NAME --bind:BINDING [--bind:BINDING]... \
                  [--runtime-control:METHOD[,METHOD]...]
```

An app that contains the Runtime calls other modules through a small module of its own that only consumes, the **bridge**. The bridge's code asks for routes, and the app's permission rules allow them. The two must agree exactly: a Runtime refuses a route that asks for one method more than the rules allow. This command writes the one file from which both are generated, `<NAME>.bridge`. An SDK's generator reads it for the code, and `logos-core-nim` for the rules.

`BINDING` is `ALIAS=FILE.lcnbd[,reach=REACH][,methods=NAME,...][,events=NAME,...]`, one for each contract the app uses:

```sh
lcn-common bridge --module:app_bridge --out:gen \
  --bind:counter=gen/counter_module.lcnbd \
  --bind:tally=gen/tally_module.lcnbd,methods=record_batch \
  --runtime-control:list_modules
```

- **`ALIAS`** is what the app calls the binding: lowercase words joined by single underscores, at most 64 bytes. Two aliases that differ only in underscores are refused, because Nim reads them as one name.
- **`FILE.lcnbd`** is the description of the contract (`describe`). A binding takes that one contract. An interface that the module implements needs a binding of its own, by the interface's description, because a route to the module's contract does not carry it (`RUNTIME` l.878-886; `DECISIONS G1425`). It is also how a module without a contract of its own is bound. Two bindings cannot name one contract: in version 1 of the format a bridge has one provider for each, so an app that uses one interface at two modules can bind it for one of them only.
- **`reach`** says how far the provider may be: `local` (the default), `facade` (another Runtime, behind this Runtime's facade) or `open-admission` (another Runtime that admits the app without enrolling it).
- **`methods` and `events`** narrow what the binding takes, each its own list. Without one, it takes all of the contract. An empty list (`events=`) takes none. A method is named as on the wire (`read`), an event by its whole identifier (`meter.changed_event`).
- **Marked payloads:** no route to another Runtime carries a method whose request or response is marked `_sensitive`. A `facade` or `open-admission` binding leaves these methods out, and the command prints the name of each. Asking for one by name is an error.
- **`--runtime-control`** names the Runtime Control methods that the app itself calls. `establish_route`, `renew_route` and `close_route` are refused here: every bridge has them for its own routes.

**The file** is one deterministic-CBOR value of `logos_sdk_common/codegen/bridge.cddl` (`format: "logos-host-bridge"`, `version: 1`). It holds the module's name and, for each binding, the alias, the contract's commitment, the reach, and the declaration roots of its methods and events. It holds no path, instance id, Runtime id or address, which belong to the app's configuration. `codegen/bridge.nim` writes it (`encodeBridge`) and reads it (`readBridge`), and applies the same rules both times. A reader refuses a version it does not know.

**For a reader in another language:** `logos_sdk_common/codegen/lcn_NS_bridge.lcnbd` is the format's own description, and `logos_sdk_common/testing/generated/app_bridge.bridge` is a committed example with every reach. Each reader reads it in its own tests.

---

### 3.9 `lint-callbacks` — Foreign-Thread C-Callback Linter (`DECISIONS G464–G467`)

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

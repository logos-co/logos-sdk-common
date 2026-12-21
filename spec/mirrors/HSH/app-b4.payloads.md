| Name | Payload | Digest, hexadecimal |
|------|---------|---------------------|
| `e` | `P("bstr-direct", L, S("logos.error_detail"), {3: 1, 4: h'00'})` | `7d3ce15671725482292c586713ff67831994e32f50a5bd2ad7f225303ab1ca70` |
| `r` | `P("reference-value", B, S("types.record", "detail"), {3: L, 4: S("logos.error_detail"), 5: R(e)})` | `671af6111a5d1771578cb07b963af729d99a90606108997d4dd1879b9e751415` |
| `d` | `P("field", B, S("types.record", "detail"), {3: "detail", 4: R(r)})` | `6ce3ae7c06dcda37ef630ff76657536997f50dd13d09a79fbadfbeeca9cda6fb` |
| `n` | `P("scalar", B, S("types.count"), {3: "uint64", 4: 5})` | `f0fa8ca35a81fc14a0be78d7a1f2af38917a5c6a65817f5a8769e1a3f8eb4442` |
| `v` | `P("field", B, S("types.record", "value"), {3: "value", 4: R(n)})` | `a634a321677a2c6e2a116c4efa5c586f11baa4f0e26c75f15a68376e9233474c` |
| `b` | `P("map", B, S("types.record"), {3: 2, 4: [F("detail", d), F("value", v)]})` | `dfdf8dc42f5aac9772a5cf9f9a989bee11e8c820f69b5b7e544e1937c4b7b341` |
| `b0` | `P("value-root", B, S("types.alias"), {3: R(b)})` | `2fcc1bd624418e7d5bf738425ba21fa9f2b68ad5f7a8c3bb4e2ce1b228018db1` |
| `ar` | `P("reference-value", A, S("a.import"), {3: B, 4: S("types.alias"), 5: R(b)})` | `6a6a966f1eebdba2528537afc96b5d5c37b5bd62b44fa4ff8877c9459d809a80` |
| `af` | `P("field", A, S("a.value", "amount"), {3: "amount", 4: R(ar)})` | `0d6c064d637caf2634ec8c5418a3daf349552c720c791f841e2ae00255b650fe` |
| `az` | `P("scalar", A, S("a.value", "z"), {3: "uint64", 4: 7})` | `da8657631ef1ffa0add32a30e25e64405c995f45179fd27200cde001598d28d5` |
| `aq` | `P("field", A, S("a.value", "z"), {3: "z", 4: R(az)})` | `ccdf2e0f64c4fb17777137177a0a1ec20be898fd8e1bbc97277614ccaf31e9d7` |
| `am` | `P("map", A, S("a.value"), {3: 2, 4: [F("amount", af), F("z", aq)]})` | `4f15a97a837cb661b05e2cae59e40a9c503fd166213f44d4c9822d5ac66528ec` |
| `a0` | `P("value-root", A, S("a.value"), {3: R(am)})` | `87453d4badb34ef4c56ea328bb6b9e5ceac6a50931d71afc76a775fe710ecd68` |
| `cr` | `P("reference-value", C, S("c.value", "amount"), {3: B, 4: S("types.alias"), 5: R(b)})` | `579fb6fd5711b12742292421f6354183ad19724b3beae69c4ebbf10281f710bf` |
| `cf` | `P("field", C, S("c.value", "amount"), {3: "amount", 4: R(cr)})` | `df80e9ac5663222c54d67e8da0da5ce411420a738928dac887355f8533b559fd` |
| `cz` | `P("scalar", C, S("c.value", "z"), {3: "uint64", 4: 7})` | `2f0df03d519e9d38836547aeec5d39372472b74be071e35e5c1f040e6cb04e84` |
| `cq` | `P("field", C, S("c.value", "z"), {3: "z", 4: R(cz)})` | `dd15ed963c75d2eea5d77c244de3a3f4bdfcc2f6086de0eebf3e9edc826f8ab4` |
| `cm` | `P("map", C, S("c.value"), {3: 2, 4: [F("amount", cf), F("z", cq)]})` | `f7af71b2e0b7e399ed8a89341d679a2dcdb422e3a01b9b986a35b9a123e43b7b` |
| `c0` | `P("value-root", C, S("c.value"), {3: R(cm)})` | `2d657bd6dd6201661a97be62741652707d96aaaf4eda2a7843c3d8eb5ca42930` |

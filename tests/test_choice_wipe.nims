# The free scan of selection in the marked scope (DECISIONS G276, G1073, I92):
# it needs the audit build and the Nim heap on malloc, which reaches `free`
# under orc and arc. Test builds only (the test-hook rule,
# logos_sdk_common/base/wipeaudit.nim).
switch("define", "useMalloc")
switch("define", "lcnWipeAudit")

/* Standalone C provider typed-call harness for `lcn-conform` (SDK-2b;
 * stepSDK-plan §6.2; Fable P14 full-width values). */

#include "conform_typed.h"

#include <inttypes.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef _WIN32
#include <pthread.h>
#endif

#define CT_DEPTH_LIMIT 1024
#define CT_CHAIN (CT_DEPTH_LIMIT - 1)

static ct_result_t ct_ok(void)
{
    ct_result_t r;
    memset(&r, 0, sizeof r);
    r.ok = 1;
    return r;
}

static ct_result_t ct_fail(const char* fmt, ...)
{
    ct_result_t r;
    memset(&r, 0, sizeof r);
    r.ok = 0;
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(r.msg, sizeof r.msg, fmt, ap);
    va_end(ap);
    return r;
}

static int all_zero(const void* p, size_t n)
{
    const unsigned char* c = (const unsigned char*)p;
    for (size_t i = 0; i < n; i++) {
        if (c[i] != 0)
            return 0;
    }
    return 1;
}

static void clear_owner(logos_response_owner_t* o)
{
    logos_response_owner_t prev = *o;
    memset(o, 0, sizeof *o);
    if (prev.release != NULL)
        prev.release(prev.state);
}

#ifndef _WIN32
typedef struct {
    logos_response_owner_t owner;
} clear_arg_t;

static void* clear_thread_fn(void* p)
{
    clear_arg_t* a = (clear_arg_t*)p;
    clear_owner(&a->owner);
    return NULL;
}

static int clear_on_other_thread(logos_response_owner_t* o)
{
    clear_arg_t arg;
    arg.owner = *o;
    memset(o, 0, sizeof *o);
    pthread_t t;
    if (pthread_create(&t, NULL, clear_thread_fn, &arg) != 0)
        return 0;
    pthread_join(t, NULL);
    return 1;
}
#else
static int clear_on_other_thread(logos_response_owner_t* o)
{
    clear_owner(o);
    return 1;
}
#endif

/* meter_module ------------------------------------------------------------------ */

ct_result_t ct_run_meter(logos_module_context_t* m,
                         logos_meter_Read_FN_t fn_read)
{
    if (fn_read == NULL)
        return ct_fail("missing logos_meter_module_CALL_meter_Read");

    /* Normal call: channel 4 */
    {
        logos_response_owner_t owner = {0};
        logos_tstr_size_1_64_t label = NULL;
        logos_meter_Reading_t reading = {0};
        logos_result_t r = fn_read(m, &owner, 4u, &label, &reading);
        if (r.code != LOGOS_OK)
            return ct_fail("meter read(4) failed with code %d", (int)r.code);
        if (label == NULL || strcmp(label, "ch4") != 0) {
            clear_owner(&owner);
            return ct_fail("meter read(4) label mismatch: %s", label ? label : "NULL");
        }
        if (reading.value != 40u) {
            clear_owner(&owner);
            return ct_fail("meter read(4) value %" PRIu64 " != 40", reading.value);
        }
        if (!clear_on_other_thread(&owner))
            return ct_fail("meter read(4) cross-thread owner clear failed");
    }

    /* Full-width uint32_t channel (Fable P14): UINT32_MAX */
    {
        logos_response_owner_t owner = {0};
        logos_tstr_size_1_64_t label = NULL;
        logos_meter_Reading_t reading = {0};
        logos_result_t r = fn_read(m, &owner, UINT32_MAX, &label, &reading);
        if (r.code != LOGOS_OK)
            return ct_fail("meter read(UINT32_MAX) failed with code %d", (int)r.code);
        if (label == NULL || label[0] == '\0') {
            clear_owner(&owner);
            return ct_fail("meter read(UINT32_MAX) returned empty/NULL label");
        }
        clear_owner(&owner);
    }

    /* Channel 0 (lower width bound) */
    {
        logos_response_owner_t owner = {0};
        logos_tstr_size_1_64_t label = NULL;
        logos_meter_Reading_t reading = {0};
        logos_result_t r = fn_read(m, &owner, 0u, &label, &reading);
        if (r.code != LOGOS_OK)
            return ct_fail("meter read(0) failed with code %d", (int)r.code);
        clear_owner(&owner);
    }

    /* Null owner must fail MODULE_ERROR and leave outputs zero */
    {
        logos_tstr_size_1_64_t label = NULL;
        logos_meter_Reading_t reading = {0};
        logos_result_t r = fn_read(m, NULL, 4u, &label, &reading);
        if (r.code != LOGOS_ERR_MODULE)
            return ct_fail("meter read(NULL owner) got code %d, want MODULE_ERROR", (int)r.code);
        if (label != NULL || !all_zero(&reading, sizeof reading))
            return ct_fail("meter read(NULL owner) touched outputs");
    }

    /* Null output pointer must fail MODULE_ERROR and leave owner zero */
    {
        logos_response_owner_t owner = {0};
        logos_meter_Reading_t reading = {0};
        logos_result_t r = fn_read(m, &owner, 4u, NULL, &reading);
        if (r.code != LOGOS_ERR_MODULE)
            return ct_fail("meter read(NULL label) got code %d, want MODULE_ERROR", (int)r.code);
        if (!all_zero(&owner, sizeof owner) || !all_zero(&reading, sizeof reading))
            return ct_fail("meter read(NULL label) touched owner/outputs");
    }

    return ct_ok();
}

/* sensor_module ----------------------------------------------------------------- */

ct_result_t ct_run_sensor(logos_module_context_t* m,
                          logos_sensor_NS_control_Configure_FN_t fn_configure,
                          logos_metrics_provider_Snapshot_FN_t fn_snapshot)
{
    if (fn_configure == NULL || fn_snapshot == NULL)
        return ct_fail("missing sensor typed symbols");

    /* Valid configure with full-width uint64_t limit (Fable P14) */
    {
        logos_sensor_NS_control_Settings_t s = {0};
        s.kind = "sensor";
        s.limit = UINT64_MAX;
        logos_response_owner_t owner = {0};
        logos_result_t r = fn_configure(m, &owner, &s);
        if (r.code != LOGOS_OK)
            return ct_fail("sensor configure(UINT64_MAX) failed: %d", (int)r.code);
        clear_owner(&owner);
    }

    /* Wrong literal kind must fail INVALID_PARAMS */
    {
        logos_sensor_NS_control_Settings_t s = {0};
        s.kind = "other";
        s.limit = 1u;
        logos_response_owner_t owner = {0};
        logos_result_t r = fn_configure(m, &owner, &s);
        if (r.code != LOGOS_ERR_INVALID_PARAMS)
            return ct_fail("sensor configure(wrong kind) got %d, want INVALID_PARAMS", (int)r.code);
        if (!all_zero(&owner, sizeof owner))
            return ct_fail("sensor configure(wrong kind) touched owner");
    }

    /* Snapshot */
    {
        uint64_t count = 0;
        logos_response_owner_t owner = {0};
        logos_result_t r = fn_snapshot(m, &owner, &count);
        if (r.code != LOGOS_OK)
            return ct_fail("sensor snapshot failed: %d", (int)r.code);
        if (count < 1u) {
            clear_owner(&owner);
            return ct_fail("sensor snapshot count %" PRIu64 " < 1", count);
        }
        clear_owner(&owner);
    }

    return ct_ok();
}

/* metrics_only_module ----------------------------------------------------------- */

ct_result_t ct_run_metrics_only(logos_module_context_t* m,
                                logos_metrics_provider_Snapshot_FN_t fn_snapshot)
{
    if (fn_snapshot == NULL)
        return ct_fail("missing metrics_only snapshot symbol");
    uint64_t count = 0;
    logos_response_owner_t owner = {0};
    logos_result_t r = fn_snapshot(m, &owner, &count);
    if (r.code != LOGOS_OK)
        return ct_fail("metrics_only snapshot failed: %d", (int)r.code);
    clear_owner(&owner);
    return ct_ok();
}

/* shapes_module ----------------------------------------------------------------- */

typedef struct {
    uint64_t a;
    int64_t b;
    const char* c;
    uint8_t d[32];
    const logos_shapes_Reflect_request_E_LI_t* e;
    size_t e_count;
    const logos_shapes_Reflect_request_F_LI_t* f;
    size_t f_count;
    logos_shapes_Reflect_request_G_t g;
    bool has_h;
    uint64_t h_0;
    logos_shapes_Reflect_request_H_TU1_t h_1;
    logos_schema_commitment_t i;
    logos_tuple_size_0_t j;
    logos_bstr_size_0_t l;
    int8_t m;
    uint16_t n;
    logos_shapes_Counter_t o;
    logos_error_code_t p;
    bool has_q;
    logos_error_detail_t q;
    logos_shapes_Names_t r;
    const uint8_t* s;
    size_t s_len;
    const logos_shapes_Entry_t* t;
    size_t t_count;
    logos_shapes_Tree_t u;
    logos_shapes_Reflect_request_V_t v;
    logos_shapes_Blob_t y;
    logos_shapes_Digest_t z;
} ct_reflect_in_t;

typedef struct {
    uint64_t a;
    int64_t b;
    const char* c;
    uint8_t d[32];
    logos_shapes_Reflect_response_E_LI_t* e;
    size_t e_count;
    logos_shapes_Reflect_response_F_LI_t* f;
    size_t f_count;
    logos_shapes_Reflect_response_G_t g;
    bool has_h;
    uint64_t h_0;
    logos_shapes_Reflect_response_H_TU1_t h_1;
    logos_schema_commitment_t i;
    logos_tuple_size_0_t j;
    logos_bstr_size_0_t l;
    int8_t m;
    uint16_t n;
    logos_shapes_Counter_t o;
    logos_error_code_t p;
    bool has_q;
    logos_error_detail_t q;
    logos_shapes_Names_t r;
    const uint8_t* s;
    size_t s_len;
    logos_shapes_Entry_t* t;
    size_t t_count;
    logos_shapes_Tree_t u;
    logos_shapes_Reflect_response_V_t v;
    logos_shapes_Blob_t y;
    logos_shapes_Digest_t z;
} ct_reflect_out_t;

typedef struct {
    ct_reflect_in_t in;
    logos_shapes_Entry_t t[2];
    logos_shapes_Tree_t chain[CT_CHAIN];
} ct_reflect_store_t;

static const logos_shapes_Reflect_request_E_LI_t CT_E2[2] = {{{1, 2, 3, 4}}, {{5, 6, 7, 8}}};
static const logos_shapes_Reflect_request_F_LI_t CT_F2[2] = {{1, "one"}, {2, "two"}};
static const uint8_t CT_H2[2] = {0xAB, 0xCD};
static const uint8_t CT_Q1[1] = {0x5A};
static const char* const CT_NAMES[2] = {"ab", "cdefghij"};
static const uint8_t CT_S3[3] = {0x00, 0xFF, 0x00};
static const char* const CT_DIR_ENTRIES[1] = {"x"};
static const uint8_t CT_Y2[2] = {0x10, 0x11};

static void ct_leaf(logos_shapes_Tree_t* t)
{
    memset(t, 0, sizeof *t);
    t->tag = LOGOS_LITERAL_shapes_Leaf;
}

static void ct_chain(ct_reflect_store_t* st, int n)
{
    for (int k = 0; k < n; k++) {
        ct_leaf(&st->chain[k]);
        if (k + 1 < n) {
            st->chain[k].has_left = true;
            st->chain[k].left = &st->chain[k + 1];
        }
    }
    st->in.u = st->chain[0];
}

static void ct_init_reflect(ct_reflect_store_t* st)
{
    ct_reflect_in_t* in = &st->in;
    memset(in, 0, sizeof *in);
    in->a = LOGOS_LITERAL_shapes_Reflect_request_A;
    in->b = INT64_MIN; /* Fable P14 full-width negative int64 */
    in->c = "see";
    for (int k = 0; k < 32; k++)
        in->d[k] = (uint8_t)k;
    in->e = CT_E2;
    in->e_count = 2;
    in->f = CT_F2;
    in->f_count = 2;
    in->g.kind = LOGOS_ARM_shapes_Reflect_request_G_CASE_shapes_Value;
    in->g.value.arm_shapes_Value.kind = LOGOS_ARM_shapes_Value_CASE_Uint64;
    in->g.value.arm_shapes_Value.value.arm_Uint64 = UINT64_MAX; /* Fable P14 */
    in->has_h = true;
    in->h_0 = UINT64_MAX;
    in->h_1.data = CT_H2;
    in->h_1.len = 2;
    in->i.commitment_model = LOGOS_SCHEMA_COMMITMENT_COMMITMENT_MODEL_LITERAL;
    in->i.hash_profile = LOGOS_SCHEMA_COMMITMENT_HASH_PROFILE_LITERAL;
    in->i.hash_suite = LOGOS_SCHEMA_COMMITMENT_HASH_SUITE_LITERAL;
    for (int k = 0; k < 32; k++)
        in->i.schema_root[k] = (uint8_t)(0xFF - k);
    in->m = INT8_MIN;     /* Fable P14 */
    in->n = UINT16_MAX;   /* Fable P14 */
    in->o = UINT32_MAX;   /* Fable P14 */
    in->p = LOGOS_ERR_TIMEOUT;
    in->has_q = true;
    in->q.data = CT_Q1;
    in->q.len = 1;
    in->r.items = CT_NAMES;
    in->r.count = 2;
    in->s = CT_S3;
    in->s_len = 3;

    memset(st->t, 0, sizeof st->t);
    st->t[0].kind = LOGOS_ARM_shapes_Entry_CASE_File;
    st->t[0].value.arm_File.kind = LOGOS_LITERAL_shapes_Entry_AR_File_Kind;
    st->t[0].value.arm_File.path = "/f";
    st->t[1].kind = LOGOS_ARM_shapes_Entry_CASE_Dir;
    st->t[1].value.arm_Dir.kind = LOGOS_LITERAL_shapes_Entry_AR_Dir_Kind;
    st->t[1].value.arm_Dir.path = "/d";
    st->t[1].value.arm_Dir.entries = CT_DIR_ENTRIES;
    st->t[1].value.arm_Dir.entries_count = 1;
    in->t = st->t;
    in->t_count = 2;

    ct_leaf(&in->u);
    in->v.w = true;
    in->v.has_x = true;
    in->v.x = "ex";
    in->y.data = CT_Y2;
    in->y.len = 2;
    in->z.data[0] = 9;
    in->z.data[1] = 8;
    in->z.data[2] = 7;
    in->z.data[3] = 6;
}

static logos_result_t call_reflect(logos_shapes_Reflect_FN_t fn,
                                   logos_module_context_t* m,
                                   logos_response_owner_t* owner,
                                   const ct_reflect_in_t* in,
                                   ct_reflect_out_t* o)
{
    return fn(m, owner,
              in->a, in->b, in->c, &in->d, in->e, in->e_count, in->f, in->f_count, &in->g,
              in->has_h, in->h_0, &in->h_1, &in->i, &in->j, &in->l,
              in->m, in->n, in->o, in->p, in->has_q, &in->q, &in->r,
              in->s, in->s_len, in->t, in->t_count, &in->u, &in->v, &in->y, &in->z,
              &o->a, &o->b, &o->c, &o->d, &o->e, &o->e_count, &o->f, &o->f_count, &o->g,
              &o->has_h, &o->h_0, &o->h_1, &o->i, &o->j, &o->l,
              &o->m, &o->n, &o->o, &o->p, &o->has_q, &o->q, &o->r,
              &o->s, &o->s_len, &o->t, &o->t_count, &o->u, &o->v, &o->y, &o->z);
}

#ifndef _WIN32
typedef struct {
    logos_shapes_Reflect_FN_t fn;
    logos_module_context_t* m;
    int chain_len;
    logos_error_code_t got_code;
    int touched_on_err;
} depth_job_t;

static void* depth_job_fn(void* p)
{
    depth_job_t* j = (depth_job_t*)p;
    ct_reflect_store_t* st = (ct_reflect_store_t*)calloc(1, sizeof *st);
    if (st == NULL)
        abort();
    ct_init_reflect(st);
    ct_chain(st, j->chain_len);
    ct_reflect_out_t o = {0};
    logos_response_owner_t owner = {0};
    logos_result_t r = call_reflect(j->fn, j->m, &owner, &st->in, &o);
    j->got_code = r.code;
    if (r.code == LOGOS_OK) {
        clear_owner(&owner);
    } else {
        j->touched_on_err = !(all_zero(&owner, sizeof owner) && all_zero(&o, sizeof o));
    }
    free(st);
    return NULL;
}

static int run_depth_on_stack(logos_shapes_Reflect_FN_t fn,
                              logos_module_context_t* m,
                              int chain_len,
                              size_t stack_bytes,
                              depth_job_t* out)
{
    memset(out, 0, sizeof *out);
    out->fn = fn;
    out->m = m;
    out->chain_len = chain_len;
    pthread_attr_t attr;
    pthread_t th;
    if (pthread_attr_init(&attr) != 0)
        return 0;
    int bad = pthread_attr_setstacksize(&attr, stack_bytes) != 0 ||
              pthread_create(&th, &attr, depth_job_fn, out) != 0;
    pthread_attr_destroy(&attr);
    if (bad)
        return 0;
    pthread_join(th, NULL);
    return 1;
}
#endif

ct_result_t ct_run_shapes(logos_module_context_t* m,
                          logos_shapes_Reflect_FN_t fn_reflect,
                          logos_shapes_Pick_FN_t fn_pick,
                          logos_shapes_Ping_FN_t fn_ping,
                          size_t stack_scale)
{
    if (fn_reflect == NULL || fn_pick == NULL || fn_ping == NULL)
        return ct_fail("missing shapes typed symbols");

    ct_reflect_store_t* st = (ct_reflect_store_t*)calloc(1, sizeof *st);
    if (st == NULL)
        return ct_fail("oom");

    /* 1. Full-width scalar reflect round-trip */
    ct_init_reflect(st);
    {
        ct_reflect_out_t o = {0};
        logos_response_owner_t owner = {0};
        logos_result_t r = call_reflect(fn_reflect, m, &owner, &st->in, &o);
        if (r.code != LOGOS_OK) {
            free(st);
            return ct_fail("shapes reflect(full-width) failed: %d", (int)r.code);
        }
        if (o.a != 7u || o.b != INT64_MIN || o.m != INT8_MIN || o.n != UINT16_MAX ||
            o.o != UINT32_MAX || o.h_0 != UINT64_MAX ||
            o.g.kind != LOGOS_ARM_shapes_Reflect_response_G_CASE_shapes_Value ||
            o.g.value.arm_shapes_Value.value.arm_Uint64 != UINT64_MAX) {
            clear_owner(&owner);
            free(st);
            return ct_fail("shapes reflect(full-width) output value mismatch");
        }
        clear_on_other_thread(&owner);
    }

    /* 2. Invalid UTF-8 rejected with untouched outputs */
    ct_init_reflect(st);
    st->in.c = "\xff\xfe";
    {
        ct_reflect_out_t o = {0};
        logos_response_owner_t owner = {0};
        logos_result_t r = call_reflect(fn_reflect, m, &owner, &st->in, &o);
        if (r.code != LOGOS_ERR_INVALID_PARAMS) {
            free(st);
            return ct_fail("shapes reflect(bad utf8) got %d, want INVALID_PARAMS", (int)r.code);
        }
        if (!all_zero(&owner, sizeof owner) || !all_zero(&o, sizeof o)) {
            free(st);
            return ct_fail("shapes reflect(bad utf8) touched outputs");
        }
    }

    /* 3. Cycle in recursive tree rejected */
    ct_init_reflect(st);
    st->in.u.kids = &st->in.u;
    st->in.u.kids_count = 1;
    {
        ct_reflect_out_t o = {0};
        logos_response_owner_t owner = {0};
        logos_result_t r = call_reflect(fn_reflect, m, &owner, &st->in, &o);
        if (r.code != LOGOS_ERR_INVALID_PARAMS) {
            free(st);
            return ct_fail("shapes reflect(cycle) got %d, want INVALID_PARAMS", (int)r.code);
        }
        if (!all_zero(&owner, sizeof owner) || !all_zero(&o, sizeof o)) {
            free(st);
            return ct_fail("shapes reflect(cycle) touched outputs");
        }
    }

    /* 4. Bad discriminant rejected */
    ct_init_reflect(st);
    st->in.g.kind = 99;
    {
        ct_reflect_out_t o = {0};
        logos_response_owner_t owner = {0};
        logos_result_t r = call_reflect(fn_reflect, m, &owner, &st->in, &o);
        if (r.code != LOGOS_ERR_INVALID_PARAMS) {
            free(st);
            return ct_fail("shapes reflect(bad kind) got %d, want INVALID_PARAMS", (int)r.code);
        }
    }

    free(st);

#ifndef _WIN32
    /* 5. Exact depth limit and over-limit on 512 KiB stack */
    {
        size_t stack_sz = 512u * 1024u * (stack_scale > 0 ? stack_scale : 1u);
        depth_job_t deep_ok;
        if (!run_depth_on_stack(fn_reflect, m, CT_CHAIN - 1, stack_sz, &deep_ok))
            return ct_fail("failed to start 512 KiB stack thread");
        if (deep_ok.got_code != LOGOS_OK)
            return ct_fail("shapes reflect(DEEPEST) failed: %d", (int)deep_ok.got_code);

        depth_job_t deep_bad;
        if (!run_depth_on_stack(fn_reflect, m, CT_CHAIN, stack_sz, &deep_bad))
            return ct_fail("failed to start 512 KiB stack thread (too deep)");
        if (deep_bad.got_code != LOGOS_ERR_INVALID_PARAMS)
            return ct_fail("shapes reflect(TOO_DEEP) got %d, want INVALID_PARAMS", (int)deep_bad.got_code);
        if (deep_bad.touched_on_err)
            return ct_fail("shapes reflect(TOO_DEEP) touched outputs");
    }
#endif

    /* 6. Pick by name & bad kind */
    {
        logos_shapes_Pick_request_t req = {0};
        req.kind = LOGOS_ARM_shapes_Pick_request_CASE_Name;
        req.value.arm_Name.by = LOGOS_LITERAL_shapes_Pick_request_AR_Name_By;
        req.value.arm_Name.name = "nm";
        logos_shapes_Pick_response_t resp = {0};
        logos_response_owner_t owner = {0};
        logos_result_t r = fn_pick(m, &owner, &req, &resp);
        if (r.code != LOGOS_OK)
            return ct_fail("shapes pick(name) failed: %d", (int)r.code);
        clear_owner(&owner);
    }
    {
        logos_shapes_Pick_request_t req = {0};
        req.kind = 42;
        logos_shapes_Pick_response_t resp = {0};
        logos_response_owner_t owner = {0};
        logos_result_t r = fn_pick(m, &owner, &req, &resp);
        if (r.code != LOGOS_ERR_INVALID_PARAMS)
            return ct_fail("shapes pick(bad kind) got %d, want INVALID_PARAMS", (int)r.code);
    }

    /* 7. Ping */
    {
        logos_response_owner_t owner = {0};
        logos_result_t r = fn_ping(m, &owner);
        if (r.code != LOGOS_OK)
            return ct_fail("shapes ping failed: %d", (int)r.code);
        clear_owner(&owner);
    }

    return ct_ok();
}

/* coverage_module --------------------------------------------------------------- */

ct_result_t ct_run_coverage(logos_module_context_t* m,
                            logos_coverage_Mark_FN_t fn_mark)
{
    if (fn_mark == NULL)
        return ct_fail("missing logos_coverage_module_CALL_coverage_Mark");

    logos_coverage_Widths_t widths = {0};
    widths.small = UINT8_MAX;    /* Fable P14 */
    widths.short_ = INT16_MIN;   /* Fable P14 */
    widths.word = INT32_MIN;     /* Fable P14 */
    widths.code = "12345678";

    logos_coverage_Flag_t flag = {0};
    flag.kind = LOGOS_ARM_coverage_Flag_CASE_True;
    flag.value.arm_True.on = LOGOS_LITERAL_coverage_Flag_AR_True_On;
    flag.value.arm_True.n = UINT8_MAX;

    logos_coverage_Sign_t sign = {0};
    sign.kind = LOGOS_ARM_coverage_Sign_CASE_Neg1;
    sign.value.arm_Neg1.sign = LOGOS_LITERAL_coverage_Sign_AR_Neg1_Sign;
    sign.value.arm_Neg1.v = INT16_MIN;

    logos_coverage_Level_t level = {0};
    level.kind = LOGOS_ARM_coverage_Level_CASE_Neg2;

    bool accepted = false;
    logos_response_owner_t owner = {0};
    logos_result_t r = fn_mark(m, &owner, &flag, &level, &sign, &widths, &accepted);
    if (r.code != LOGOS_OK)
        return ct_fail("coverage mark(full-width) failed: %d", (int)r.code);
    clear_owner(&owner);
    return ct_ok();
}

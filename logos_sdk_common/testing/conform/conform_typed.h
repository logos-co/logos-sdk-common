/* Standalone C provider typed-call harness for `lcn-conform` (SDK-2b;
 * stepSDK-plan §6.2; Fable P14). Includes only language-neutral `*_types.h`
 * headers committed in `logos-sdk-common`. */

#ifndef LCN_CONFORM_TYPED_H
#define LCN_CONFORM_TYPED_H

#include "meter_module_types.h"
#include "sensor_module_types.h"
#include "shapes_module_types.h"
#include "coverage_module_types.h"

#include <stddef.h>
#include <stdint.h>

#define CT_MSG 512

typedef struct {
    int ok;
    char msg[CT_MSG];
} ct_result_t;

ct_result_t ct_run_meter(logos_module_context_t* m,
                         logos_meter_Read_FN_t fn_read);

ct_result_t ct_run_sensor(logos_module_context_t* m,
                          logos_sensor_NS_control_Configure_FN_t fn_configure,
                          logos_metrics_provider_Snapshot_FN_t fn_snapshot);

ct_result_t ct_run_metrics_only(logos_module_context_t* m,
                                logos_metrics_provider_Snapshot_FN_t fn_snapshot);

ct_result_t ct_run_shapes(logos_module_context_t* m,
                          logos_shapes_Reflect_FN_t fn_reflect,
                          logos_shapes_Pick_FN_t fn_pick,
                          logos_shapes_Ping_FN_t fn_ping,
                          size_t stack_scale);

ct_result_t ct_run_coverage(logos_module_context_t* m,
                            logos_coverage_Mark_FN_t fn_mark);

#endif

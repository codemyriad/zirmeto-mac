// SPDX-License-Identifier: GPL-3.0-or-later
#include "CohereDraftTestBridge.h"
#include "../../Sources/ZirmetoCohereBridge/session.h"
#include <math.h>
#include <stddef.h>

const char *zirmeto_test_draft(struct ZirmetoCohere *e, const float *samples, int32_t count) {
    if (!e || !samples || count <= 0 || count > 240128) return NULL;
    for (int32_t i = 0; i < count; ++i) if (!isfinite(samples[i])) return NULL;
    struct transcribe_run_params rp;
    e->run_params_init(&rp);
    rp.timestamps = TRANSCRIBE_TIMESTAMPS_NONE;
    rp.language = NULL;
    rp.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM;
    transcribe_status status = e->run(e->session, samples, count, &rp);
    if (status != TRANSCRIBE_OK && status != TRANSCRIBE_ERR_OUTPUT_TRUNCATED &&
        status != TRANSCRIBE_ERR_OUTPUT_REPETITION) return NULL;
    return e->full_text(e->session);
}

// SPDX-License-Identifier: GPL-3.0-or-later
#include "CohereDraftTestBridge.h"
#include "ZirmetoCohere.h"
#include "../../Sources/ZirmetoCohereBridge/session.h"
#include <string.h>

static void init_params(struct transcribe_run_params *params) { memset(params, 0, sizeof(*params)); }
static void init_word(struct transcribe_word *word) { memset(word, 0, sizeof(*word)); }
static transcribe_status decode(struct transcribe_session *session, const float *pcm, int n,
                                const struct transcribe_run_params *params) {
    (void)session; (void)pcm; (void)n; (void)params;
    return TRANSCRIBE_OK;
}
static const char *full_text(const struct transcribe_session *session) {
    (void)session;
    return "one two";
}
static int word_count(const struct transcribe_session *session) {
    (void)session;
    return 2;
}
static transcribe_status get_word(const struct transcribe_session *session, int i, struct transcribe_word *word) {
    (void)session;
    if (i != 0) return TRANSCRIBE_ERR_INVALID_ARG;
    word->text = "one";
    word->t1_ms = 80;
    return TRANSCRIBE_OK;
}

int zirmeto_test_missing_word(void) {
    ZirmetoCohere engine = {.run_params_init=init_params, .run=decode, .full_text=full_text,
                            .n_words=word_count, .word_init=init_word, .get_word=get_word};
    const float sample = 0.1f;
    char error[128] = {0};
    ZirmetoCohereResult *out = zirmeto_cohere_decode(&engine, &sample, 1, NULL, error, sizeof(error));
    if (out) {
        zirmeto_cohere_result_destroy(out);
        return 0;
    }
    return error[0] != 0;
}

// SPDX-License-Identifier: GPL-3.0-or-later
#include "ZirmetoCohere.h"
#include "session.h"
#include <ctype.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void error_text(char *out, size_t capacity, const char *text) {
    if (out && capacity) snprintf(out, capacity, "%s", text ? text : "Cohere runtime error");
}

void zirmeto_cohere_destroy(ZirmetoCohere *engine) {
    if (!engine) return;
    if (engine->session && engine->session_free) engine->session_free(engine->session);
    if (engine->model && engine->model_free) engine->model_free(engine->model);
    if (engine->library) dlclose(engine->library);
    free(engine);
}

ZirmetoCohere *zirmeto_cohere_create(
    const char *library,
    const char *model_gguf,
    int32_t threads,
    int32_t use_metal,
    char *error,
    size_t capacity) {
    const char *dnt = getenv("DO_NOT_TRACK");
    if (!dnt || strcmp(dnt, "1") != 0) {
        error_text(error, capacity, "DO_NOT_TRACK must be 1");
        return NULL;
    }
    if (!library || !model_gguf || threads < 1 || threads > 64) {
        error_text(error, capacity, "Invalid Cohere create arguments");
        return NULL;
    }
    ZirmetoCohere *e = calloc(1, sizeof(*e));
    if (!e) return NULL;
    e->library = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!e->library) {
        error_text(error, capacity, dlerror());
        goto fail;
    }
#define BIND(field, symbol) do { \
    *(void **)(&e->field) = dlsym(e->library, symbol); \
    if (!e->field) { error_text(error, capacity, "Missing " symbol); goto fail; } \
} while (0)
    BIND(version, "transcribe_version");
    BIND(status_string, "transcribe_status_string");
    BIND(model_backend, "transcribe_model_backend");
    BIND(load_params_init, "transcribe_model_load_params_init");
    BIND(model_load_file, "transcribe_model_load_file");
    BIND(model_free, "transcribe_model_free");
    BIND(session_params_init, "transcribe_session_params_init");
    BIND(session_init, "transcribe_session_init");
    BIND(session_free, "transcribe_session_free");
    BIND(run_params_init, "transcribe_run_params_init");
    BIND(run, "transcribe_run");
    BIND(full_text, "transcribe_full_text");
    BIND(n_words, "transcribe_n_words");
    BIND(word_init, "transcribe_word_init");
    BIND(get_word, "transcribe_get_word");
#undef BIND

    const char *ver = e->version();
    if (!ver || strcmp(ver, TRANSCRIBE_VERSION) != 0) {
        error_text(error, capacity, "transcribe.cpp version mismatch");
        goto fail;
    }

    struct transcribe_model_load_params lp;
    e->load_params_init(&lp);
    lp.backend = use_metal ? TRANSCRIBE_BACKEND_METAL : TRANSCRIBE_BACKEND_CPU;
    lp.no_mmap = false;

    transcribe_status st = e->model_load_file(model_gguf, &lp, &e->model);
    if ((st != TRANSCRIBE_OK || !e->model) && use_metal) {
        // Fall back to CPU if Metal is unavailable in this environment (e.g. headless CI VM).
        e->load_params_init(&lp);
        lp.backend = TRANSCRIBE_BACKEND_CPU;
        lp.no_mmap = false;
        st = e->model_load_file(model_gguf, &lp, &e->model);
    }
    if (st != TRANSCRIBE_OK || !e->model) {
        error_text(error, capacity, e->status_string(st));
        goto fail;
    }

    const char *reported_backend = e->model_backend(e->model);
    if (!reported_backend || reported_backend[0] == '\0') {
        reported_backend = (lp.backend == TRANSCRIBE_BACKEND_METAL) ? "metal" : "cpu";
    }
    size_t bi = 0;
    for (size_t i = 0; reported_backend[i] != '\0' && bi + 1 < sizeof(e->backend); i++) {
        unsigned char ch = (unsigned char)reported_backend[i];
        if (isalnum(ch) || ch == '_' || ch == '-') {
            e->backend[bi++] = (char)tolower(ch);
        }
    }
    if (bi == 0) {
        snprintf(e->backend, sizeof(e->backend), "%s", (lp.backend == TRANSCRIBE_BACKEND_METAL) ? "metal" : "cpu");
    } else {
        e->backend[bi] = '\0';
    }

    struct transcribe_session_params sp;
    e->session_params_init(&sp);
    sp.n_threads = threads;
    st = e->session_init(e->model, &sp, &e->session);
    if (st != TRANSCRIBE_OK || !e->session) {
        error_text(error, capacity, e->status_string(st));
        goto fail;
    }
    return e;
fail:
    zirmeto_cohere_destroy(e);
    return NULL;
}

const char *zirmeto_cohere_backend(const ZirmetoCohere *engine) {
    return engine ? engine->backend : NULL;
}

const char *zirmeto_cohere_version(const ZirmetoCohere *engine) {
    return (engine && engine->version) ? engine->version() : NULL;
}

void zirmeto_cohere_result_destroy(ZirmetoCohereResult *result) {
    if (!result) return;
    free(result->text);
    if (result->words) {
        for (int32_t i = 0; i < result->count; i++) {
            free(result->words[i].text);
        }
        free(result->words);
    }
    free(result);
}

ZirmetoCohereResult *zirmeto_cohere_decode(
    ZirmetoCohere *e,
    const float *samples,
    int32_t count,
    const char *language,
    char *error,
    size_t capacity) {
    if (!e || !samples || count <= 0 || count > 480000) {
        error_text(error, capacity, "Invalid audio segment");
        return NULL;
    }
    for (int32_t i = 0; i < count; i++) {
        if (!isfinite(samples[i])) {
            error_text(error, capacity, "Non-finite PCM sample");
            return NULL;
        }
    }

    struct transcribe_run_params rp;
    e->run_params_init(&rp);
    rp.timestamps = TRANSCRIBE_TIMESTAMPS_WORD;
    rp.language = (language && language[0] != '\0') ? language : NULL;
    rp.transcript_style = TRANSCRIBE_TRANSCRIPT_STYLE_VERBATIM;

    transcribe_status st = e->run(e->session, samples, count, &rp);
    if (st != TRANSCRIBE_OK &&
        st != TRANSCRIBE_ERR_OUTPUT_TRUNCATED &&
        st != TRANSCRIBE_ERR_OUTPUT_REPETITION) {
        error_text(error, capacity, e->status_string(st));
        return NULL;
    }

    const char *full = e->full_text(e->session);
    int n_words = e->n_words(e->session);
    if (n_words < 0 || n_words > 16384) {
        error_text(error, capacity, "Invalid word count from transcribe.cpp");
        return NULL;
    }

    ZirmetoCohereResult *out = calloc(1, sizeof(*out));
    if (!out) return NULL;
    out->status = (int32_t)st;
    out->text = strdup(full ? full : "");
    if (!out->text) {
        zirmeto_cohere_result_destroy(out);
        return NULL;
    }

    if (n_words > 0) {
        out->words = calloc((size_t)n_words, sizeof(ZirmetoCohereWord));
        if (!out->words) {
            zirmeto_cohere_result_destroy(out);
            return NULL;
        }
        int32_t written = 0;
        for (int i = 0; i < n_words; i++) {
            struct transcribe_word w;
            e->word_init(&w);
            if (e->get_word(e->session, i, &w) != TRANSCRIBE_OK || !w.text) {
                // Skipping a row silently publishes a transcript with missing words.
                out->count = written;
                zirmeto_cohere_result_destroy(out);
                error_text(error, capacity, "Cannot read a timed word");
                return NULL;
            }
            out->words[written].text = strdup(w.text);
            if (!out->words[written].text) {
                out->count = written;
                zirmeto_cohere_result_destroy(out);
                return NULL;
            }
            out->words[written].t0_ms = w.t0_ms;
            out->words[written].t1_ms = w.t1_ms;
            written++;
        }
        out->count = written;
    }
    return out;
}

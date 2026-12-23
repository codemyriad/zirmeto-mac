// SPDX-License-Identifier: GPL-3.0-or-later
// Private layout shared with the test-only draft reader. Not part of the installed C interface.
#pragma once
#include "vendor/transcribe.h"

struct ZirmetoCohere {
    void *library;
    struct transcribe_model *model;
    struct transcribe_session *session;
    const char *(*version)(void);
    const char *(*status_string)(int);
    const char *(*model_backend)(const struct transcribe_model *);
    void (*load_params_init)(struct transcribe_model_load_params *);
    transcribe_status (*model_load_file)(const char *, const struct transcribe_model_load_params *, struct transcribe_model **);
    void (*model_free)(struct transcribe_model *);
    void (*session_params_init)(struct transcribe_session_params *);
    transcribe_status (*session_init)(struct transcribe_model *, const struct transcribe_session_params *, struct transcribe_session **);
    void (*session_free)(struct transcribe_session *);
    void (*run_params_init)(struct transcribe_run_params *);
    transcribe_status (*run)(struct transcribe_session *, const float *, int, const struct transcribe_run_params *);
    const char *(*full_text)(const struct transcribe_session *);
    int (*n_words)(const struct transcribe_session *);
    void (*word_init)(struct transcribe_word *);
    transcribe_status (*get_word)(const struct transcribe_session *, int, struct transcribe_word *);
    char backend[32];
};

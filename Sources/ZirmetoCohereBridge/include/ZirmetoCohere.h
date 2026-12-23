// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef ZIRMETO_COHERE_H
#define ZIRMETO_COHERE_H

#include <stdint.h>
#include <stddef.h>

typedef struct ZirmetoCohere ZirmetoCohere;

typedef struct ZirmetoCohereWord {
    char *text;
    int64_t t0_ms;
    int64_t t1_ms;
} ZirmetoCohereWord;

typedef struct ZirmetoCohereResult {
    char *text;
    ZirmetoCohereWord *words;
    int32_t count;
    int32_t status;
} ZirmetoCohereResult;

// Inputs are verified by the Swift asset capability before this call. No
// direct libtranscribe/ggml symbols are linked, so importing the module loads no engine.
ZirmetoCohere *zirmeto_cohere_create(
    const char *library,
    const char *model_gguf,
    int32_t threads,
    int32_t use_metal,
    char *error,
    size_t capacity);

void zirmeto_cohere_destroy(ZirmetoCohere *engine);

// Returns the actual backend bound to the loaded model (e.g. "metal" or "cpu"),
// reflecting any runtime CPU fallback. Borrowed pointer valid until destroy.
const char *zirmeto_cohere_backend(const ZirmetoCohere *engine);

// Returns the loaded transcribe.cpp runtime version string. Borrowed pointer valid until destroy.
const char *zirmeto_cohere_version(const ZirmetoCohere *engine);

ZirmetoCohereResult *zirmeto_cohere_decode(
    ZirmetoCohere *engine,
    const float *samples,
    int32_t count,
    const char *language,
    char *error,
    size_t capacity);

void zirmeto_cohere_result_destroy(ZirmetoCohereResult *result);

#endif

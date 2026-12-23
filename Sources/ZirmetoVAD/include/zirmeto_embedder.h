// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct ZirmetoEmbedder ZirmetoEmbedder;

ZirmetoEmbedder *zirmeto_embedder_create(const char *library, const char *model,
                                         int intra_op_threads, char *error, size_t capacity);

int zirmeto_embedder_embed(ZirmetoEmbedder *embedder,
                           const int64_t *input_ids,
                           const int64_t *attention_mask,
                           size_t seq_len,
                           float *output_768,
                           char *error,
                           size_t capacity);

void zirmeto_embedder_destroy(ZirmetoEmbedder *embedder);

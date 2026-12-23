// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stddef.h>
#include <stdint.h>
typedef struct ZirmetoVAD ZirmetoVAD;
ZirmetoVAD *zirmeto_vad_create(const char *library, const char *model, char *error, size_t capacity);
int zirmeto_vad_probability(ZirmetoVAD *, const float *frame512, float *probability, char *error, size_t capacity);
void zirmeto_vad_reset(ZirmetoVAD *);
void zirmeto_vad_destroy(ZirmetoVAD *);

// D11's 97-tap centred FIR. Input starts at base; output_count consecutive
// samples begin at first_output. Binary32 inputs, ordered binary64 accumulation.
void zirmeto_fir_48k_16k(const float *coefficients, const float *samples,
                        int64_t base, int64_t total, int64_t first_output,
                        float *output, size_t output_count);

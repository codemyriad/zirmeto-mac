// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <stdint.h>

struct ZirmetoCohere;
// Borrowed until the next call on the same session.
const char *zirmeto_test_draft(struct ZirmetoCohere *engine, const float *samples, int32_t count);

// A failed getter after one successfully copied row must fail the whole decode.
int zirmeto_test_missing_word(void);

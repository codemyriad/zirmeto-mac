// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef ZIRMETO_OPUS_H
#define ZIRMETO_OPUS_H
#include <stddef.h>
typedef struct ZirmetoOpusEncoder ZirmetoOpusEncoder;
/* Caller verifies the library's signed-bundle identity before this may dlopen. */
ZirmetoOpusEncoder *zirmeto_opus_create(const char *path, int bitrate, int cutoff,
    int *lookahead, char *error, size_t capacity);
int zirmeto_opus_encode(ZirmetoOpusEncoder *encoder, const float *samples,
    size_t count, unsigned char *output, size_t capacity, char *error, size_t errorCapacity);
void zirmeto_opus_destroy(ZirmetoOpusEncoder *encoder);
#endif

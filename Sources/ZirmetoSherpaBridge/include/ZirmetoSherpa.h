// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef ZIRMETO_SHERPA_H
#define ZIRMETO_SHERPA_H
#include <stdint.h>
#include <stddef.h>
typedef struct ZirmetoSherpa ZirmetoSherpa;
typedef struct ZirmetoSherpaResult ZirmetoSherpaResult;
typedef struct ZirmetoDiarizer ZirmetoDiarizer;
typedef struct ZirmetoDiarizerSegment {
    float start;
    float end;
    int32_t speaker;
} ZirmetoDiarizerSegment;
typedef struct ZirmetoVoiceExtractor ZirmetoVoiceExtractor;
// Inputs are verified by the Swift asset capability before this call. No
// direct sherpa/ORT symbols are linked, so importing the module loads no engine.
ZirmetoSherpa *zirmeto_sherpa_create(const char *library, const char *ort, const char *model, int32_t num_threads, char *error, size_t capacity);
void zirmeto_sherpa_destroy(ZirmetoSherpa *engine);
ZirmetoSherpaResult *zirmeto_sherpa_decode(ZirmetoSherpa *engine, const float *samples, int32_t count);
void zirmeto_sherpa_result_destroy(ZirmetoSherpa *engine, ZirmetoSherpaResult *result);
const char *zirmeto_sherpa_text(const ZirmetoSherpaResult *result);
int32_t zirmeto_sherpa_count(const ZirmetoSherpaResult *result);
const char *zirmeto_sherpa_token(const ZirmetoSherpaResult *result, int32_t index);
float zirmeto_sherpa_timestamp(const ZirmetoSherpaResult *result, int32_t index);
float zirmeto_sherpa_duration(const ZirmetoSherpaResult *result, int32_t index);
int zirmeto_voice_embedding(const char *library, const char *ort, const char *model, const float *samples, int32_t count, float *output);
// Nemotron/Sortformer speaker diarization (streaming chunk or full-track PCM at 16 kHz).
ZirmetoDiarizer *zirmeto_diarizer_create(const char *library, const char *ort, const char *model, int32_t num_threads, float min_duration_on, float min_duration_off, char *error, size_t capacity);
void zirmeto_diarizer_destroy(ZirmetoDiarizer *diarizer);
typedef void (*ZirmetoDiarizerProgressCallback)(int32_t processed_chunks, int32_t total_chunks, void *user_data);
int32_t zirmeto_diarizer_process(ZirmetoDiarizer *diarizer, const float *samples, int32_t count, ZirmetoDiarizerSegment **segments_out);
int32_t zirmeto_diarizer_process_with_progress(ZirmetoDiarizer *diarizer, const float *samples, int32_t count, ZirmetoDiarizerProgressCallback callback, void *user_data, ZirmetoDiarizerSegment **segments_out);
void zirmeto_diarizer_free_segments(ZirmetoDiarizerSegment *segments);
// Reusable CAM++ speaker embedding extractor for opportunistic live voiceprint matching.
ZirmetoVoiceExtractor *zirmeto_voice_extractor_create(const char *library, const char *ort, const char *model, int32_t num_threads, char *error, size_t capacity);
void zirmeto_voice_extractor_destroy(ZirmetoVoiceExtractor *extractor);
int zirmeto_voice_extractor_compute(ZirmetoVoiceExtractor *extractor, const float *samples, int32_t count, float *output);
#endif

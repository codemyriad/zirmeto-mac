// SPDX-License-Identifier: GPL-3.0-or-later
#include "ZirmetoSherpa.h"
#include "vendor/c-api.h"
#include <dlfcn.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <math.h>

struct ZirmetoSherpa {
    void *ort, *library;
    const SherpaOnnxOfflineRecognizer *recognizer;
    const SherpaOnnxOfflineRecognizer *(*create)(const SherpaOnnxOfflineRecognizerConfig *);
    void (*destroy)(const SherpaOnnxOfflineRecognizer *);
    const SherpaOnnxOfflineStream *(*stream)(const SherpaOnnxOfflineRecognizer *);
    void (*destroy_stream)(const SherpaOnnxOfflineStream *);
    void (*accept)(const SherpaOnnxOfflineStream *, int32_t, const float *, int32_t);
    void (*decode)(const SherpaOnnxOfflineRecognizer *, const SherpaOnnxOfflineStream *);
    const SherpaOnnxOfflineRecognizerResult *(*result)(const SherpaOnnxOfflineStream *);
    void (*destroy_result)(const SherpaOnnxOfflineRecognizerResult *);
};
struct ZirmetoSherpaResult { const SherpaOnnxOfflineRecognizerResult *value; };

static void error_text(char *out, size_t capacity, const char *text) {
    if (out && capacity) snprintf(out,capacity,"%s",text ? text : "Parakeet runtime error");
}
void zirmeto_sherpa_destroy(ZirmetoSherpa *engine) {
    if (!engine) return;
    if (engine->recognizer) engine->destroy(engine->recognizer);
    if (engine->library) dlclose(engine->library);
    if (engine->ort) dlclose(engine->ort);
    free(engine);
}
ZirmetoSherpa *zirmeto_sherpa_create(const char *library, const char *ort, const char *model, int32_t num_threads, char *error, size_t capacity) {
    const char *telemetry = getenv("ORT_DISABLE_TELEMETRY");
    if (!telemetry || strcmp(telemetry,"1")) { error_text(error,capacity,"ORT_DISABLE_TELEMETRY must be 1"); return NULL; }
    ZirmetoSherpa *e = calloc(1,sizeof(*e));
    if (!e) return NULL;
    e->ort = dlopen(ort,RTLD_NOW | RTLD_LOCAL);
    if (!e->ort) { error_text(error,capacity,dlerror()); goto fail; }
    e->library = dlopen(library,RTLD_NOW | RTLD_LOCAL);
    if (!e->library) { error_text(error,capacity,dlerror()); goto fail; }
    const char *(*version)(void) = dlsym(e->library,"SherpaOnnxGetVersionStr");
    const char *(*ort_version)(void) = dlsym(e->library,"SherpaOnnxGetOnnxruntimeVersionStr");
    if (!version || !ort_version || !version() || !ort_version() ||
        strcmp(version(),"1.13.7+cassini-parakeet-v3-reference-v1.nemotron-diarization-v2.parakeet-ultra-v1") ||
        strcmp(ort_version(),"1.28.1")) { error_text(error,capacity,"D16 fork/runtime version mismatch"); goto fail; }
#define BIND(field, symbol) do { *(void **)(&e->field) = dlsym(e->library,symbol); if (!e->field) { error_text(error,capacity,"Missing " symbol); goto fail; } } while (0)
    BIND(create,"SherpaOnnxCreateOfflineRecognizer"); BIND(destroy,"SherpaOnnxDestroyOfflineRecognizer");
    BIND(stream,"SherpaOnnxCreateOfflineStream"); BIND(destroy_stream,"SherpaOnnxDestroyOfflineStream");
    BIND(accept,"SherpaOnnxAcceptWaveformOffline"); BIND(decode,"SherpaOnnxDecodeOfflineStream");
    BIND(result,"SherpaOnnxGetOfflineStreamResult"); BIND(destroy_result,"SherpaOnnxDestroyOfflineRecognizerResult");
#undef BIND
    char *encoder = NULL, *decoder = NULL, *joiner = NULL, *tokens = NULL;
    if (asprintf(&encoder,"%s/encoder.int8.onnx",model) < 0 || asprintf(&decoder,"%s/decoder.int8.onnx",model) < 0 ||
        asprintf(&joiner,"%s/joiner.int8.onnx",model) < 0 || asprintf(&tokens,"%s/tokens.txt",model) < 0) {
        free(encoder); free(decoder); free(joiner); free(tokens); error_text(error,capacity,"Model path allocation failed"); goto fail;
    }
    SherpaOnnxOfflineRecognizerConfig config = {0};
    config.feat_config.sample_rate = 16000; config.feat_config.feature_dim = 128;
    config.model_config.transducer.encoder = encoder; config.model_config.transducer.decoder = decoder; config.model_config.transducer.joiner = joiner;
    config.model_config.tokens = tokens; config.model_config.num_threads = num_threads; config.model_config.provider = "cpu";
    config.model_config.model_type = "nemo_transducer"; config.decoding_method = "greedy_search";
    e->recognizer = e->create(&config);
    free(encoder); free(decoder); free(joiner); free(tokens);
    if (!e->recognizer) { error_text(error,capacity,"Cannot create D16 recognizer"); goto fail; }
    return e;
fail:
    zirmeto_sherpa_destroy(e); return NULL;
}
ZirmetoSherpaResult *zirmeto_sherpa_decode(ZirmetoSherpa *e, const float *samples, int32_t count) {
    if (!e || !samples || count <= 0 || count > 480000) return NULL;
    for (int32_t i = 0; i < count; i++) if (!isfinite(samples[i])) return NULL;
    const SherpaOnnxOfflineStream *stream = e->stream(e->recognizer);
    if (!stream) return NULL;
    e->accept(stream,16000,samples,count); e->decode(e->recognizer,stream);
    const SherpaOnnxOfflineRecognizerResult *result = e->result(stream);
    e->destroy_stream(stream);
    if (!result) return NULL;
    if (result->count < 0 || result->count > 16384 || !result->text ||
        (result->count && (!result->tokens_arr || !result->timestamps || !result->durations))) { e->destroy_result(result); return NULL; }
    ZirmetoSherpaResult *out = malloc(sizeof(*out));
    if (!out) { e->destroy_result(result); return NULL; }
    out->value = result; return out;
}
void zirmeto_sherpa_result_destroy(ZirmetoSherpa *e, ZirmetoSherpaResult *result) { if (result) { e->destroy_result(result->value); free(result); } }
const char *zirmeto_sherpa_text(const ZirmetoSherpaResult *r) { return r->value->text; }
int32_t zirmeto_sherpa_count(const ZirmetoSherpaResult *r) { return r->value->count; }
const char *zirmeto_sherpa_token(const ZirmetoSherpaResult *r, int32_t i) { return i >= 0 && i < r->value->count ? r->value->tokens_arr[i] : NULL; }
float zirmeto_sherpa_timestamp(const ZirmetoSherpaResult *r, int32_t i) { return i >= 0 && i < r->value->count ? r->value->timestamps[i] : NAN; }
float zirmeto_sherpa_duration(const ZirmetoSherpaResult *r, int32_t i) { return i >= 0 && i < r->value->count ? r->value->durations[i] : NAN; }

// A separate, short-lived worker owns each biometric computation.
int zirmeto_voice_embedding(const char *library, const char *ort, const char *model, const float *samples, int32_t count, float *output) {
    const char *telemetry = getenv("ORT_DISABLE_TELEMETRY");
    if (!telemetry || strcmp(telemetry,"1") || count < 64000 || count > 720000 || !samples || !output) return 0;
    for (int i=0;i<count;i++) if (!isfinite(samples[i])) return 0;
    void *o=dlopen(ort,RTLD_NOW|RTLD_LOCAL), *l=NULL;
    if (!o) return 0;
    l=dlopen(library,RTLD_NOW|RTLD_LOCAL);
    int ok=0;
    if (!l) goto done;
#define VOICE_BIND(name, symbol) __typeof__(&symbol) name = (__typeof__(&symbol))dlsym(l,#symbol); if (!name) goto done
    VOICE_BIND(create,SherpaOnnxCreateSpeakerEmbeddingExtractor);
    VOICE_BIND(destroy,SherpaOnnxDestroySpeakerEmbeddingExtractor);
    VOICE_BIND(dim,SherpaOnnxSpeakerEmbeddingExtractorDim);
    VOICE_BIND(stream,SherpaOnnxSpeakerEmbeddingExtractorCreateStream);
    VOICE_BIND(accept,SherpaOnnxOnlineStreamAcceptWaveform);
    VOICE_BIND(finish,SherpaOnnxOnlineStreamInputFinished);
    VOICE_BIND(ready,SherpaOnnxSpeakerEmbeddingExtractorIsReady);
    VOICE_BIND(compute,SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding);
    VOICE_BIND(free_embedding,SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding);
    VOICE_BIND(free_stream,SherpaOnnxDestroyOnlineStream);
#undef VOICE_BIND
    SherpaOnnxSpeakerEmbeddingExtractorConfig config={0};
    config.model=model; config.num_threads=2; config.provider="cpu";
    const SherpaOnnxSpeakerEmbeddingExtractor *e=create(&config);
    if (!e) goto done;
    if (dim(e)==512) {
        const SherpaOnnxOnlineStream *s=stream(e);
        if (s) {
            accept(s,16000,samples,count); finish(s);
            if (ready(e,s)) {
                const float *v=compute(e,s);
                if (v) { memcpy(output,v,512*sizeof(float)); free_embedding(v); ok=1; }
            }
            free_stream(s);
        }
    }
    destroy(e);
done:
    if (l) dlclose(l);
    dlclose(o);
    return ok;
}

struct ZirmetoDiarizer {
    void *ort, *library;
    const SherpaOnnxOfflineSpeakerDiarization *sd;
    const SherpaOnnxOfflineSpeakerDiarization *(*create)(const SherpaOnnxOfflineSpeakerDiarizationConfig *);
    void (*destroy)(const SherpaOnnxOfflineSpeakerDiarization *);
    const SherpaOnnxOfflineSpeakerDiarizationResult *(*process)(const SherpaOnnxOfflineSpeakerDiarization *, const float *, int32_t);
    const SherpaOnnxOfflineSpeakerDiarizationResult *(*process_with_callback)(const SherpaOnnxOfflineSpeakerDiarization *, const float *, int32_t, SherpaOnnxOfflineSpeakerDiarizationProgressCallback, void *);
    int32_t (*num_segments)(const SherpaOnnxOfflineSpeakerDiarizationResult *);
    const SherpaOnnxOfflineSpeakerDiarizationSegment *(*sort_by_start)(const SherpaOnnxOfflineSpeakerDiarizationResult *);
    void (*destroy_segment)(const SherpaOnnxOfflineSpeakerDiarizationSegment *);
    void (*destroy_result)(const SherpaOnnxOfflineSpeakerDiarizationResult *);
};

void zirmeto_diarizer_destroy(ZirmetoDiarizer *d) {
    if (!d) return;
    if (d->sd && d->destroy) d->destroy(d->sd);
    if (d->library) dlclose(d->library);
    if (d->ort) dlclose(d->ort);
    free(d);
}

ZirmetoDiarizer *zirmeto_diarizer_create(const char *library, const char *ort, const char *model, int32_t num_threads, float min_duration_on, float min_duration_off, char *error, size_t capacity) {
    const char *telemetry = getenv("ORT_DISABLE_TELEMETRY");
    if (!telemetry || strcmp(telemetry, "1")) { error_text(error, capacity, "ORT_DISABLE_TELEMETRY must be 1"); return NULL; }
    if (!library || !ort || !model) { error_text(error, capacity, "Invalid diarizer arguments"); return NULL; }
    ZirmetoDiarizer *d = calloc(1, sizeof(*d));
    if (!d) return NULL;
    d->ort = dlopen(ort, RTLD_NOW | RTLD_LOCAL);
    if (!d->ort) { error_text(error, capacity, dlerror()); goto fail; }
    d->library = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!d->library) { error_text(error, capacity, dlerror()); goto fail; }
    const char *(*version)(void) = dlsym(d->library, "SherpaOnnxGetVersionStr");
    const char *(*ort_version)(void) = dlsym(d->library, "SherpaOnnxGetOnnxruntimeVersionStr");
    if (!version || !ort_version || !version() || !ort_version() ||
        strcmp(version(), "1.13.7+cassini-parakeet-v3-reference-v1.nemotron-diarization-v2.parakeet-ultra-v1") ||
        strcmp(ort_version(), "1.28.1")) { error_text(error, capacity, "D16 fork/runtime version mismatch"); goto fail; }
#define DIAR_BIND(field, symbol) do { *(void **)(&d->field) = dlsym(d->library, symbol); if (!d->field) { error_text(error, capacity, "Missing " symbol); goto fail; } } while (0)
    DIAR_BIND(create, "SherpaOnnxCreateOfflineSpeakerDiarization");
    DIAR_BIND(destroy, "SherpaOnnxDestroyOfflineSpeakerDiarization");
    DIAR_BIND(process, "SherpaOnnxOfflineSpeakerDiarizationProcess");
    *(void **)(&d->process_with_callback) = dlsym(d->library, "SherpaOnnxOfflineSpeakerDiarizationProcessWithCallback");
    DIAR_BIND(num_segments, "SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments");
    DIAR_BIND(sort_by_start, "SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime");
    DIAR_BIND(destroy_segment, "SherpaOnnxOfflineSpeakerDiarizationDestroySegment");
    DIAR_BIND(destroy_result, "SherpaOnnxOfflineSpeakerDiarizationDestroyResult");
#undef DIAR_BIND
    SherpaOnnxOfflineSpeakerDiarizationConfig config = {0};
    // Zirmeto sherpa-onnx fork (commit 7c2d358) routes Nemotron-3-Diarization
    // Sortformer models passed in the pyannote slot to segmentation.sortformer.
    config.segmentation.pyannote.model = model;
    config.segmentation.num_threads = num_threads > 0 ? num_threads : 2;
    config.segmentation.provider = "cpu";
    config.min_duration_on = min_duration_on >= 0.0f ? min_duration_on : 0.0f;
    config.min_duration_off = min_duration_off >= 0.0f ? min_duration_off : 0.0f;
    d->sd = d->create(&config);
    if (!d->sd) { error_text(error, capacity, "Cannot create Nemotron/Sortformer diarizer"); goto fail; }
    return d;
fail:
    zirmeto_diarizer_destroy(d);
    return NULL;
}

typedef struct ZirmetoDiarizerProgressThunk {
    ZirmetoDiarizerProgressCallback callback;
    void *user_data;
} ZirmetoDiarizerProgressThunk;

static int32_t zirmeto_diarizer_progress_trampoline(int32_t num_processed_chunks, int32_t num_total_chunks, void *arg) {
    ZirmetoDiarizerProgressThunk *thunk = (ZirmetoDiarizerProgressThunk *)arg;
    if (thunk && thunk->callback) {
        thunk->callback(num_processed_chunks, num_total_chunks, thunk->user_data);
    }
    return 0;
}

int32_t zirmeto_diarizer_process_with_progress(ZirmetoDiarizer *d, const float *samples, int32_t count, ZirmetoDiarizerProgressCallback callback, void *user_data, ZirmetoDiarizerSegment **segments_out) {
    if (!d || !d->sd || !samples || count <= 0 || !segments_out) return -1;
    *segments_out = NULL;
    for (int32_t i = 0; i < count; i++) if (!isfinite(samples[i])) return -1;
    const SherpaOnnxOfflineSpeakerDiarizationResult *result = NULL;
    if (callback && d->process_with_callback) {
        ZirmetoDiarizerProgressThunk thunk = { callback, user_data };
        result = d->process_with_callback(d->sd, samples, count, zirmeto_diarizer_progress_trampoline, &thunk);
    } else {
        result = d->process(d->sd, samples, count);
    }
    if (!result) return -1;
    int32_t n = d->num_segments(result);
    if (n <= 0) {
        d->destroy_result(result);
        return 0;
    }
    const SherpaOnnxOfflineSpeakerDiarizationSegment *raw = d->sort_by_start(result);
    if (!raw) {
        d->destroy_result(result);
        return -1;
    }
    ZirmetoDiarizerSegment *out = calloc((size_t)n, sizeof(*out));
    if (!out) {
        d->destroy_segment(raw);
        d->destroy_result(result);
        return -1;
    }
    for (int32_t i = 0; i < n; i++) {
        out[i].start = raw[i].start;
        out[i].end = raw[i].end;
        out[i].speaker = raw[i].speaker;
    }
    d->destroy_segment(raw);
    d->destroy_result(result);
    *segments_out = out;
    return n;
}

int32_t zirmeto_diarizer_process(ZirmetoDiarizer *d, const float *samples, int32_t count, ZirmetoDiarizerSegment **segments_out) {
    return zirmeto_diarizer_process_with_progress(d, samples, count, NULL, NULL, segments_out);
}

void zirmeto_diarizer_free_segments(ZirmetoDiarizerSegment *segments) {
    free(segments);
}

struct ZirmetoVoiceExtractor {
    void *ort, *library;
    const SherpaOnnxSpeakerEmbeddingExtractor *extractor;
    void (*destroy)(const SherpaOnnxSpeakerEmbeddingExtractor *);
    int32_t (*dim)(const SherpaOnnxSpeakerEmbeddingExtractor *);
    const SherpaOnnxOnlineStream *(*stream)(const SherpaOnnxSpeakerEmbeddingExtractor *);
    void (*accept)(const SherpaOnnxOnlineStream *, int32_t, const float *, int32_t);
    void (*finish)(const SherpaOnnxOnlineStream *);
    int32_t (*ready)(const SherpaOnnxSpeakerEmbeddingExtractor *, const SherpaOnnxOnlineStream *);
    const float *(*compute)(const SherpaOnnxSpeakerEmbeddingExtractor *, const SherpaOnnxOnlineStream *);
    void (*free_embedding)(const float *);
    void (*free_stream)(const SherpaOnnxOnlineStream *);
};

void zirmeto_voice_extractor_destroy(ZirmetoVoiceExtractor *v) {
    if (!v) return;
    if (v->extractor && v->destroy) v->destroy(v->extractor);
    if (v->library) dlclose(v->library);
    if (v->ort) dlclose(v->ort);
    free(v);
}

ZirmetoVoiceExtractor *zirmeto_voice_extractor_create(const char *library, const char *ort, const char *model, int32_t num_threads, char *error, size_t capacity) {
    const char *telemetry = getenv("ORT_DISABLE_TELEMETRY");
    if (!telemetry || strcmp(telemetry, "1")) { error_text(error, capacity, "ORT_DISABLE_TELEMETRY must be 1"); return NULL; }
    if (!library || !ort || !model) { error_text(error, capacity, "Invalid voice extractor arguments"); return NULL; }
    ZirmetoVoiceExtractor *v = calloc(1, sizeof(*v));
    if (!v) return NULL;
    v->ort = dlopen(ort, RTLD_NOW | RTLD_LOCAL);
    if (!v->ort) { error_text(error, capacity, dlerror()); goto fail; }
    v->library = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!v->library) { error_text(error, capacity, dlerror()); goto fail; }
    const SherpaOnnxSpeakerEmbeddingExtractor *(*create)(const SherpaOnnxSpeakerEmbeddingExtractorConfig *) = dlsym(v->library, "SherpaOnnxCreateSpeakerEmbeddingExtractor");
    if (!create) { error_text(error, capacity, "Missing SherpaOnnxCreateSpeakerEmbeddingExtractor"); goto fail; }
#define VE_BIND(field, symbol) do { *(void **)(&v->field) = dlsym(v->library, symbol); if (!v->field) { error_text(error, capacity, "Missing " symbol); goto fail; } } while (0)
    VE_BIND(destroy, "SherpaOnnxDestroySpeakerEmbeddingExtractor");
    VE_BIND(dim, "SherpaOnnxSpeakerEmbeddingExtractorDim");
    VE_BIND(stream, "SherpaOnnxSpeakerEmbeddingExtractorCreateStream");
    VE_BIND(accept, "SherpaOnnxOnlineStreamAcceptWaveform");
    VE_BIND(finish, "SherpaOnnxOnlineStreamInputFinished");
    VE_BIND(ready, "SherpaOnnxSpeakerEmbeddingExtractorIsReady");
    VE_BIND(compute, "SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding");
    VE_BIND(free_embedding, "SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding");
    VE_BIND(free_stream, "SherpaOnnxDestroyOnlineStream");
#undef VE_BIND
    SherpaOnnxSpeakerEmbeddingExtractorConfig config = {0};
    config.model = model;
    config.num_threads = num_threads > 0 ? num_threads : 2;
    config.provider = "cpu";
    v->extractor = create(&config);
    if (!v->extractor || v->dim(v->extractor) != 512) { error_text(error, capacity, "Cannot create CAM++ speaker extractor"); goto fail; }
    return v;
fail:
    zirmeto_voice_extractor_destroy(v);
    return NULL;
}

int zirmeto_voice_extractor_compute(ZirmetoVoiceExtractor *v, const float *samples, int32_t count, float *output) {
    if (!v || !v->extractor || !samples || !output || count < 64000 || count > 720000) return 0;
    for (int32_t i = 0; i < count; i++) if (!isfinite(samples[i])) return 0;
    const SherpaOnnxOnlineStream *s = v->stream(v->extractor);
    if (!s) return 0;
    int ok = 0;
    v->accept(s, 16000, samples, count);
    v->finish(s);
    if (v->ready(v->extractor, s)) {
        const float *emb = v->compute(v->extractor, s);
        if (emb) {
            memcpy(output, emb, 512 * sizeof(float));
            v->free_embedding(emb);
            ok = 1;
        }
    }
    v->free_stream(s);
    return ok;
}

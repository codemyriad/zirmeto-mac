// SPDX-License-Identifier: GPL-3.0-or-later
#include "zirmeto_embedder.h"
#include "onnxruntime_c_api.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct ZirmetoEmbedder {
    void *library;
    const OrtApi *api;
    OrtEnv *env;
    OrtSession *session;
    OrtMemoryInfo *memory;
    int has_token_type_ids;
    unsigned feature_inputs;
};

static int embedder_checked(ZirmetoEmbedder *e, OrtStatus *status, char *error, size_t capacity) {
    if (!status) return 1;
    if (error && capacity > 0) {
        snprintf(error, capacity, "%s", e->api->GetErrorMessage(status));
    }
    e->api->ReleaseStatus(status);
    return 0;
}

void zirmeto_embedder_destroy(ZirmetoEmbedder *e) {
    if (!e) return;
    if (e->memory) e->api->ReleaseMemoryInfo(e->memory);
    if (e->session) e->api->ReleaseSession(e->session);
    if (e->env) e->api->ReleaseEnv(e->env);
    if (e->library) dlclose(e->library);
    free(e);
}

ZirmetoEmbedder *zirmeto_embedder_create(const char *library, const char *model,
                                         int intra_op_threads, char *error, size_t capacity) {
    if (!library || !model) {
        if (error && capacity > 0) snprintf(error, capacity, "Missing library or model path");
        return NULL;
    }
    ZirmetoEmbedder *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    e->library = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!e->library) {
        if (error && capacity > 0) snprintf(error, capacity, "%s", dlerror());
        goto fail;
    }
    const OrtApiBase *(*base)(void) = dlsym(e->library, "OrtGetApiBase");
    if (!base || !(e->api = base()->GetApi(ORT_API_VERSION))) {
        if (error && capacity > 0) snprintf(error, capacity, "Unsupported ONNX Runtime API");
        goto fail;
    }
    OrtSessionOptions *options = NULL;
    OrtAllocator *allocator = NULL;
    size_t input_count = 0;
    #define CHECK(expr) if (!embedder_checked(e, (expr), error, capacity)) goto options_fail
    CHECK(e->api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "zirmeto-embed", &e->env));
    CHECK(e->api->DisableTelemetryEvents(e->env));
    CHECK(e->api->CreateSessionOptions(&options));
    CHECK(e->api->SetIntraOpNumThreads(options, intra_op_threads > 0 ? intra_op_threads : 1));
    CHECK(e->api->SetInterOpNumThreads(options, 1));
    CHECK(e->api->CreateSession(e->env, model, options, &e->session));
    CHECK(e->api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &e->memory));
    CHECK(e->api->GetAllocatorWithDefaultOptions(&allocator));
    CHECK(e->api->SessionGetInputCount(e->session, &input_count));
    for (size_t i = 0; i < input_count; i++) {
        char *name = NULL;
        CHECK(e->api->SessionGetInputName(e->session, i, allocator, &name));
        if (name && strcmp(name, "token_type_ids") == 0) {
            e->has_token_type_ids = 1;
        }
        // The text export keeps required multimodal inputs. Text-only retrieval
        // supplies zero tokens, each with the graph's fixed feature width of 512.
        if (name && strcmp(name, "image_features") == 0) e->feature_inputs |= 1;
        if (name && strcmp(name, "video_features") == 0) e->feature_inputs |= 2;
        if (name && strcmp(name, "audio_features") == 0) e->feature_inputs |= 4;
        if (name) {
            OrtStatus *free_status = e->api->AllocatorFree(allocator, name);
            if (free_status) e->api->ReleaseStatus(free_status);
        }
    }
    e->api->ReleaseSessionOptions(options);
    return e;
options_fail:
    if (options) e->api->ReleaseSessionOptions(options);
fail:
    zirmeto_embedder_destroy(e);
    return NULL;
    #undef CHECK
}

int zirmeto_embedder_embed(ZirmetoEmbedder *e,
                           const int64_t *input_ids,
                           const int64_t *attention_mask,
                           size_t seq_len,
                           float *output_768,
                           char *error,
                           size_t capacity) {
    if (!e || !input_ids || !attention_mask || !output_768 || seq_len == 0 || seq_len > 512) {
        if (error && capacity > 0) snprintf(error, capacity, "Invalid embedder arguments");
        return 0;
    }
    int64_t shape[2] = {1, (int64_t)seq_len};
    int64_t token_type_ids[512] = {0};
    OrtValue *inputs[6] = {0};
    OrtValue *outputs[1] = {0};
    OrtTensorTypeAndShapeInfo *info = NULL;
    const char *in_names[6] = {"input_ids", "attention_mask"};
    const char *out_names[1] = {"sentence_embedding"};
    size_t in_count = 2;
    int ok = 0;

    #define CHECK(expr) if (!embedder_checked(e, (expr), error, capacity)) goto done
    CHECK(e->api->CreateTensorWithDataAsOrtValue(
        e->memory, (void *)input_ids, seq_len * sizeof(int64_t),
        shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &inputs[0]));
    CHECK(e->api->CreateTensorWithDataAsOrtValue(
        e->memory, (void *)attention_mask, seq_len * sizeof(int64_t),
        shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &inputs[1]));
    if (e->has_token_type_ids) {
        in_names[in_count] = "token_type_ids";
        CHECK(e->api->CreateTensorWithDataAsOrtValue(
            e->memory, token_type_ids, seq_len * sizeof(int64_t),
            shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &inputs[in_count]));
        in_count++;
    }
    const char *feature_names[3] = {"image_features", "video_features", "audio_features"};
    int64_t feature_shape[2] = {0, 512};
    float empty_feature = 0;
    for (unsigned i = 0; i < 3; i++) {
        if (!(e->feature_inputs & (1u << i))) continue;
        in_names[in_count] = feature_names[i];
        CHECK(e->api->CreateTensorWithDataAsOrtValue(
            e->memory, &empty_feature, 0, feature_shape, 2,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &inputs[in_count]));
        in_count++;
    }
    CHECK(e->api->Run(e->session, NULL, in_names, (const OrtValue *const *)inputs,
                      in_count, out_names, 1, outputs));
    CHECK(e->api->GetTensorTypeAndShape(outputs[0], &info));
    ONNXTensorElementDataType elem_type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
    size_t elem_count = 0;
    CHECK(e->api->GetTensorElementType(info, &elem_type));
    CHECK(e->api->GetTensorShapeElementCount(info, &elem_count));
    if (elem_type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT || elem_count != 768) {
        if (error && capacity > 0) {
            snprintf(error, capacity, "Unexpected sentence_embedding tensor (type=%d count=%zu)",
                     (int)elem_type, elem_count);
        }
        goto done;
    }
    void *raw = NULL;
    CHECK(e->api->GetTensorMutableData(outputs[0], &raw));
    memcpy(output_768, raw, 768 * sizeof(float));
    ok = 1;
done:
    if (info) e->api->ReleaseTensorTypeAndShapeInfo(info);
    for (int i = 0; i < 6; i++) {
        if (inputs[i]) e->api->ReleaseValue(inputs[i]);
    }
    if (outputs[0]) e->api->ReleaseValue(outputs[0]);
    return ok;
    #undef CHECK
}

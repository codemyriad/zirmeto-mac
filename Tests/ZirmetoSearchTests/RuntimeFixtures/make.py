#!/usr/bin/env python3
"""Generate synthetic ONNX bridge fixtures using protobuf wire encoding (no dependencies)."""
from pathlib import Path
import struct


def varint(n):
    result = bytearray()
    while n > 127:
        result.append((n & 127) | 128)
        n >>= 7
    result.append(n)
    return bytes(result)


def integer(field, value):
    return varint(field << 3) + varint(value)


def blob(field, value):
    if isinstance(value, str):
        value = value.encode()
    return varint((field << 3) | 2) + varint(len(value)) + value


def value_info(name, dtype, dims):
    shape = b''.join(blob(1, integer(1, d) if isinstance(d, int) else blob(2, d)) for d in dims)
    tensor_type = integer(1, dtype) + blob(2, shape)
    return blob(1, name) + blob(2, blob(1, tensor_type))


def model(dimension):
    values = [1., -2., 3.] + [0.] * (dimension - 3)
    if dimension > 256:
        values[256] = 999.  # must not influence the 256d MRL quantizer
    tensor = integer(1, 1) + integer(1, dimension) + integer(2, 1) + blob(9, struct.pack('<' + 'f' * dimension, *values))
    attribute = blob(1, 'value') + blob(5, tensor) + integer(20, 4)  # TENSOR
    node = blob(2, 'sentence_embedding') + blob(4, 'Constant') + blob(5, attribute)
    graph = blob(1, node) + blob(2, 'synthetic-embedding')
    for name in ('input_ids', 'attention_mask'):
        graph += blob(11, value_info(name, 7, ['batch', 'tokens']))
    for name in ('image_features', 'video_features', 'audio_features'):
        graph += blob(11, value_info(name, 1, ['feature_tokens', 512]))
    graph += blob(12, value_info('sentence_embedding', 1, [1, dimension]))
    return integer(1, 9) + blob(2, 'Zirmeto synthetic test') + blob(7, graph) + blob(8, integer(2, 17))


if __name__ == '__main__':
    for dimension in (768, 256):
        Path(__file__).with_name(f'constant-{dimension}.onnx').write_bytes(model(dimension))

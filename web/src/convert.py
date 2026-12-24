"""Turns the TensorFlow Lite model into the compact file that modesty.zig reads.

    python convert.py ../../models/modesty_mobileone_s0_160_int8.tflite net.bin

Needs `pip install tflite numpy`. The model is one chain: a 3x3 convolution,
then pairs of depthwise 3x3 and pointwise 1x1 convolutions (all INT8, each
with ReLU), the mean over the picture, L2 normalisation, one float neuron and
a sigmoid. Anything else stops the conversion.
"""
import hashlib
import struct
import sys

import numpy as np
import tflite

SHA256 = "a24577edb523db589d6965ece8a342506f12cbca854c2a05c4b7a73ef91357c2"
data = open(sys.argv[1], "rb").read()
assert hashlib.sha256(data).hexdigest() == SHA256, "not the pinned model"
model = tflite.Model.GetRootAsModel(data, 0)
graph = model.Subgraphs(0)
OP = tflite.BuiltinOperator
DTYPE = {tflite.TensorType.INT8: np.int8, tflite.TensorType.INT32: np.int32, tflite.TensorType.FLOAT32: np.float32}


def code(op):
    # Read from the file: tflite's own BuiltinCode() answers 0 (ADD) for the
    # codes that have no deprecated twin, here QUANTIZE and DEQUANTIZE.
    t = model.OperatorCodes(op.OpcodeIndex())._tab
    return struct.unpack_from("<i", data, t.Pos + t.Offset(10))[0]


def const(i):
    t = graph.Tensors(i)
    raw = model.Buffers(t.Buffer()).DataAsNumpy()
    return np.frombuffer(raw.tobytes(), DTYPE[t.Type()]).reshape(t.ShapeAsNumpy() if t.ShapeLength() else ())


def quant(i):
    q = graph.Tensors(i).Quantization()
    return q.ScaleAsNumpy().astype(np.float64), q.ZeroPointAsNumpy()


ops = [graph.Operators(i) for i in range(graph.OperatorsLength())]
codes = [code(o) for o in ops]
assert codes[:7] == [OP.CAST, OP.SLICE, OP.MUL, OP.SUB, OP.MUL, OP.PAD, OP.QUANTIZE]
convs = [k for k, c in enumerate(codes) if c in (OP.CONV_2D, OP.DEPTHWISE_CONV_2D)]
# Between convolutions: nothing, or "to float, pad by one, back to INT8".
for a, b in zip(convs, convs[1:]):
    between = codes[a + 1:b]
    assert between in ([], [OP.DEQUANTIZE, OP.PAD, OP.QUANTIZE]), between
for k, c in enumerate(codes):
    if c == OP.PAD:
        assert const(ops[k].Inputs(1)).tolist() == [[0, 0], [1, 1], [1, 1], [0, 0]]
    if c == OP.QUANTIZE and k > 6:  # the scale does not change on the way
        before, after = quant(ops[k - 2].Inputs(0)), quant(ops[k].Outputs(0))
        assert before[0] == after[0] and before[1] == after[1]
tail = codes[convs[-1] + 1:]
assert tail == [OP.DEQUANTIZE, OP.SUM, OP.MUL, OP.RESHAPE, OP.GATHER_ND, OP.RESHAPE, OP.ABS, OP.MUL, OP.SUM,
                OP.SQRT, OP.RESHAPE, OP.MAXIMUM, OP.DIV, OP.FULLY_CONNECTED, OP.LOGISTIC, OP.RESHAPE], tail
gather = next(o for o, c in zip(ops, codes) if c == OP.GATHER_ND)
assert (const(gather.Inputs(1)).ravel() == np.arange(1024)).all()

out = bytearray()


def put(a):
    out.extend(a.tobytes())
    out.extend(b"\0" * (-len(out) % 16))


# One table per colour: the byte of a pixel to the INT8 input.
to_unit, mean, inv_std = const(ops[2].Inputs(1)), const(ops[3].Inputs(1)).ravel(), const(ops[4].Inputs(1)).ravel()
(s_in,), (z_in,) = quant(ops[6].Outputs(0))
v = (np.arange(256, dtype=np.float32)[None] * to_unit - mean[:, None]) * inv_std[:, None]
put(np.clip(np.rint(v / np.float32(s_in)) + z_in, -128, 127).astype(np.int8))

put(np.array([len(convs)], np.int32))
size = 160
for n, k in enumerate(convs):
    op, dw = ops[k], codes[k] == OP.DEPTHWISE_CONV_2D
    o = tflite.DepthwiseConv2DOptions() if dw else tflite.Conv2DOptions()
    o.Init(op.BuiltinOptions().Bytes, op.BuiltinOptions().Pos)
    assert o.FusedActivationFunction() == tflite.ActivationFunctionType.RELU and o.StrideH() == o.StrideW()
    w, bias = const(op.Inputs(1)).astype(np.int32), const(op.Inputs(2)).astype(np.int64)
    (s0,), (z0,) = quant(op.Inputs(0))
    sw, zw = quant(op.Inputs(1))
    (s1,), (z1,) = quant(op.Outputs(0))
    assert z1 == -128 and not zw.any()
    stride, kernel = o.StrideH(), w.shape[1]
    assert dw == (n % 2 == 1) and kernel == (3 if n == 0 or dw else 1)
    if kernel == 3:  # padded by one: before it, or by the convolution itself
        padded = codes[k - 1] == OP.QUANTIZE
        assert (o.Padding() == tflite.Padding.VALID) == padded and (padded or stride == 1)
    channels_in, channels_out = (w.shape[3], w.shape[3]) if dw else (w.shape[3], w.shape[0])
    assert channels_out % 8 == 0
    put(np.array([size, stride, channels_in, channels_out, z0], np.int32))
    size = size // stride
    put((s0 * sw / s1).astype(np.float32))
    if dw:
        assert z0 == -128
        w = w[0].reshape(9, channels_out)
        put((bias - z0 * w.sum(0)).astype(np.int32))
        # Taps 0+1, 2+3, 4+5, 6+7, 8+nothing, side by side for a dot product;
        # 8 channels at a time.
        w = np.vstack([w, np.zeros((1, channels_out), np.int32)]).reshape(5, 2, channels_out)
        put(w.reshape(5, 2, -1, 8).transpose(2, 0, 3, 1).astype(np.int8))
    else:
        w = w.reshape(channels_out, -1)
        put((bias - z0 * w.sum(1)).astype(np.int32))
        if w.shape[1] % 2:
            w = np.hstack([w, np.zeros((channels_out, 1), np.int32)])
        # Two inputs side by side for a dot product; 8 outputs at a time.
        put(w.reshape(-1, 8, w.shape[1] // 2, 2).transpose(0, 2, 1, 3).astype(np.int8))
fc = ops[codes.index(OP.FULLY_CONNECTED)]
put(const(fc.Inputs(1)).astype(np.float32))
put(const(fc.Inputs(2)).astype(np.float32))
open(sys.argv[2], "wb").write(out)
print(f"{len(convs)} convolutions, {len(out)} bytes")

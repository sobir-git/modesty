"""The two model files (TFLite, INT8) as the two files that modesty.zig runs.

    python convert.py ../../models front.bin back.bin

Needs `pip install tflite numpy`. Known are: convolutions (whole, pointwise
and depthwise; INT8, with or without ReLU), sums of two layers, doubling the
size of a layer, and at the end a mean over the picture with one neuron, or a
map. Anything else stops the conversion.
"""
import hashlib
import struct
import sys

import numpy as np
import tflite

FILES = {"modesty_mnv4_front_80_int8.tflite": "36764520394349ec50a102dbb4fbb1efc8796385b0413c3cfccf808cf6597230",
         "modesty_mnv4_back_160_int8.tflite": "4504ba263f4d1e35753204a728062b4b57f3cd7fe35a8abfc123feac2b396228"}
OP = tflite.BuiltinOperator
DTYPE = {tflite.TensorType.INT8: np.int8, tflite.TensorType.INT32: np.int32, tflite.TensorType.FLOAT32: np.float32}
CONV, DEPTHWISE, ADD, DOUBLE, SCORE, MAP = range(1, 7)  # as in modesty.zig


class Layer:
    """Values of one size (size x size x channels) with one scale."""

    def __init__(self, size, channels, scale, zero):
        self.size, self.channels, self.scale, self.zero = size, channels, scale, zero
        self.first = self.last = self.at = None


def read(path, sha, given):
    """One file: its colour tables and its steps. `given`: layers that come from the file before, by size."""
    data = open(path, "rb").read()
    assert hashlib.sha256(data).hexdigest() == sha, "not the pinned model"
    model = tflite.Model.GetRootAsModel(data, 0)
    graph = model.Subgraphs(0)

    def code(op):
        # Read from the file: tflite's own BuiltinCode() answers 0 (ADD) for the
        # codes that have no deprecated twin, here QUANTIZE and DEQUANTIZE.
        t = model.OperatorCodes(op.OpcodeIndex())._tab
        return struct.unpack_from("<i", data, t.Pos + t.Offset(10))[0] if t.Offset(10) else 0

    def shape(i):
        t = graph.Tensors(i)
        return [int(n) for n in t.ShapeAsNumpy()] if t.ShapeLength() else []

    def const(i):
        t = graph.Tensors(i)
        return np.frombuffer(model.Buffers(t.Buffer()).DataAsNumpy().tobytes(), DTYPE[t.Type()]).reshape(shape(i))

    def quant(i):
        q = graph.Tensors(i).Quantization()
        return q.ScaleAsNumpy().astype(np.float64), q.ZeroPointAsNumpy()

    def layer(i):
        (s,), (z,) = quant(i)
        _, h, w, c = shape(i)
        assert h == w
        return Layer(h, c, float(s), int(z))

    ops = [graph.Operators(i) for i in range(graph.OperatorsLength())]
    codes = [code(o) for o in ops]
    assert codes[:7] == [OP.CAST, OP.SLICE, OP.MUL, OP.SUB, OP.MUL, OP.PAD, OP.QUANTIZE], codes[:7]
    # One table per colour: the byte of a pixel to the INT8 input.
    to_unit, mean, inv_std = const(ops[2].Inputs(1)), const(ops[3].Inputs(1)).ravel(), const(ops[4].Inputs(1)).ravel()
    (s_in,), (z_in,) = quant(ops[6].Outputs(0))
    v = (np.arange(256, dtype=np.float32)[None] * to_unit - mean[:, None]) * inv_std[:, None]
    table = np.clip(np.rint(v / np.float32(s_in)) + z_in, -128, 127).astype(np.int8)
    picture = Layer(shape(0)[1], 3, float(s_in), int(z_in))

    layers, padded, floats = {ops[6].Outputs(0): picture}, {ops[6].Outputs(0)}, {}
    for i in graph.InputsAsNumpy():
        if shape(i)[-1] != 4:
            floats[int(i)] = given[tuple(shape(i)[1:])]
    steps, outputs = [], {}
    pads = set()  # float tensors with a border
    for op, c in list(zip(ops, codes))[7:]:
        a, out = op.Inputs(0), op.Outputs(0)
        if c == OP.DEQUANTIZE:
            floats[out] = layers[a]
        elif c == OP.PAD:
            by = const(op.Inputs(1)).tolist()
            assert by[0] == by[3] == [0, 0] and by[1] == by[2] and by[1][0] == by[1][1]
            floats[out] = floats[a]
            pads.add(out)
        elif c == OP.QUANTIZE:  # the scale does not change on the way
            (s,), (z,) = quant(out)
            assert abs(float(s) / floats[a].scale - 1) < 1e-6 and z == floats[a].zero
            layers[out] = floats[a]
            if a in pads:
                padded.add(out)
        elif c in (OP.CONV_2D, OP.DEPTHWISE_CONV_2D):
            dw = c == OP.DEPTHWISE_CONV_2D
            o = tflite.DepthwiseConv2DOptions() if dw else tflite.Conv2DOptions()
            o.Init(op.BuiltinOptions().Bytes, op.BuiltinOptions().Pos)
            w, bias = const(op.Inputs(1)).astype(np.int32), const(op.Inputs(2)).astype(np.int64)
            sw, zw = quant(op.Inputs(1))
            x, y = layers[a], layer(out)
            kernel, stride = w.shape[1], o.StrideH()
            assert w.shape[2] == kernel and o.StrideW() == stride and not zw.any()
            assert o.FusedActivationFunction() in (tflite.ActivationFunctionType.NONE, tflite.ActivationFunctionType.RELU)
            assert o.FusedActivationFunction() == tflite.ActivationFunctionType.NONE or y.zero == -128
            # The border is kernel // 2 on every side: before the convolution, or by "same".
            if kernel > 1:
                same = o.Padding() == tflite.Padding.SAME
                assert (a in padded) != same and (not same or stride == 1 or x.size % 2 == 1)
            assert y.size == (x.size - 1) // stride + 1
            scales = np.broadcast_to((x.scale * sw / y.scale).astype(np.float32), (y.channels,))
            n = y.channels + -y.channels % 8  # eight at a time, the rest is not read
            if dw:
                assert w.shape[3] == x.channels == y.channels == n and kernel in (3, 5)
                w = w[0].reshape(-1, n)
                bias = bias - x.zero * w.sum(0)
                # Taps 0+1, 2+3, ..., last+nothing, side by side for a dot product; 8 channels at a time.
                w = np.vstack([w, np.zeros((1, n), np.int32)]).reshape(-1, 2, n)
                w = w.reshape(len(w), 2, -1, 8).transpose(2, 0, 3, 1)
            else:
                assert w.shape[3] == x.channels and kernel in (1, 3)
                w = w.reshape(y.channels, -1)
                bias = bias - x.zero * w.sum(1)
                w = np.pad(w, ((0, n - y.channels), (0, -w.shape[1] % 4)))
                # Two inputs side by side for a dot product; 8 outputs at a time.
                w = w.reshape(-1, 8, w.shape[1] // 2, 2).transpose(0, 2, 1, 3)
            more = n - y.channels
            steps.append((DEPTHWISE if dw else CONV, [x], y, [kernel, stride],
                          [np.pad(scales, (0, more)), np.pad(bias, (0, more)).astype(np.int32), w.astype(np.int8)]))
            layers[out] = y
        elif c == OP.ADD:
            o = tflite.AddOptions()
            o.Init(op.BuiltinOptions().Bytes, op.BuiltinOptions().Pos)
            assert o.FusedActivationFunction() == tflite.ActivationFunctionType.NONE
            x1, x2, y = layers[a], layers[op.Inputs(1)], layer(out)
            assert (x1.size, x1.channels) == (x2.size, x2.channels) == (y.size, y.channels) and y.channels % 8 == 0
            steps.append((ADD, [x1, x2], y, [0, 0], [np.array([x1.scale / y.scale, x2.scale / y.scale], np.float32)]))
            layers[out] = y
        elif c == OP.RESIZE_BILINEAR:
            o = tflite.ResizeBilinearOptions()
            o.Init(op.BuiltinOptions().Bytes, op.BuiltinOptions().Pos)
            x, y = layers[a], layer(out)
            assert o.HalfPixelCenters() and not o.AlignCorners() and y.size == 2 * x.size and y.channels % 8 == 0
            assert (x.scale, x.zero) == (y.scale, y.zero)
            steps.append((DOUBLE, [x], y, [0, 0], []))
            layers[out] = y
        elif c == OP.TRANSPOSE:
            assert const(op.Inputs(1)).tolist() == [0, 3, 1, 2]
            floats[out] = floats[a]
        elif c == OP.MEAN:
            assert const(op.Inputs(1)).tolist() in ([2, 3], [-1, -2], [-2, -1])
            floats[out] = floats[a]
        elif c == OP.FULLY_CONNECTED:
            x = floats[a]
            part = x.scale / x.size ** 2
            steps.append((SCORE, [x], None, [0, 0],
                          [(const(op.Inputs(1)).ravel() * part).astype(np.float32), const(op.Inputs(2)).ravel()]))
            outputs[out] = "score"
        elif c == OP.LOGISTIC:
            if a in floats:
                x = floats[a]
                assert (x.size, x.channels) == (40, 1)
                steps.append((MAP, [x], None, [0, 0], [np.array([x.scale], np.float32)]))
                outputs[out] = "map"
            else:
                assert outputs[a] == "score"
        else:
            assert c == OP.RESHAPE, c
    return table, steps, floats


def place(both, kept):
    """Where each layer's values stand in memory: a place is used again when nobody reads it any more."""
    every = []
    for n, (_, xs, y, _, _) in enumerate(both):
        for x in xs:
            if x.first is not None:
                x.last = n
        if y is not None:
            y.first = y.last = n
            every.append(y)
    for x in kept:
        x.last = max(x.last, len(both))
    top = 0
    for y in sorted(every, key=lambda y: -y.size ** 2 * y.channels):
        need = y.size ** 2 * y.channels + 31 & ~15  # a little room: eight values are written at a time
        at = 0
        for z in sorted((z for z in every if z.at is not None), key=lambda z: z.at):
            if z.first <= y.last and y.first <= z.last and z.at < at + need and at < z.at + z.room:
                at = z.at + z.room
        y.at, y.room = at, need
        top = max(top, at + need)
    return top


def write(path, table, steps, memory):
    out = bytearray()

    def put(a):
        out.extend(a.tobytes())
        out.extend(b"\0" * (-len(out) % 16))

    put(table)
    put(np.array([len(steps), memory], np.int32))
    for kind, xs, y, more, parts in steps:
        a, b = xs[0], xs[-1]
        put(np.array([kind, -1 if a.first is None else a.at, b.at or 0, y.at if y else 0,
                      a.size, a.channels, y.size if y else 0, y.channels if y else 0,
                      *more, a.zero, b.zero, y.zero if y else 0], np.int32))
        for p in parts:
            put(p)
    open(path, "wb").write(out)
    print(f"{path}: {len(steps)} steps, {len(out)} bytes")


names = list(FILES)
front, front_steps, seen = read(f"{sys.argv[1]}/{names[0]}", FILES[names[0]], {})
# What the back goes on from: the front's float outputs.
back, back_steps, _ = read(f"{sys.argv[1]}/{names[1]}", FILES[names[1]], {(x.size, x.size, x.channels): x for x in seen.values()})
made = {id(s[2]) for s in front_steps}
kept = {id(x): x for s in back_steps for x in s[1] if id(x) in made}
assert len(kept) == 2
memory = place(front_steps + back_steps, kept.values())
write(sys.argv[2], front, front_steps, memory)
write(sys.argv[3], back, back_steps, memory)
print("memory for values:", memory)

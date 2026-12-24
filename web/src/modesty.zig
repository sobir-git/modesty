//! The modesty model in WebAssembly: only what this one network needs, so
//! that a page downloads the model and a few kilobytes of code instead of a
//! general runtime of several megabytes. Built twice by build.sh: with SIMD,
//! and without it for old browsers. convert.py describes the network.
const std = @import("std");
const builtin = @import("builtin");

const net align(16) = @embedFile("net.bin").*;
const side = 160;
const max_channels = 1024;

const I16x8 = @Vector(8, i16);
const I32x4 = @Vector(4, i32);
const F32x4 = @Vector(4, f32);
const simd = std.Target.wasm.featureSetHas(builtin.cpu.features, .simd128);

extern fn @"llvm.wasm.dot"(I16x8, I16x8) I32x4;

/// a0*b0+a1*b1, a2*b2+a3*b3, ...
inline fn dot(a: I16x8, b: I16x8) I32x4 {
    if (simd) return @"llvm.wasm.dot"(a, b);
    var r: [4]i32 = undefined;
    inline for (0..4) |i| r[i] = @as(i32, a[2 * i]) * b[2 * i] + @as(i32, a[2 * i + 1]) * b[2 * i + 1];
    return r;
}

/// The picture to check, straight RGBA; pixels() makes room for it.
var source: [*]u8 = undefined;
var source_room: usize = 0;

/// Two layers' values; each layer reads one and writes the other. The largest
/// are 80x80x48, with a border of one when a 3x3 convolution reads them.
var values: [2][82 * 82 * 48]i8 align(16) = undefined;

/// Room for a picture of w x h pixels, or 0 when it is too large.
export fn pixels(w: u32, h: u32) usize {
    if (w == 0 or h == 0 or w > max_side or h > max_side) return 0;
    const need = @as(usize, w) * h * 4;
    if (need > source_room) {
        const pages = (need + 65535) / 65536;
        const old = @wasmMemoryGrow(0, pages);
        if (old < 0) return 0;
        source = @ptrFromInt(@as(usize, @intCast(old)) * 65536);
        source_room = pages * 65536;
    }
    return @intFromPtr(source);
}

/// Which old pixels make up one new pixel, and how much of each.
const Mix = struct { first: usize, count: usize, part: [*]const f32 };

/// The parts of the picture's columns or rows. A picture may be 60 times
/// larger than 160 pixels.
const max_side = 60 * side;
var parts: [2][max_side + 2 * side]f32 = undefined;
var mixes: [2][side]Mix = undefined;

/// Each new pixel is the mean of the area it covers. Of the usual filters
/// this comes closest to Flutter's own decoder, whose pixels the model was
/// trained on.
fn plan(comptime axis: usize, n: usize) void {
    const scale = @as(f64, @floatFromInt(n)) / side;
    var used: usize = 0;
    for (0..side) |i| {
        const low = @as(f64, @floatFromInt(i)) * scale;
        const high = low + scale;
        const first: usize = @min(@as(usize, @intFromFloat(low)), n - 1);
        const end: usize = @min(@max(@as(usize, @intFromFloat(@ceil(high - 1e-9))), first + 1), n);
        for (first..end) |k| {
            const at: f64 = @floatFromInt(k);
            parts[axis][used + k - first] = @floatCast((@min(at + 1, high) - @max(at, low)) / scale);
        }
        mixes[axis][i] = .{ .first = first, .count = end - first, .part = parts[axis][used..].ptr };
        used += end - first;
    }
}

var small: [side * side * 3]u8 = undefined;
var sums: [side][side]F32x4 = undefined;

/// Brings the picture in pixels() to 160x160, here and not in the browser,
/// because browsers scale differently.
fn shrink(w: usize, h: usize) void {
    plan(0, w);
    plan(1, h);
    for (&sums) |*row| @memset(row, @splat(0));
    var line: [side]F32x4 = undefined;
    var from: usize = 0; // the first new row that still needs old rows
    for (0..h) |y| {
        const row = source + y * w * 4;
        for (&line, mixes[0]) |*to, m| {
            var v: F32x4 = @splat(0);
            for (m.first.., m.part[0..m.count]) |x, part| {
                v += @as(F32x4, @floatFromInt(@as(@Vector(4, u8), row[x * 4 ..][0..4].*))) * @as(F32x4, @splat(part));
            }
            to.* = v;
        }
        while (from < side and mixes[1][from].first + mixes[1][from].count <= y) from += 1;
        for (from..side) |i| {
            const m = mixes[1][i];
            if (m.first > y) break;
            const part: F32x4 = @splat(m.part[y - m.first]);
            for (&sums[i], line) |*to, v| to.* += v * part;
        }
    }
    for (0..side) |y| for (0..side) |x| {
        inline for (0..3) |c| small[(y * side + x) * 3 + c] = @intFromFloat(@min(@max(sums[y][x][c] + 0.5, 0), 255));
    };
}

/// Reads net.bin from front to back.
const Reader = struct {
    at: usize = 0,

    fn take(r: *Reader, T: type, n: usize) [*]const T {
        const p: [*]const T = @ptrCast(@alignCast(&net[r.at]));
        r.at = std.mem.alignForward(usize, r.at + n * @sizeOf(T), 16);
        return p;
    }
};

const Scale = struct { mul: [*]const f32, bias: [*]const i32 };

/// Four sums to INT8 values (as 32-bit numbers): scaled, rounded to the
/// nearest (a half to the even one), ReLU at -128.
inline fn squeeze(acc: I32x4, mul: [*]const f32) I32x4 {
    const magic: F32x4 = @splat(12582912.0); // 1.5 * 2^23: the sum's low bits are the rounded number
    const v = @as(F32x4, @floatFromInt(acc)) * @as(F32x4, mul[0..4].*);
    const c = @min(@max(v, @as(F32x4, @splat(0))), @as(F32x4, @splat(255)));
    return @as(I32x4, @bitCast(c + magic)) - @as(I32x4, @bitCast(magic)) - @as(I32x4, @splat(128));
}

inline fn store8(lo: I32x4, hi: I32x4, to: [*]i8) void {
    const all: [8]i32 = @bitCast(std.simd.join(lo, hi));
    const v: @Vector(8, i32) = all;
    to[0..8].* = @as(@Vector(8, i8), @truncate(v));
}

/// The inputs of the places being worked on, widened to 16 bits.
var wide: [3][max_channels / 2]i32 align(16) = undefined;

/// Every output from every input, for `places` places side by side in the
/// picture (together they share the reading of the weights).
fn dense(comptime places: usize, in: [*]const i8, inputs: usize, outputs: usize, s: Scale, weights: [*]const i8, to: [*]i8) void {
    const pairs = (inputs + 1) / 2;
    inline for (0..places) |p| {
        const wider: [*]i16 = @ptrCast(&wide[p]);
        var i: usize = 0;
        while (i < 2 * pairs) : (i += 4) wider[i..][0..4].* = @as(@Vector(4, i8), (in + p * inputs + i)[0..4].*);
    }
    var w = weights;
    var o: usize = 0;
    while (o < outputs) : (o += 8) {
        var lo: [places]I32x4 = @splat(s.bias[o..][0..4].*);
        var hi: [places]I32x4 = @splat(s.bias[o + 4 ..][0..4].*);
        for (0..pairs) |i| {
            const w0: I16x8 = @as(@Vector(8, i8), w[0..8].*);
            const w1: I16x8 = @as(@Vector(8, i8), w[8..16].*);
            inline for (0..places) |p| {
                const x: I16x8 = @bitCast(@as(I32x4, @splat(wide[p][i])));
                lo[p] += dot(x, w0);
                hi[p] += dot(x, w1);
            }
            w += 16;
        }
        inline for (0..places) |p| {
            store8(squeeze(lo[p], s.mul + o), squeeze(hi[p], s.mul + o + 4), to + p * outputs + o);
        }
    }
}

/// One place of a depthwise 3x3 convolution; `at` is its top left corner.
inline fn depthwise(at: [*]const i8, line: usize, channels: usize, s: Scale, weights: [*]const i8, to: [*]i8) void {
    var w = weights;
    var c: usize = 0;
    while (c < channels) : (c += 8) {
        var lo: I32x4 = s.bias[c..][0..4].*;
        var hi: I32x4 = s.bias[c + 4 ..][0..4].*;
        inline for (0..5) |p| {
            const a: I16x8 = @as(@Vector(8, i8), (at + tap(2 * p, line, channels) + c)[0..8].*);
            const b: I16x8 = if (p == 4) @splat(0) else @as(@Vector(8, i8), (at + tap(2 * p + 1, line, channels) + c)[0..8].*);
            lo += dot(@shuffle(i16, a, b, [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 }), @as(@Vector(8, i8), w[0..8].*));
            hi += dot(@shuffle(i16, a, b, [8]i32{ 4, -5, 5, -6, 6, -7, 7, -8 }), @as(@Vector(8, i8), w[8..16].*));
            w += 16;
        }
        store8(squeeze(lo, s.mul + c), squeeze(hi, s.mul + c + 4), to + c);
    }
}

inline fn tap(comptime n: usize, line: usize, channels: usize) usize {
    return (n / 3) * line + (n % 3) * channels;
}

/// The score of the picture in pixels(), 0 to 1; higher is more revealing.
export fn score(w: u32, h: u32) f32 {
    shrink(w, h);
    return run();
}

/// For tests: room for a picture that is 160x160 already, and its score.
export fn scoreExact() f32 {
    for (0..side * side) |i| {
        inline for (0..3) |c| small[i * 3 + c] = source[i * 4 + c];
    }
    return run();
}

fn run() f32 {
    @setFloatMode(.strict);
    var r = Reader{};
    const table = r.take(i8, 3 * 256);
    const layers: usize = @intCast(r.take(i32, 1)[0]);
    var from: usize = 0; // which of `values` holds the last result
    for (0..layers) |n| {
        const head = r.take(i32, 5);
        const size: usize = @intCast(head[0]);
        const stride: usize = @intCast(head[1]);
        const inputs: usize = @intCast(head[2]);
        const outputs: usize = @intCast(head[3]);
        const s = Scale{ .mul = r.take(f32, outputs), .bias = r.take(i32, outputs) };
        const to_border: usize = if (n % 2 == 0 and n + 1 < layers) 1 else 0; // a depthwise one reads it next
        const out_size = size / stride;
        const line = (out_size + 2 * to_border) * outputs;
        const out: [*]i8 = &values[1 - from];
        const start = out + to_border * line + to_border * outputs;
        if (to_border == 1) @memset(out[0 .. line * (out_size + 2)], -128);
        if (n == 0) {
            const weights = r.take(i8, 28 * outputs);
            const zero: i8 = @intCast(head[4]);
            var patch: [28]i8 = undefined;
            patch[27] = 0;
            for (0..out_size) |y| for (0..out_size) |x| {
                for (0..3) |ky| for (0..3) |kx| {
                    const py = y * 2 + ky;
                    const px = x * 2 + kx;
                    const inside = py > 0 and px > 0 and py <= side and px <= side;
                    inline for (0..3) |c| {
                        patch[(ky * 3 + kx) * 3 + c] = if (inside)
                            table[c * 256 + @as(usize, small[((py - 1) * side + px - 1) * 3 + c])]
                        else
                            zero;
                    }
                };
                dense(1, &patch, 28, outputs, s, weights, start + y * line + x * outputs);
            };
        } else if (n % 2 == 1) {
            const weights = r.take(i8, 10 * outputs);
            const in: [*]const i8 = &values[from];
            const in_line = (size + 2) * inputs;
            for (0..out_size) |y| for (0..out_size) |x| {
                depthwise(in + y * stride * in_line + x * stride * inputs, in_line, outputs, s, weights, start + y * line + x * outputs);
            };
        } else {
            const weights = r.take(i8, inputs * outputs);
            const in: [*]const i8 = &values[from];
            for (0..out_size) |y| {
                var x: usize = 0;
                while (x < out_size) {
                    const at = in + (y * out_size + x) * inputs;
                    const to = start + y * line + x * outputs;
                    if (x + 3 <= out_size) {
                        dense(3, at, inputs, outputs, s, weights, to);
                        x += 3;
                    } else {
                        dense(1, at, inputs, outputs, s, weights, to);
                        x += 1;
                    }
                }
            }
        }
        from = 1 - from;
    }
    // The mean of each channel, as a direction (length 1): the scale and the
    // number of places cancel out.
    var sum: [max_channels]f32 = @splat(0);
    const last = values[from][0 .. 25 * max_channels];
    for (last, 0..) |v, i| sum[i % max_channels] += @floatFromInt(@as(i32, v) + 128);
    var length: f32 = 0;
    for (sum) |v| length += v * v;
    length = @max(@sqrt(length), 1e-6);
    const weights = r.take(f32, max_channels);
    var x: f32 = r.take(f32, 1)[0];
    for (sum, weights[0..max_channels]) |v, k| x += v / length * k;
    return 1 / (1 + @exp(-x));
}

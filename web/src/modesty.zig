//! The modesty model in WebAssembly: only what this one network needs, so
//! that a page downloads the model and a few kilobytes of code instead of a
//! general runtime of several megabytes. Built twice by build.sh: with SIMD,
//! and without it for old browsers. convert.py makes the two files it runs.
//!
//! The front is inside: look() gives its answer, which ends it for most
//! pictures. The back is a file of its own: back() makes room for it, and
//! more() looks at the same picture again with it.
const std = @import("std");
const builtin = @import("builtin");

const front align(16) = @embedFile("front.bin").*;
const side = 160;
const half = side / 2;
const grid = 40; // the map of parts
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

/// The layers' values, each at the place that convert.py gave it.
var values: [1 << 19]i8 align(16) = undefined;
/// One layer with a border, for a convolution that reads neighbours. The
/// largest are 82x82x32 and 24x24x192.
var bordered: [1 << 18]i8 align(16) = undefined;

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

/// The picture that the front sees, half as large: the weights 1, 3, 3, 1 on
/// each axis, without what lies beyond the edge; a half goes to the even
/// number. The same numbers as in training.
fn halve() void {
    const weight = [4]u32{ 1, 3, 3, 1 };
    for (0..half) |y| for (0..half) |x| {
        var sum: [3]u32 = @splat(0);
        for (weight, 0..) |wy, j| {
            const fy = 2 * y + j;
            if (fy < 1 or fy > side) continue;
            for (weight, 0..) |wx, i| {
                const fx = 2 * x + i;
                if (fx < 1 or fx > side) continue;
                inline for (0..3) |c| sum[c] += wy * wx * small[((fy - 1) * side + fx - 1) * 3 + c];
            }
        }
        const all = edge(y) * edge(x);
        inline for (0..3) |c| {
            const down = sum[c] / all;
            const rest = 2 * (sum[c] - down * all);
            smaller[(y * half + x) * 3 + c] = @intCast(if (rest > all or (rest == all and down % 2 == 1)) down + 1 else down);
        }
    };
}

fn edge(i: usize) u32 {
    return if (i == 0 or i == half - 1) 7 else 8;
}

var smaller: [half * half * 3]u8 = undefined;

/// Reads a file from front to back.
const Reader = struct {
    from: [*]align(16) const u8,
    at: usize = 0,

    fn take(r: *Reader, T: type, n: usize) [*]const T {
        const p: [*]const T = @ptrCast(@alignCast(r.from + r.at));
        r.at = std.mem.alignForward(usize, r.at + n * @sizeOf(T), 16);
        return p;
    }
};

/// How eight sums become eight values: times `mul`, plus `zero`.
const Scale = struct { mul: [*]const f32, bias: [*]const i32, zero: i32 };

/// Four numbers to INT8 values (as 32-bit numbers): rounded to the nearest (a
/// half to the even one), and kept within -128 to 127. Where the zero is -128
/// that is a ReLU too.
inline fn squeeze(v: F32x4, zero: i32) I32x4 {
    const magic: F32x4 = @splat(12582912.0); // 1.5 * 2^23: the sum's low bits are the rounded number
    const low: F32x4 = @splat(@floatFromInt(-128 - zero));
    const high: F32x4 = @splat(@floatFromInt(127 - zero));
    return @as(I32x4, @bitCast(@min(@max(v, low), high) + magic)) - @as(I32x4, @bitCast(magic)) + @as(I32x4, @splat(zero));
}

inline fn scaled(acc: I32x4, s: Scale, o: usize) I32x4 {
    return squeeze(@as(F32x4, @floatFromInt(acc)) * @as(F32x4, s.mul[o..][0..4].*), s.zero);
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
    const pairs = (inputs + 3) / 4 * 2;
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
        // In this order: a layer with one output writes over its seven empty ones.
        inline for (0..places) |p| store8(scaled(lo[p], s, o), scaled(hi[p], s, o + 4), to + p * outputs + o);
    }
}

/// One place of a depthwise convolution; `at` is its top left corner.
inline fn depthwise(comptime kernel: usize, at: [*]const i8, line: usize, channels: usize, s: Scale, weights: [*]const i8, to: [*]i8) void {
    const taps = kernel * kernel;
    var w = weights;
    var c: usize = 0;
    while (c < channels) : (c += 8) {
        var lo: I32x4 = s.bias[c..][0..4].*;
        var hi: I32x4 = s.bias[c + 4 ..][0..4].*;
        inline for (0..(taps + 1) / 2) |p| {
            const a: I16x8 = @as(@Vector(8, i8), (at + tap(kernel, 2 * p, line, channels) + c)[0..8].*);
            const b: I16x8 = if (2 * p + 1 == taps) @splat(0) else @as(@Vector(8, i8), (at + tap(kernel, 2 * p + 1, line, channels) + c)[0..8].*);
            lo += dot(@shuffle(i16, a, b, [8]i32{ 0, -1, 1, -2, 2, -3, 3, -4 }), @as(@Vector(8, i8), w[0..8].*));
            hi += dot(@shuffle(i16, a, b, [8]i32{ 4, -5, 5, -6, 6, -7, 7, -8 }), @as(@Vector(8, i8), w[8..16].*));
            w += 16;
        }
        store8(scaled(lo, s, c), scaled(hi, s, c + 4), to + c);
    }
}

inline fn tap(comptime kernel: usize, comptime n: usize, line: usize, channels: usize) usize {
    return (n / kernel) * line + (n % kernel) * channels;
}

/// Room for the back's file of n bytes, or 0.
export fn back(n: usize) usize {
    const old = @wasmMemoryGrow(0, (n + 65535) / 65536);
    if (old < 0) return 0;
    behind = @ptrFromInt(@as(usize, @intCast(old)) * 65536);
    return @intFromPtr(behind.?);
}
var behind: ?[*]align(16) const u8 = null;

/// The front's score of the picture in pixels(), 0 to 1; higher is more revealing.
export fn look(w: u32, h: u32) f32 {
    shrink(w, h);
    halve();
    return run(&front, &smaller);
}

/// The back's score of the picture that look() saw last, and its map().
export fn more() f32 {
    return run(behind orelse return -1, &small);
}

/// 40 x 40 numbers from 0 to 1, row by row: the parts to obscure.
export fn map() [*]const f32 {
    return &parted;
}
var parted: [grid * grid]f32 = undefined;

/// For tests: look() at a picture in pixels() that is 160x160 already.
export fn lookExact() f32 {
    for (0..side * side) |i| {
        inline for (0..3) |c| small[i * 3 + c] = source[i * 4 + c];
    }
    halve();
    return run(&front, &smaller);
}

const Kind = enum(i32) { conv = 1, depthwise, add, double, score, map };

fn run(net: [*]align(16) const u8, picture: [*]const u8) f32 {
    @setFloatMode(.strict);
    var r = Reader{ .from = net };
    const table = r.take(i8, 3 * 256);
    const head = r.take(i32, 2);
    if (head[1] > values.len) return -1;
    var answer: f32 = -1;
    for (0..@intCast(head[0])) |_| {
        const d = r.take(i32, 13);
        const n = struct {
            fn of(v: i32) usize {
                return @intCast(v);
            }
        }.of;
        const size = n(d[4]);
        const inputs = n(d[5]);
        const out_size = n(d[6]);
        const outputs = n(d[7]);
        const out: [*]i8 = values[n(d[3])..].ptr;
        const in: [*]const i8 = if (d[1] < 0) undefined else values[n(d[1])..].ptr;
        switch (@as(Kind, @enumFromInt(d[0]))) {
            .conv, .depthwise => |kind| {
                const kernel = n(d[8]);
                const stride = n(d[9]);
                const filled = std.mem.alignForward(usize, outputs, 8);
                const s = Scale{ .mul = r.take(f32, filled), .bias = r.take(i32, filled), .zero = d[12] };
                if (kernel == 1) {
                    const weights = r.take(i8, std.mem.alignForward(usize, inputs, 4) * filled);
                    const places = size * size;
                    var p: usize = 0;
                    while (p + 3 <= places) : (p += 3) dense(3, in + p * inputs, inputs, outputs, s, weights, out + p * outputs);
                    while (p < places) : (p += 1) dense(1, in + p * inputs, inputs, outputs, s, weights, out + p * outputs);
                    continue;
                }
                // With a border of zeros around the layer.
                const border = kernel / 2;
                const line = (size + 2 * border) * inputs;
                @memset(bordered[0 .. line * (size + 2 * border)], @intCast(d[10]));
                for (0..size) |y| {
                    const to = bordered[(y + border) * line + border * inputs ..][0 .. size * inputs];
                    if (d[1] < 0) {
                        for (0..size) |x| inline for (0..3) |c| {
                            to[x * 3 + c] = table[c * 256 + @as(usize, picture[(y * size + x) * 3 + c])];
                        };
                    } else @memcpy(to, in[y * size * inputs ..]);
                }
                if (kind == .depthwise) {
                    const weights = r.take(i8, (kernel * kernel + 1) * outputs);
                    for (0..out_size) |y| for (0..out_size) |x| {
                        const at = @as([*]const i8, &bordered) + y * stride * line + x * stride * inputs;
                        const to = out + (y * out_size + x) * outputs;
                        if (kernel == 3) depthwise(3, at, line, outputs, s, weights, to) else depthwise(5, at, line, outputs, s, weights, to);
                    };
                } else {
                    const taps = 9 * inputs;
                    const weights = r.take(i8, std.mem.alignForward(usize, taps, 4) * filled);
                    var patch: [9 * 32]i8 = @splat(0);
                    for (0..out_size) |y| for (0..out_size) |x| {
                        for (0..3) |k| @memcpy(patch[k * 3 * inputs ..][0 .. 3 * inputs], bordered[(y * stride + k) * line + x * stride * inputs ..]);
                        dense(1, &patch, taps, outputs, s, weights, out + (y * out_size + x) * outputs);
                    };
                }
            },
            .add => {
                const mul = r.take(f32, 2);
                const other: [*]const i8 = values[n(d[2])..].ptr;
                const za: I32x4 = @splat(d[10]);
                const zb: I32x4 = @splat(d[11]);
                const ma: F32x4 = @splat(mul[0]);
                const mb: F32x4 = @splat(mul[1]);
                var i: usize = 0;
                while (i < size * size * inputs) : (i += 8) {
                    var sum: [2]I32x4 = undefined;
                    inline for (0..2) |k| {
                        const a = @as(I32x4, @as(@Vector(4, i8), in[i + 4 * k ..][0..4].*)) - za;
                        const b = @as(I32x4, @as(@Vector(4, i8), other[i + 4 * k ..][0..4].*)) - zb;
                        sum[k] = squeeze(@as(F32x4, @floatFromInt(a)) * ma + @as(F32x4, @floatFromInt(b)) * mb, d[12]);
                    }
                    store8(sum[0], sum[1], out + i);
                }
            },
            .double => {
                // Each new point is 9, 3, 3 and 1 sixteenths of the four old ones around it.
                for (0..out_size) |y| for (0..out_size) |x| {
                    const y1 = y / 2;
                    const x1 = x / 2;
                    const y2 = if (y % 2 == 1) @min(y1 + 1, size - 1) else y1 -| 1;
                    const x2 = if (x % 2 == 1) @min(x1 + 1, size - 1) else x1 -| 1;
                    var c: usize = 0;
                    while (c < inputs) : (c += 8) {
                        const a: I16x8 = @as(@Vector(8, i8), in[(y1 * size + x1) * inputs + c ..][0..8].*);
                        const b: I16x8 = @as(@Vector(8, i8), in[(y1 * size + x2) * inputs + c ..][0..8].*);
                        const e: I16x8 = @as(@Vector(8, i8), in[(y2 * size + x1) * inputs + c ..][0..8].*);
                        const f: I16x8 = @as(@Vector(8, i8), in[(y2 * size + x2) * inputs + c ..][0..8].*);
                        const sum = a * @as(I16x8, @splat(9)) + (b + e) * @as(I16x8, @splat(3)) + f + @as(I16x8, @splat(8));
                        out[(y * out_size + x) * inputs + c ..][0..8].* = @as(@Vector(8, i8), @truncate(sum >> @splat(4)));
                    }
                };
            },
            .score => {
                const weights = r.take(f32, inputs);
                var sum: [max_channels]i32 = @splat(0);
                for (in[0 .. size * size * inputs], 0..) |v, i| sum[i % inputs] += @as(i32, v) - d[10];
                var x: f32 = r.take(f32, 1)[0];
                for (sum[0..inputs], weights[0..inputs]) |v, k| x += @as(f32, @floatFromInt(v)) * k;
                answer = chance(x);
            },
            .map => {
                const scale = r.take(f32, 1)[0];
                for (&parted, in[0..parted.len]) |*to, v| to.* = chance(@as(f32, @floatFromInt(@as(i32, v) - d[10])) * scale);
            },
        }
    }
    return answer;
}

fn chance(x: f32) f32 {
    return 1 / (1 + @exp(-x));
}

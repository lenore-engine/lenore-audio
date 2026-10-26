const std = @import("std");

pub const Kind = enum { low_pass, high_pass, band_pass, notch, peaking, low_shelf, high_shelf };
pub const Error = error{ InvalidSampleRate, InvalidFrequency, InvalidQ, InvalidGain, Unrepresentable };

// RBJ, W3C Audio EQ Cookbook (2021), section 2, all seven named sections:
// https://www.w3.org/TR/audio-eq-cookbook/#formulae
// Shelves use the Q parameterization of alpha, rather than shelf slope S.
pub const Coefficients = struct {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,

    pub fn init(kind: Kind, sample_rate: f64, frequency: f64, q: f64, gain_db: f64) Error!Coefficients {
        if (!(sample_rate > 0) or !std.math.isFinite(sample_rate)) return error.InvalidSampleRate;
        if (!(frequency > 0 and frequency < sample_rate / 2)) return error.InvalidFrequency;
        if (!(q > 0) or !std.math.isFinite(q)) return error.InvalidQ;
        if (!std.math.isFinite(gain_db)) return error.InvalidGain;
        const w = std.math.tau * (frequency / sample_rate);
        const c = @cos(w);
        const alpha = @sin(w) / (2 * q);
        const a = std.math.pow(f64, 10, gain_db / 40);
        const t = 2 * @sqrt(a) * alpha;
        // Order: b0, b1, b2, a0, a1, a2. Normalize only after f64 design.
        const raw: [6]f64 = switch (kind) {
            .low_pass => .{ (1 - c) / 2, 1 - c, (1 - c) / 2, 1 + alpha, -2 * c, 1 - alpha },
            .high_pass => .{ (1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha },
            .band_pass => .{ alpha, 0, -alpha, 1 + alpha, -2 * c, 1 - alpha },
            .notch => .{ 1, -2 * c, 1, 1 + alpha, -2 * c, 1 - alpha },
            .peaking => .{ 1 + alpha * a, -2 * c, 1 - alpha * a, 1 + alpha / a, -2 * c, 1 - alpha / a },
            .low_shelf => .{
                a * ((a + 1) - (a - 1) * c + t), 2 * a * ((a - 1) - (a + 1) * c),
                a * ((a + 1) - (a - 1) * c - t), (a + 1) + (a - 1) * c + t,
                -2 * ((a - 1) + (a + 1) * c),    (a + 1) + (a - 1) * c - t,
            },
            .high_shelf => .{
                a * ((a + 1) + (a - 1) * c + t), -2 * a * ((a - 1) + (a + 1) * c),
                a * ((a + 1) + (a - 1) * c - t), (a + 1) - (a - 1) * c + t,
                2 * ((a - 1) - (a + 1) * c),     (a + 1) - (a - 1) * c - t,
            },
        };
        var normalized: [5]f32 = undefined;
        for (&normalized, [_]usize{ 0, 1, 2, 4, 5 }) |*v, i| {
            v.* = @floatCast(raw[i] / raw[3]);
            if (!std.math.isFinite(v.*)) return error.Unrepresentable;
        }
        const result: Coefficients = .{ .b0 = normalized[0], .b1 = normalized[1], .b2 = normalized[2], .a1 = normalized[3], .a2 = normalized[4] };
        // Strict second-order Jury conditions for z²+a1*z+a2. Rounding at
        // extreme frequency/Q can put a pole on the unit circle; reject it.
        const a1: f64 = result.a1;
        const a2: f64 = result.a2;
        if (!(@abs(a2) < 1 and 1 + a1 + a2 > 0 and 1 - a1 + a2 > 0)) return error.Unrepresentable;
        return result;
    }
};

// Caller owns one State per plane; coefficients may be shared. TDF-II needs
// two delays rather than DF-I's four. Strict arithmetic keeps block boundaries
// and compiler contraction from changing the recurrence.
pub const State = struct {
    z1: f32 = 0,
    z2: f32 = 0,

    pub fn process(self: *State, coefficients: Coefficients, plane: []f32) void {
        @setFloatMode(.strict);
        for (plane) |*x| {
            const y = coefficients.b0 * x.* + self.z1;
            self.z1 = coefficients.b1 * x.* - coefficients.a1 * y + self.z2;
            self.z2 = coefficients.b2 * x.* - coefficients.a2 * y;
            x.* = y;
        }
    }
};

// Independent analog prototypes from Cookbook section 2, with its BLT
// substitution s = i*tan(w/2)/tan(w0/2), test the design and recurrence together.
fn analytic(kind: Kind, frequency: f64) f64 {
    const x = @tan(std.math.pi * frequency / 48000) / @tan(std.math.pi * 3000.0 / 48000.0);
    const a = std.math.pow(f64, 10, 9.0 / 40.0);
    const q = 0.7071067811865476;
    const r = 1 - x * x;
    const d = r * r + x * x / (q * q);
    return switch (kind) {
        .low_pass => 1 / @sqrt(d),
        .high_pass => x * x / @sqrt(d),
        .band_pass => x / q / @sqrt(d),
        .notch => @abs(r) / @sqrt(d),
        .peaking => @sqrt((r * r + x * x * a * a / (q * q)) / (r * r + x * x / (a * a * q * q))),
        .low_shelf => a * @sqrt(((a - x * x) * (a - x * x) + a * x * x / (q * q)) / ((1 - a * x * x) * (1 - a * x * x) + a * x * x / (q * q))),
        .high_shelf => a * @sqrt(((1 - a * x * x) * (1 - a * x * x) + a * x * x / (q * q)) / ((a - x * x) * (a - x * x) + a * x * x / (q * q))),
    };
}

test "all Cookbook responses measured at DC, corner, low and Nyquist-near" {
    for (std.enums.values(Kind)) |kind| {
        const coefficients = try Coefficients.init(kind, 48000, 3000, 0.7071067811865476, 9);
        for ([_]f64{ 0, 1000, 3000, 23000 }) |frequency| {
            var state: State = .{};
            var energy: f64 = 0;
            // Discard one second, measure one second of integer-period signal.
            for (0..96000) |i| {
                var sample = [_]f32{if (frequency == 0) 1 else @floatCast(@sin(std.math.tau * frequency * @as(f64, @floatFromInt(i)) / 48000))};
                state.process(coefficients, &sample);
                if (i >= 48000) energy += @as(f64, sample[0]) * sample[0];
            }
            const measured = @sqrt(energy / 48000 * @as(f64, if (frequency == 0) 1 else 2));
            try std.testing.expectApproxEqAbs(analytic(kind, frequency), measured, 0.00003);
        }
    }
}

test "resonant filter remains finite and block splitting is bit identical" {
    const coefficients = try Coefficients.init(.low_pass, 48000, 3000, 100, 0);
    var whole: [10001]f32 = @splat(0);
    whole[0] = 1;
    var split = whole;
    var a: State = .{};
    var b: State = .{};
    a.process(coefficients, &whole);
    b.process(coefficients, split[0..13]);
    b.process(coefficients, split[13..997]);
    b.process(coefficients, split[997..]);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&whole), std.mem.sliceAsBytes(&split));
    for (whole) |x| try std.testing.expect(std.math.isFinite(x) and @abs(x) < 1);
}

test "filter rejects invalid and unrepresentable parameters" {
    try std.testing.expectError(error.InvalidSampleRate, Coefficients.init(.low_pass, 0, 1, 1, 0));
    for ([_]f64{ 0, -1, 24000, std.math.nan(f64) }) |f|
        try std.testing.expectError(error.InvalidFrequency, Coefficients.init(.low_pass, 48000, f, 1, 0));
    try std.testing.expectError(error.InvalidQ, Coefficients.init(.low_pass, 48000, 1000, 0, 0));
    try std.testing.expectError(error.InvalidGain, Coefficients.init(.peaking, 48000, 1000, 1, std.math.inf(f64)));
    try std.testing.expectError(error.Unrepresentable, Coefficients.init(.peaking, 48000, 1000, 1, 1e300));
    try std.testing.expectError(error.Unrepresentable, Coefficients.init(.low_pass, 48000, 1e-100, 1, 0));
}

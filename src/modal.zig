const std = @import("std");

// 20*log10(amplitude/full_scale) = -120 dB, so amplitude = 10^-6.
pub const silence_floor: f32 = 0.000001;
pub const Error = error{ InvalidSampleRate, InvalidIndex, InvalidFrequency, InvalidDecay, InvalidGain, InvalidExcitation, UnconfiguredMode, Unrepresentable, OutOfMemory };
// One check per ~1.3 ms at 48 kHz bounds extra work on silent modes to
// less than one interval. Absolute positions preserve block splitting.
const retirement_interval = 64;
// DECIDE: lanes from suggestVectorLength, or fixed at 8.
// suggestVectorLength reads the target CPU: 16 f32 lanes on AVX-512 targets
// that do not prefer narrower vectors, 8 on AVX2.
// The lane count sets the summation order, so exact render bits differ
// between such builds. Fixed lanes would make offline renders bit-identical
// across x86_64 hosts.
// Three ReleaseFast runs at 128 modes on a Ryzen 7 8845HS (Zen 4) gave
// 17-28 ns per sample at 16 lanes and 21-29 ns at 8 (AVX2 target build).
// The ranges overlap, which is too little to call the cost zero.
// Closes with ReleaseFast render time of the bank at both lane counts on
// the Zen 4 host, over more runs and several mode counts.
const lanes = std.simd.suggestVectorLength(f32) orelse 1;
const Vector = @Vector(lanes, f32);
const absent = std.math.maxInt(usize);

// Stable external indices map to a dense active prefix. Retiring a mode swaps
// the last active slot into its place, so idle capacity never enters render.
// The four hot arrays are contiguous and disjoint, allowing vectorized updates
// over modes without the gathers of a sparse active-index list.
pub const Bank = struct {
    allocator: std.mem.Allocator,
    sample_rate: f64,
    storage: []f32,
    indices: []usize,
    real: []f32,
    imaginary: []f32,
    coefficient_real: []f32,
    coefficient_imaginary: []f32,
    configured_real: []f32,
    configured_imaginary: []f32,
    gain: []f32,
    slot: []usize,
    mode: []usize,
    active_count: usize = 0,
    sample_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator, capacity: usize, sample_rate: f64) Error!Bank {
        if (!(sample_rate > 0) or !std.math.isFinite(sample_rate)) return error.InvalidSampleRate;
        const rounded = std.math.add(usize, capacity, lanes - 1) catch return error.OutOfMemory;
        const padded = rounded / lanes * lanes;
        const hot = std.math.mul(usize, padded, 4) catch return error.OutOfMemory;
        const cold = std.math.mul(usize, capacity, 3) catch return error.OutOfMemory;
        const floats = std.math.add(usize, hot, cold) catch return error.OutOfMemory;
        const integers = std.math.mul(usize, capacity, 2) catch return error.OutOfMemory;
        const storage = try allocator.alloc(f32, floats);
        errdefer allocator.free(storage);
        const indices = try allocator.alloc(usize, integers);
        @memset(storage, 0);
        @memset(indices, absent);
        const gains = storage[hot + capacity * 2 .. floats];
        @memset(gains, std.math.nan(f32));
        return .{
            .allocator = allocator,
            .sample_rate = sample_rate,
            .storage = storage,
            .indices = indices,
            .real = storage[0..padded],
            .imaginary = storage[padded .. padded * 2],
            .coefficient_real = storage[padded * 2 .. padded * 3],
            .coefficient_imaginary = storage[padded * 3 .. hot],
            .configured_real = storage[hot .. hot + capacity],
            .configured_imaginary = storage[hot + capacity .. hot + capacity * 2],
            .gain = gains,
            .slot = indices[0..capacity],
            .mode = indices[capacity..],
        };
    }

    pub fn deinit(self: *Bank) void {
        self.allocator.free(self.indices);
        self.allocator.free(self.storage);
        self.* = undefined;
    }

    // Configuration is cold work (exp/sin/cos). Reconfiguration preserves an
    // active mode's displacement; gain affects subsequent strikes only.
    pub fn setMode(self: *Bank, index: usize, frequency: f64, tau: f64, gain: f32) Error!void {
        if (index >= self.gain.len) return error.InvalidIndex;
        if (!(frequency > 0 and frequency < self.sample_rate / 2)) return error.InvalidFrequency;
        if (!(tau > 0) or !std.math.isFinite(tau)) return error.InvalidDecay;
        if (!std.math.isFinite(gain)) return error.InvalidGain;
        const radius = @exp(-(1 / tau) / self.sample_rate);
        const angle = std.math.tau * (frequency / self.sample_rate);
        const cr: f32 = @floatCast(radius * @cos(angle));
        const ci: f32 = @floatCast(radius * @sin(angle));
        // The ideal rotator is contractive. Reject f32 coefficients whose
        // rounding erases that property, rather than silently sustaining a tail.
        if (!(@as(f64, cr) * cr + @as(f64, ci) * ci < 1)) return error.Unrepresentable;
        self.configured_real[index] = cr;
        self.configured_imaginary[index] = ci;
        self.gain[index] = gain;
        if (self.slot[index] != absent) {
            self.coefficient_real[self.slot[index]] = cr;
            self.coefficient_imaginary[self.slot[index]] = ci;
        }
    }

    // One amplitude and phase (radians) per configured index, multiplied by
    // scale and mode gain. This is additive, including on an already ringing
    // mode. Validate the entire command before changing any state. Unconfigured
    // entries must have zero weight. Output starts at the supplied phase.
    pub fn strike(self: *Bank, scale: f32, amplitudes: []const f32, phases: []const f32) Error!void {
        if (amplitudes.len != self.gain.len or phases.len != self.gain.len or !std.math.isFinite(scale)) return error.InvalidExcitation;
        for (amplitudes, phases, 0..) |weight, phase, index| {
            if (!std.math.isFinite(weight) or !std.math.isFinite(phase)) return error.InvalidExcitation;
            if (weight == 0) continue;
            if (!std.math.isFinite(self.gain[index])) return error.UnconfiguredMode;
            const amplitude = @as(f64, scale) * weight * self.gain[index];
            const old: f64 = if (self.slot[index] == absent) 0 else blk: {
                const r: f64 = self.real[self.slot[index]];
                const i: f64 = self.imaginary[self.slot[index]];
                break :blk @sqrt(r * r + i * i);
            };
            if (@abs(amplitude) + old > std.math.floatMax(f32) / 2) return error.InvalidExcitation;
        }
        for (amplitudes, phases, 0..) |weight, phase, index| {
            if (weight == 0) continue;
            const amplitude: f32 = @floatCast(@as(f64, scale) * weight * self.gain[index]);
            if (amplitude == 0) continue;
            if (self.slot[index] == absent) {
                // A mode has at most one slot, so active_count < capacity here.
                const s = self.active_count;
                self.active_count += 1;
                self.slot[index] = s;
                self.mode[s] = index;
                self.real[s] = 0;
                self.imaginary[s] = 0;
                self.coefficient_real[s] = self.configured_real[index];
                self.coefficient_imaginary[s] = self.configured_imaginary[index];
            }
            const s = self.slot[index];
            self.real[s] += amplitude * @cos(phase);
            self.imaginary[s] += amplitude * @sin(phase);
        }
    }

    // Caller must not alias out with storage. Sum groups lane-wise, then lanes
    // in fixed order; strict arithmetic and absolute retirement positions make
    // this order independent of block boundaries. Emit before rotating so the
    // first output retains the strike phase.
    pub fn render(self: *Bank, out: []f32) void {
        @setFloatMode(.strict);
        for (out, 0..) |*sample, position| {
            if (self.active_count == 0) {
                self.sample_count +%= out.len - position;
                return;
            }
            var sums: Vector = @splat(0);
            const end = (self.active_count + lanes - 1) / lanes * lanes;
            var group: usize = 0;
            while (group < end) : (group += lanes) {
                const r: Vector = self.real[group..][0..lanes].*;
                const i: Vector = self.imaginary[group..][0..lanes].*;
                const cr: Vector = self.coefficient_real[group..][0..lanes].*;
                const ci: Vector = self.coefficient_imaginary[group..][0..lanes].*;
                self.real[group..][0..lanes].* = cr * r - ci * i;
                self.imaginary[group..][0..lanes].* = ci * r + cr * i;
                sums += i;
            }
            var sum: f32 = 0;
            inline for (0..lanes) |lane| sum += sums[lane];
            sample.* += sum;
            // Wrapping preserves the interval phase because 64 divides the
            // counter's range. Strikes and idle blocks also preserve this phase.
            self.sample_count +%= 1;
            if (self.sample_count % retirement_interval == 0) self.retire();
        }
    }

    fn retire(self: *Bank) void {
        @setFloatMode(.strict);
        var s: usize = 0;
        while (s < self.active_count) {
            const r = self.real[s];
            const i = self.imaginary[s];
            if (r * r + i * i >= silence_floor * silence_floor) {
                s += 1;
                continue;
            }
            self.slot[self.mode[s]] = absent;
            self.active_count -= 1;
            const last = self.active_count;
            self.real[s] = self.real[last];
            self.imaginary[s] = self.imaginary[last];
            self.coefficient_real[s] = self.coefficient_real[last];
            self.coefficient_imaginary[s] = self.coefficient_imaginary[last];
            self.mode[s] = self.mode[last];
            if (s != last) self.slot[self.mode[s]] = s;
            // Every inactive lane, including a vacated swap slot, stays zero.
            self.real[last] = 0;
            self.imaginary[last] = 0;
            self.coefficient_real[last] = 0;
            self.coefficient_imaginary[last] = 0;
        }
    }
};

test "mode frequency and decay after exactly tau" {
    var bank = try Bank.init(std.testing.allocator, 1, 48000);
    defer bank.deinit();
    try bank.setMode(0, 997, 1, 1);
    try bank.strike(1, &.{1}, &.{0});
    var out: [48000]f32 = @splat(0);
    bank.render(&out);
    var crossings: usize = 0;
    for (out[1..], out[0 .. out.len - 1]) |next, previous| {
        if (previous <= 0 and next > 0) crossings += 1;
    }
    try std.testing.expectEqual(997, crossings);
    const magnitude = @sqrt(bank.real[0] * bank.real[0] + bank.imaginary[0] * bank.imaginary[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 / std.math.e), magnitude, 0.0006);
    const phase = std.math.atan2(bank.imaginary[0], bank.real[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0), phase, 0.001);
}

test "retirement, stable handles, restrike and bit identical splitting" {
    var a = try Bank.init(std.testing.allocator, 3, 48000);
    defer a.deinit();
    var b = try Bank.init(std.testing.allocator, 3, 48000);
    defer b.deinit();
    for ([_]*Bank{ &a, &b }) |bank| {
        try bank.setMode(0, 500, 0.0001, 1);
        try bank.setMode(1, 1000, 0.01, 0.5);
        try bank.setMode(2, 1500, 0.003, 1);
        try bank.strike(1, &.{ 1, 1, 0.1 }, &.{ 0, 1, 2 });
    }
    var whole: [8000]f32 = @splat(0.125);
    var split = whole;
    a.render(&whole);
    b.render(split[0..31]);
    b.render(split[31..913]);
    b.render(split[913..]);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&whole), std.mem.sliceAsBytes(&split));
    try std.testing.expectEqual(0, a.active_count);
    try std.testing.expectEqual(absent, a.slot[1]);
    const retired = a.storage[0];
    a.render(&whole);
    try std.testing.expectEqual(retired, a.storage[0]);
    try a.strike(1, &.{ 0, 1, 0 }, &.{ 0, 1, 0 });
    try std.testing.expectEqual(1, a.active_count);
    try std.testing.expectEqual(1, a.mode[0]);
    var sample = [_]f32{0};
    a.render(&sample);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5 * @sin(@as(f32, 1))), sample[0], 0.000001);
    try a.setMode(1, 1100, 0.02, 1);
}

test "modal validation is transactional and Nyquist is rejected" {
    try std.testing.expectError(error.InvalidSampleRate, Bank.init(std.testing.allocator, 1, 0));
    var bank = try Bank.init(std.testing.allocator, 2, 48000);
    defer bank.deinit();
    try std.testing.expectError(error.InvalidIndex, bank.setMode(2, 100, 1, 1));
    for ([_]f64{ 24000, 25000, 0, std.math.nan(f64) }) |f|
        try std.testing.expectError(error.InvalidFrequency, bank.setMode(0, f, 1, 1));
    try std.testing.expectError(error.InvalidDecay, bank.setMode(0, 100, 0, 1));
    try std.testing.expectError(error.InvalidGain, bank.setMode(0, 100, 1, std.math.inf(f32)));
    try std.testing.expectError(error.Unrepresentable, bank.setMode(0, 12000, 1e100, 1));
    try bank.setMode(0, 100, 1, 1);
    try std.testing.expectError(error.UnconfiguredMode, bank.strike(1, &.{ 1, 1 }, &.{ 0, 0 }));
    try std.testing.expectEqual(0, bank.active_count);
    try std.testing.expectError(error.InvalidExcitation, bank.strike(1, &.{1}, &.{0}));
    try bank.strike(1, &.{ 1, 0 }, &.{ 0, 0 });
    try bank.strike(1, &.{ 1, 0 }, &.{ 0, 0 });
    try std.testing.expectEqual(@as(f32, 2), bank.real[0]);
}

test "retirement waits for the next absolute interval, including after an idle strike" {
    var bank = try Bank.init(std.testing.allocator, lanes + 1, 48000);
    defer bank.deinit();
    try bank.setMode(0, 1000, 0.000001, 1);
    var out: [retirement_interval]f32 = @splat(0);
    bank.render(out[0..17]);
    var amplitudes: [lanes + 1]f32 = @splat(0);
    const phases: [lanes + 1]f32 = @splat(0);
    amplitudes[0] = 1;
    try bank.strike(1, &amplitudes, &phases);
    bank.render(out[17 .. retirement_interval - 1]);
    try std.testing.expect(bank.real[0] * bank.real[0] + bank.imaginary[0] * bank.imaginary[0] < silence_floor * silence_floor);
    try std.testing.expectEqual(1, bank.active_count);
    bank.render(out[retirement_interval - 1 ..]);
    try std.testing.expectEqual(0, bank.active_count);
    try std.testing.expectEqual(retirement_interval, bank.sample_count);
    for ([_][]const f32{ bank.real, bank.imaginary, bank.coefficient_real, bank.coefficient_imaginary }) |values| {
        for (values) |value| try std.testing.expectEqual(@as(f32, 0), value);
    }
}

test "multiple vector groups split identically through swap retirement" {
    const count = lanes * 2 + 1;
    var a = try Bank.init(std.testing.allocator, count, 48000);
    defer a.deinit();
    var b = try Bank.init(std.testing.allocator, count, 48000);
    defer b.deinit();
    const amplitudes: [count]f32 = @splat(1);
    const phases: [count]f32 = @splat(0.25);
    for ([_]*Bank{ &a, &b }) |bank| {
        for (0..count) |index| {
            try bank.setMode(index, 500 + @as(f64, @floatFromInt(index)), if (index == 0) 0.000001 else 1, 1);
        }
        try bank.strike(1, &amplitudes, &phases);
    }
    var whole: [193]f32 = @splat(0);
    var split = whole;
    a.render(&whole);
    b.render(split[0..63]);
    b.render(split[63..65]);
    b.render(split[65..]);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&whole), std.mem.sliceAsBytes(&split));
    try std.testing.expectEqual(count - 1, a.active_count);
    try std.testing.expectEqual(count - 1, a.mode[0]);
    try std.testing.expectEqual(0, a.slot[count - 1]);
    for ([_][]const f32{ a.real, a.imaginary, a.coefficient_real, a.coefficient_imaginary }) |values| {
        for (values[a.active_count..]) |value| try std.testing.expectEqual(@as(f32, 0), value);
    }
}

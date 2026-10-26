const std = @import("std");

pub const Waveform = union(enum) {
    pulse: f64,
    triangle: struct { stepped: bool = true },
    noise: enum { long, short },
    sine,
};
pub const Envelope = struct {
    attack: f64 = 0.005,
    decay: f64 = 0.08,
    sustain: f64 = 0.6,
    release: f64 = 0.04,
};
pub const PitchEnvelope = struct { start_ratio: f64 = 1, time_constant: f64 = 0 };
pub const Instrument = struct {
    waveform: Waveform = .{ .pulse = 0.5 },
    envelope: Envelope = .{},
    pitch_envelope: ?PitchEnvelope = null,
    gain: f32 = 0.2,
};
// Starting points for chip drums; tune by ear later.
pub const chip_kick: Instrument = .{
    .waveform = .{ .triangle = .{} },
    .envelope = .{ .attack = 0, .decay = 0.035, .sustain = 0, .release = 0.01 },
    .pitch_envelope = .{ .start_ratio = 4, .time_constant = 0.012 },
};
pub const chip_snare: Instrument = .{
    .waveform = .{ .noise = .long },
    .envelope = .{ .attack = 0, .decay = 0.025, .sustain = 0, .release = 0.008 },
};
pub const chip_hat: Instrument = .{
    .waveform = .{ .noise = .short },
    .envelope = .{ .attack = 0, .decay = 0.008, .sustain = 0, .release = 0.003 },
};
// -90 dB amplitude ends release, bounding voice lifetime without denormals.
pub const release_floor = 0.000031622776601683795;
// Squared MIDI velocity gives 64 approximately -12 dB relative to 127.
pub fn velocityGain(velocity: u7) f32 {
    const normalized = @as(f32, @floatFromInt(velocity)) / 127;
    return normalized * normalized;
}

pub const Oscillator = struct {
    phase: f64 = 0,
    noise_phase: f64 = 0,
    lfsr: u15 = 1,

    pub fn sample(self: *Oscillator, waveform: Waveform, step: f64) f64 {
        std.debug.assert(step >= 0 and step <= 0.5);
        const p = self.phase;
        const value = switch (waveform) {
            .sine => sine(p),
            .pulse => |duty| (if (p < duty) @as(f64, 1) else -1) + blep(p, step) - blep(if (p < duty) p - duty + 1 else p - duty, step),
            // Quantised triangle and clocked noise alias intentionally.
            .triangle => |triangle| blk: {
                const smooth = 1 - 4 * @abs(p - 0.5);
                break :blk if (triangle.stepped) @round((smooth + 1) * 15.5) / 15.5 - 1 else smooth;
            },
            .noise => |mode| blk: {
                self.noise_phase += step * noise_clocks_per_cycle;
                while (self.noise_phase >= 1) {
                    self.noise_phase -= 1;
                    const tap: u4 = if (mode == .long) 1 else 6;
                    const feedback = (self.lfsr ^ (self.lfsr >> tap)) & 1;
                    self.lfsr = (self.lfsr >> 1) | (feedback << 14);
                }
                break :blk if (self.lfsr & 1 == 0) @as(f64, 1) else -1;
            },
        };
        // Control bounds every step below 1/2; phase stays in [0,1).
        const next = p + step;
        self.phase = if (next >= 1) next - 1 else next;
        return value;
    }
};

// Fold one cycle onto [-pi/2,pi/2]. The degree-17 Taylor remainder is
// bounded by (pi/2)^19/19! < 4.4e-14, below f32 output precision.
// Keep polynomial expansion out of the oscillator's other waveform paths.
noinline fn sine(phase: f64) f64 {
    const folded = if (phase < 0.25) phase else if (phase < 0.75) 0.5 - phase else phase - 1;
    const x = 2 * std.math.pi * folded;
    const x2 = x * x;
    var polynomial: f64 = 1.0 / 355687428096000.0;
    inline for (.{ -1.0 / 1307674368000.0, 1.0 / 6227020800.0, -1.0 / 39916800.0, 1.0 / 362880.0, -1.0 / 5040.0, 1.0 / 120.0, -1.0 / 6.0, 1.0 }) |coefficient| {
        polynomial = coefficient + x2 * polynomial;
    }
    return x * polynomial;
}
// Noise pitch controls its clock rather than a tonal fundamental.
pub const noise_clocks_per_cycle = 32;
// PolyBLEP; Välimäki and Huovilainen,
// "Antialiasing oscillators in subtractive synthesis" (2007).
fn blep(phase: f64, step: f64) f64 {
    if (phase < step) {
        const x = phase / step;
        return 2 * x - x * x - 1;
    }
    if (phase > 1 - step) {
        const x = (phase - 1) / step;
        return x * x + 2 * x + 1;
    }
    return 0;
}

pub const Contour = struct {
    pub const Coefficients = struct {
        attack_increment: f64,
        decay_multiplier: f64,
        release_multiplier: f64,
        dt: f64,

        pub fn init(envelope: Envelope, dt: f64) Coefficients {
            return .{
                .attack_increment = if (envelope.attack == 0) 1 else dt / envelope.attack,
                .decay_multiplier = if (envelope.decay == 0) 0 else @exp(-dt / envelope.decay),
                .release_multiplier = if (envelope.release == 0) 0 else @exp(-dt / envelope.release),
                .dt = dt,
            };
        }
    };
    stage: enum { attack, decay, release } = .attack,
    level: f64 = 0,
    elapsed: f64 = 0,

    pub fn release(self: *Contour) void {
        self.stage = .release;
    }
    // Coefficients must match the envelope and sample period. The value
    // belongs to this sample; state advances for the next one.
    pub fn sample(self: *Contour, envelope: Envelope, coefficients: Coefficients) f64 {
        if (self.stage == .attack) {
            if (envelope.attack == 0 or self.elapsed >= envelope.attack) {
                self.stage = .decay;
                self.level = 1;
            }
        }
        if (self.stage == .decay and envelope.decay == 0) self.level = envelope.sustain;
        if (self.stage == .release and envelope.release == 0) self.level = 0;
        const result = self.level;
        switch (self.stage) {
            .attack => {
                self.elapsed += coefficients.dt;
                // Keep next-frame level ready if noteOff interrupts attack.
                self.level = @min(self.level + coefficients.attack_increment, 1);
            },
            .decay => if (envelope.decay > 0) {
                self.level = envelope.sustain + (self.level - envelope.sustain) * coefficients.decay_multiplier;
            },
            .release => if (envelope.release > 0) {
                self.level *= coefficients.release_multiplier;
            },
        }
        return result;
    }
};

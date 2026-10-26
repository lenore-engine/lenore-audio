const std = @import("std");
const m = @import("lenore-audio").mixer;
const synth = m.synth;
const t = std.testing;
const instant: m.Instrument = .{ .waveform = .{ .triangle = .{ .stepped = false } }, .gain = 1, .envelope = .{ .attack = 0, .decay = 0, .sustain = 1, .release = 0 } };
const config: m.Config = .{ .output_channels = 1, .max_frames = 7, .voice_capacity = 4 };

fn drain(c: *m.Control, id: m.VoiceId) usize {
    var events: [256]m.Event = undefined;
    var count: usize = 0;
    for (c.pollEvents(&events)) |event| switch (event) {
        .finished => |value| if (value == id) {
            count += 1;
        },
        else => {},
    };
    return count;
}

test "sample exact start release and arbitrary chunking without allocation" {
    var fail = t.FailingAllocator.init(t.allocator, .{});
    var a = try m.Shared.init(fail.allocator(), config);
    defer a.deinit();
    var b = try m.Shared.init(fail.allocator(), config);
    defer b.deinit();
    fail.fail_index = fail.alloc_index;
    var ca: m.Control = .{ .shared = &a };
    var cb: m.Control = .{ .shared = &b };
    var ra: m.Renderer = .{ .shared = &a };
    var rb: m.Renderer = .{ .shared = &b };
    const id = try ca.noteOn(instant, 440, 127, 0, 13, 37);
    _ = try cb.noteOn(instant, 440, 127, 0, 13, 37);
    var whole: [63]f32 = undefined;
    var split: [63]f32 = undefined;
    ra.render(&.{&whole}, 63);
    var offset: usize = 0;
    for ([_]u32{ 2, 17, 1, 29, 14 }) |length| {
        rb.render(&.{split[offset..][0..length]}, length);
        offset += length;
        try t.expectEqual(offset, cb.renderedFrames());
    }
    try t.expectEqualSlices(f32, &whole, &split);
    for (whole[0..13]) |value| try t.expectEqual(0, value);
    try t.expectEqual(-1, whole[13]);
    try t.expect(whole[36] != 0);
    for (whole[37..]) |value| try t.expectEqual(0, value);
    try t.expectEqual(1, drain(&ca, id));
    ra.render(&.{&whole}, 63);
    try t.expectEqual(0, drain(&ca, id));
    try t.expectEqual(126, ca.renderedFrames());
    try t.expectEqual(0, ca.lateCount());
    try t.expect(!fail.has_induced_failure);
}

test "late starts releases clip timestamps open noteOff and stopAll" {
    var s = try m.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    var out: [20]f32 = undefined;
    r.render(&.{&out}, 20);
    const late = try c.noteOn(instant, 440, 127, 0, 1, 2);
    r.render(&.{&out}, 20);
    try t.expectEqual(2, c.lateCount());
    try t.expectEqual(1, drain(&c, late));
    const open = try c.noteOn(instant, 440, 127, 0, 40, null);
    try c.noteOff(open, 47);
    r.render(&.{&out}, 20);
    try t.expect(out[6] != 0);
    for (out[7..]) |value| try t.expectEqual(0, value);
    try t.expectEqual(1, drain(&c, open));
    const clip = try c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 });
    const clip_voice = try c.play(clip, .{ .loop = true, .start_at = 65 });
    r.render(&.{&out}, 20);
    for (out[0..5]) |value| try t.expectEqual(0, value);
    try t.expectEqual(1, out[5]);
    const sounding = try c.noteOn(instant, 440, 127, 0, 80, null);
    const future = try c.noteOn(instant, 440, 127, 0, 500, null);
    r.render(&.{&out}, 20);
    try c.stopAll();
    try c.stopAll();
    r.render(&.{&out}, 20);
    for (out) |value| try t.expectEqual(0, value);
    var counts: [3]usize = @splat(0);
    var events: [256]m.Event = undefined;
    for (c.pollEvents(&events)) |event| switch (event) {
        .finished => |id| {
            for ([_]m.VoiceId{ clip_voice, sounding, future }, 0..) |expected, i| if (id == expected) {
                counts[i] += 1;
            };
        },
        else => {},
    };
    try t.expectEqualSlices(usize, &.{ 1, 1, 1 }, &counts);
    const immediate = try c.noteOn(instant, 440, 127, 0, c.renderedFrames(), null);
    r.render(&.{&out}, 20);
    try c.noteOff(immediate, null);
    r.render(&.{&out}, 20);
    try t.expectEqual(1, drain(&c, immediate));
    _ = try c.play(clip, .{ .start_at = 0 });
    r.render(&.{&out}, 20);
    try t.expectEqual(3, c.lateCount());
}

test "ADSR attack decay sustain and exponential release" {
    var contour: synth.Contour = .{};
    const envelope: synth.Envelope = .{ .attack = 0.25, .decay = 0.25, .sustain = 0.3, .release = 0.125 };
    const dt: f64 = 1.0 / 1024.0;
    const coefficients = synth.Contour.Coefficients.init(envelope, dt);
    try t.expectEqual(0, contour.sample(envelope, coefficients));
    for (1..256) |_| _ = contour.sample(envelope, coefficients);
    try t.expectEqual(1, contour.sample(envelope, coefficients));
    for (1..256) |_| _ = contour.sample(envelope, coefficients);
    try t.expectApproxEqAbs(0.3 + 0.7 / std.math.e, contour.sample(envelope, coefficients), 1e-12);
    for (0..10000) |_| _ = contour.sample(envelope, coefficients);
    try t.expectApproxEqAbs(@as(f64, 0.3), contour.level, 1e-12);
    const initial = contour.level;
    contour.release();
    for (0..128) |_| _ = contour.sample(envelope, coefficients);
    try t.expectApproxEqAbs(initial / std.math.e, contour.sample(envelope, coefficients), 1e-12);
    try t.expectApproxEqAbs(@as(f32, 0.2539525), synth.velocityGain(64), 1e-6);
}

test "every waveform amplitude pitch or noise clock and pulse duties" {
    for ([_]synth.Waveform{ .sine, .{ .triangle = .{ .stepped = false } }, .{ .triangle = .{ .stepped = true } }, .{ .pulse = 0.5 } }) |waveform| {
        var osc: synth.Oscillator = .{};
        var positive: usize = 0;
        var previous: f64 = 0;
        var peak: f64 = 0;
        for (0..48000) |_| {
            const sample = osc.sample(waveform, 440.0 / 48000.0);
            if (previous <= 0 and sample > 0) positive += 1;
            peak = @max(peak, @abs(sample));
            previous = sample;
        }
        try t.expect(positive >= 439 and positive <= 441);
        try t.expect(peak > 0.99 and peak <= 1.0000001);
    }
    for ([_]f64{ 0.125, 0.25, 0.5, 0.75 }) |duty| {
        var osc: synth.Oscillator = .{};
        var positive: usize = 0;
        for (0..48000) |_| if (osc.sample(.{ .pulse = duty }, 100.0 / 48000.0) > 0) {
            positive += 1;
        };
        try t.expectApproxEqAbs(duty, @as(f64, @floatFromInt(positive)) / 48000, 0.003);
    }
    for ([_]synth.Waveform{ .{ .noise = .long }, .{ .noise = .short } }) |waveform| {
        var osc: synth.Oscillator = .{};
        var reference: u15 = 1;
        const tap: u4 = if (waveform.noise == .long) 1 else 6;
        var positive: usize = 0;
        for (0..48000) |_| {
            const sample = osc.sample(waveform, 1.0 / 32.0);
            reference = (reference >> 1) | (((reference ^ (reference >> tap)) & 1) << 14);
            try t.expectEqual(reference, osc.lfsr);
            try t.expectEqual(@as(f64, 1), @abs(sample));
            if (sample > 0) positive += 1;
        }
        try t.expect(positive > 0 and positive < 48000);
    }
}

test "PolyBLEP pulse reduces energy above Nyquist over two" {
    const n = 1024;
    var smooth: [n]f64 = undefined;
    var naive: [n]f64 = undefined;
    var osc: synth.Oscillator = .{};
    for (0..n) |i| {
        naive[i] = if (osc.phase < 0.25) 1 else -1;
        smooth[i] = osc.sample(.{ .pulse = 0.25 }, @as(f64, 63) / n);
    }
    var energies: [2]f64 = @splat(0);
    for ([_][]const f64{ &smooth, &naive }, 0..) |samples, kind| {
        for (n / 4 + 1..n / 2 + 1) |bin| {
            var re: f64 = 0;
            var im: f64 = 0;
            for (samples, 0..) |sample, i| {
                const phase = 2 * std.math.pi * @as(f64, @floatFromInt(bin * i)) / n;
                re += sample * @cos(phase);
                im += sample * @sin(phase);
            }
            energies[kind] += re * re + im * im;
        }
    }
    try t.expect(energies[0] < energies[1] * 0.5);
}

test "note validation shared capacity queue rollback and release completion floor" {
    var s = try m.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    for ([_]f64{ 0, -1, 24000, std.math.nan(f64), std.math.inf(f64) }) |hz| try t.expectError(error.InvalidFrequency, c.noteOn(instant, hz, 100, 0, 0, null));
    try t.expectError(error.InvalidVelocity, c.noteOn(instant, 440, 0, 0, 0, null));
    try t.expectError(error.InvalidPan, c.noteOn(instant, 440, 100, 2, 0, null));
    try t.expectError(error.InvalidReleaseFrame, c.noteOn(instant, 440, 100, 0, 10, 10));
    var invalid = instant;
    invalid.waveform = .{ .pulse = 0.3 };
    try t.expectError(error.InvalidDuty, c.noteOn(invalid, 440, 100, 0, 0, null));
    invalid = instant;
    invalid.envelope.release = -1;
    try t.expectError(error.InvalidEnvelope, c.noteOn(invalid, 440, 100, 0, 0, null));
    invalid = instant;
    invalid.envelope.sustain = std.math.nan(f64);
    try t.expectError(error.InvalidEnvelope, c.noteOn(invalid, 440, 100, 0, 0, null));
    invalid = instant;
    invalid.gain = -1;
    try t.expectError(error.InvalidGain, c.noteOn(invalid, 440, 100, 0, 0, null));
    var instrument = instant;
    instrument.envelope.release = 0.001;
    var ids: [4]m.VoiceId = undefined;
    for (&ids) |*id| id.* = try c.noteOn(instrument, 440, 127, 0, 0, 2);
    try t.expectError(error.VoiceCapacity, c.noteOn(instant, 440, 127, 0, 0, null));
    var out: [600]f32 = undefined;
    r.render(&.{&out}, 600);
    var events: [256]m.Event = undefined;
    var counts: [4]usize = @splat(0);
    for (c.pollEvents(&events)) |event| switch (event) {
        .finished => |id| for (ids, 0..) |expected, i| if (id == expected) {
            counts[i] += 1;
        },
        else => {},
    };
    try t.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &counts);
    try t.expectEqual(0, s.notes.len);
    try t.expectEqual(0, out[599]);
    const Tiny = m.Mixer(.{ .command_capacity = 1, .event_capacity = 1 });
    var tiny = try Tiny.Shared.init(t.allocator, config);
    defer tiny.deinit();
    var control: Tiny.Control = .{ .shared = &tiny };
    _ = try control.noteOn(instant, 440, 100, 0, 0, null);
    try t.expectError(error.CommandQueueFull, control.noteOn(instant, 440, 100, 0, 0, null));
    try t.expectEqual(1, control.next_voice);
}

test "reliable note completions survive saturated event ring and duplicate releases" {
    const Small = m.Mixer(.{ .command_capacity = 16, .event_capacity = 1 });
    var shared = try Small.Shared.init(t.allocator, config);
    defer shared.deinit();
    var c: Small.Control = .{ .shared = &shared };
    var r: Small.Renderer = .{ .shared = &shared };
    var out: [16]f32 = undefined;
    r.render(&.{&out}, 16);
    var ids: [4]m.VoiceId = undefined;
    for (&ids) |*id| {
        id.* = try c.noteOn(instant, 440, 100, 0, 16, 17);
        try c.noteOff(id.*, 18);
    }
    r.render(&.{&out}, 16);
    try t.expectEqual(4, r.pending_count);
    try t.expectError(error.VoiceCapacity, c.noteOn(instant, 440, 100, 0, 32, null));
    var counts: [4]usize = @splat(0);
    var events: [1]m.Event = undefined;
    for (0..8) |_| {
        for (c.pollEvents(&events)) |event| switch (event) {
            .finished => |id| for (ids, 0..) |expected, i| if (id == expected) {
                counts[i] += 1;
            },
            else => {},
        };
        r.render(&.{&out}, 16);
    }
    try t.expectEqualSlices(usize, &.{ 1, 1, 1, 1 }, &counts);
}

test "scheduled release interrupts attack at that frame's level" {
    var s = try m.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    var instrument = instant;
    instrument.envelope = .{ .attack = 8.0 / 48000.0, .decay = 0, .sustain = 1, .release = 4.0 / 48000.0 };
    _ = try c.noteOn(instrument, 1500, 127, 0, 0, 4);
    var out: [7]f32 = undefined;
    r.render(&.{&out}, 7);
    // Triangle at phases 3/32, 4/32 and 5/32 is -5/8,-1/2,-3/8.
    try t.expectApproxEqAbs(@as(f32, -0.625 * 3.0 / 8.0), out[3], 1e-7);
    try t.expectApproxEqAbs(@as(f32, -0.5 * 4.0 / 8.0), out[4], 1e-7);
    try t.expectApproxEqAbs(@as(f32, @floatCast(-0.375 * 0.5 * @exp(-@as(f64, 0.25)))), out[5], 1e-7);
}

test "envelope validation rejects every nonfinite or negative time" {
    var s = try m.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    inline for (.{ "attack", "decay", "release" }) |field| {
        for ([_]f64{ -1, std.math.nan(f64), std.math.inf(f64) }) |time| {
            var instrument = instant;
            @field(instrument.envelope, field) = time;
            try t.expectError(error.InvalidEnvelope, c.noteOn(instrument, 440, 100, 0, 0, null));
        }
    }
    for ([_]f64{ -0.1, 1.1, std.math.nan(f64), std.math.inf(f64) }) |sustain| {
        var instrument = instant;
        instrument.envelope.sustain = sustain;
        try t.expectError(error.InvalidEnvelope, c.noteOn(instrument, 440, 100, 0, 0, null));
    }
    try t.expectEqual(0, c.next_voice);
}

test "pitch sweep follows phase advance and bypasses unity or zero time" {
    for ([_]?synth.PitchEnvelope{ .{ .start_ratio = 4, .time_constant = 0.01 }, .{ .start_ratio = 0.25, .time_constant = 0.01 }, .{ .start_ratio = 1, .time_constant = 0.01 }, .{ .start_ratio = 4, .time_constant = 0 }, null }) |pitch| {
        var s = try m.Shared.init(t.allocator, config);
        defer s.deinit();
        var c: m.Control = .{ .shared = &s };
        var r: m.Renderer = .{ .shared = &s };
        var instrument = instant;
        instrument.pitch_envelope = pitch;
        _ = try c.noteOn(instrument, 100, 127, 0, 3, null);
        var out: [3]f32 = undefined;
        r.render(&.{&out}, 3);
        try t.expectEqual(0, s.notes.items(.oscillator)[0].phase);
        const initial_ratio = if (pitch) |p| (if (p.time_constant == 0) 1 else p.start_ratio) else 1;
        r.render(&.{out[0..1]}, 1);
        try t.expectApproxEqAbs(100.0 * initial_ratio, s.notes.items(.oscillator)[0].phase * 48000, 1e-10);
        var remaining: usize = 479;
        while (remaining > 0) {
            const frames = @min(remaining, out.len);
            // frames is bounded by the three-sample buffer.
            r.render(&.{out[0..frames]}, @intCast(frames));
            remaining -= frames;
        }
        const before = s.notes.items(.oscillator)[0].phase;
        r.render(&.{out[0..1]}, 1);
        const after = s.notes.items(.oscillator)[0].phase;
        const advance = if (after < before) after + 1 - before else after - before;
        try t.expectApproxEqAbs(100 * (1 + (initial_ratio - 1) / std.math.e), advance * 48000, 1e-9);
    }
}

test "pitch validation rejects nonfinite parameters and swept Nyquist" {
    var s = try m.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64) }) |ratio| {
        var instrument = instant;
        instrument.pitch_envelope = .{ .start_ratio = ratio, .time_constant = 0.01 };
        try t.expectError(error.InvalidPitchEnvelope, c.noteOn(instrument, 100, 127, 0, 0, null));
    }
    for ([_]f64{ -1, std.math.nan(f64), std.math.inf(f64) }) |time| {
        var instrument = instant;
        instrument.pitch_envelope = .{ .start_ratio = 4, .time_constant = time };
        try t.expectError(error.InvalidPitchEnvelope, c.noteOn(instrument, 100, 127, 0, 0, null));
    }
    var instrument = instant;
    instrument.pitch_envelope = .{ .start_ratio = 4, .time_constant = 0.01 };
    try t.expectError(error.InvalidFrequency, c.noteOn(instrument, 6000, 127, 0, 0, null));
    instrument.pitch_envelope.?.time_constant = 0;
    _ = try c.noteOn(instrument, 6000, 127, 0, 0, null);
}

test "precomputed contour agrees with the elapsed-time reference" {
    for ([_]f64{ 44100, 48000, 96000 }) |rate| {
        const dt = 1 / rate;
        const envelope: synth.Envelope = .{ .attack = 0.0073, .decay = 0.031, .sustain = 0.27, .release = 0.013 };
        const coefficients = synth.Contour.Coefficients.init(envelope, dt);
        for ([_]usize{ 137, 901 }) |release_frame| {
            var contour: synth.Contour = .{};
            var elapsed: f64 = 0;
            var level: f64 = 0;
            var attacking = true;
            for (0..6000) |frame| {
                if (frame == release_frame) contour.release();
                if (frame < release_frame and attacking) {
                    if (elapsed >= envelope.attack) {
                        attacking = false;
                        level = 1;
                    } else level = elapsed / envelope.attack;
                }
                try t.expectApproxEqAbs(level, contour.sample(envelope, coefficients), 2e-12);
                if (frame >= release_frame) {
                    level *= @exp(-dt / envelope.release);
                } else if (attacking) {
                    elapsed += dt;
                    level = @min(elapsed / envelope.attack, 1);
                } else level = envelope.sustain + (level - envelope.sustain) * @exp(-dt / envelope.decay);
            }
        }
    }
}

test "folded sine stays within its polynomial error bound" {
    var osc: synth.Oscillator = .{};
    for (0..65536) |i| {
        const phase = @as(f64, @floatFromInt(i)) / 65536;
        osc.phase = phase;
        try t.expectApproxEqAbs(@sin(2 * std.math.pi * phase), osc.sample(.sine, 0), 4.5e-14);
    }
}

test "bounded phase wrapping matches modulo" {
    for ([_]f64{ 0, 0.0001, 0.125, 0.25, 0.5, 0.75, 0.999999 }) |phase| {
        for ([_]f64{ 0, 0.0001, 0.125, 0.499999 }) |step| {
            var osc: synth.Oscillator = .{ .phase = phase };
            _ = osc.sample(.{ .pulse = 0.25 }, step);
            try t.expectEqual(@mod(phase + step, 1), osc.phase);
        }
    }
}

test "chip drum presets pass control validation" {
    var s = try m.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    for ([_]m.Instrument{ synth.chip_kick, synth.chip_snare, synth.chip_hat }) |instrument| {
        _ = try c.noteOn(instrument, 100, 127, 0, 0, 480);
    }
    var out: [8192]f32 = undefined;
    r.render(&.{&out}, out.len);
    for (out) |sample| try t.expect(std.math.isFinite(sample));
    try t.expectEqual(0, s.notes.len);
}

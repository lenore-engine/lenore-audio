const std = @import("std");
const m = @import("lenore-audio").mixer;
const t = std.testing;
const env: m.synth.Envelope = .{ .attack = 0, .decay = 0, .sustain = 1, .release = 1 };
const ramp = [_]f32{ 0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7 };

fn events(c: *m.Control, id: m.VoiceId) usize {
    var buffer: [256]m.Event = undefined;
    var n: usize = 0;
    for (c.pollEvents(&buffer)) |event| switch (event) {
        .finished => |v| {
            if (v == id) n += 1;
        },
        else => {},
    };
    return n;
}

test "sample pitch rate interpolation and sample end" {
    for ([_]f64{ 0.5, 1, 2 }) |step| {
        var shared = try m.Shared.init(t.allocator, .{ .output_channels = 1, .max_frames = 3 });
        defer shared.deinit();
        var c: m.Control = .{ .shared = &shared };
        var r: m.Renderer = .{ .shared = &shared };
        const clip = try c.addClip(.{ .planes = &.{&ramp}, .frames = ramp.len, .sample_rate = 24000 });
        const id = try c.sampleOn(.{ .clip = clip, .root_frequency = 100 }, env, 1, step * 200, 127, 0, 0, null);
        var out: [20]f32 = undefined;
        r.render(&.{&out}, out.len);
        for (out, 0..) |value, i| {
            const position = @as(f64, @floatFromInt(i)) * step;
            const expected: f32 = if (position >= ramp.len) 0 else @floatCast(@min(7, position) / 10);
            try t.expectApproxEqAbs(expected, value, 1e-6);
        }
        try t.expectEqual(1, events(&c, id));
        try t.expectEqual(0, shared.samples.len);
    }
}

test "loop modes release inside loop and split blocks" {
    for (0..3) |mode| {
        var shared = try m.Shared.init(t.allocator, .{ .output_channels = 1, .max_frames = 3 });
        defer shared.deinit();
        var c: m.Control = .{ .shared = &shared };
        var r: m.Renderer = .{ .shared = &shared };
        const clip = try c.addClip(.{ .planes = &.{&ramp}, .frames = ramp.len, .sample_rate = 48000 });
        const id = try c.sampleOn(.{ .clip = clip, .root_frequency = 100, .loop = if (mode == 0) null else .{ .start = 2, .end = 5, .mode = if (mode == 1) .always else .held } }, env, 1, 100, 127, 0, 0, 7);
        var out: [12]f32 = undefined;
        r.render(&.{out[0..7]}, 7);
        r.render(&.{out[7..]}, 5);
        const positions: []const u8 = switch (mode) {
            0 => &.{ 0, 1, 2, 3, 4, 5, 6, 7, 255, 255, 255, 255 },
            1 => &.{ 0, 1, 2, 3, 4, 2, 3, 4, 2, 3, 4, 2 },
            else => &.{ 0, 1, 2, 3, 4, 2, 3, 4, 5, 6, 7, 255 },
        };
        for (positions, out, 0..) |position, value, i| {
            const envelope = if (i <= 7) 1 else @exp(-@as(f64, @floatFromInt(i - 7)) / 48000);
            const expected: f32 = if (position == 255) 0 else @floatCast(@as(f64, ramp[position]) * envelope);
            try t.expectApproxEqAbs(expected, value, 1e-6);
        }
        if (mode != 1) try t.expectEqual(1, events(&c, id));
        try c.releaseClip(clip);
        r.render(&.{&out}, out.len);
        var buffer: [256]m.Event = undefined;
        var released = false;
        for (c.pollEvents(&buffer)) |event| switch (event) {
            .clip_released => {
                released = true;
            },
            else => {},
        };
        try t.expect(released);
    }
}

test "clip release stops sampled readers before acknowledgement and forbids reuse until polled" {
    var shared = try m.Shared.init(t.allocator, .{ .output_channels = 1, .clip_capacity = 1 });
    defer shared.deinit();
    var c: m.Control = .{ .shared = &shared };
    var r: m.Renderer = .{ .shared = &shared };
    const value: m.Clip = .{ .planes = &.{&ramp}, .frames = ramp.len, .sample_rate = 48000 };
    const clip = try c.addClip(value);
    const id = try c.sampleOn(.{ .clip = clip, .root_frequency = 100, .loop = .{ .start = 0, .end = 8 } }, env, 1, 100, 127, 0, 0, null);
    var out: [16]f32 = undefined;
    r.render(&.{&out}, out.len);
    try c.releaseClip(clip);
    try t.expectError(error.UnknownClip, c.sampleOn(.{ .clip = clip, .root_frequency = 100 }, env, 1, 100, 127, 0, 0, null));
    try t.expectError(error.ClipCapacity, c.addClip(value));
    r.render(&.{&out}, out.len);
    try t.expectEqual(0, shared.samples.len);
    for (out) |v| try t.expectEqual(0, v);
    var buffer: [256]m.Event = undefined;
    var finished = false;
    var released = false;
    for (c.pollEvents(&buffer)) |event| switch (event) {
        .finished => |v| {
            try t.expectEqual(id, v);
            finished = true;
        },
        .clip_released => {
            try t.expect(finished);
            released = true;
        },
        else => {},
    };
    try t.expect(released);
    const next = try c.addClip(value);
    try t.expect(next.generation != clip.generation);
}

test "sample validation and envelope release retirement without allocation" {
    var shared = try m.Shared.init(t.allocator, .{ .output_channels = 1 });
    defer shared.deinit();
    var c: m.Control = .{ .shared = &shared };
    var r: m.Renderer = .{ .shared = &shared };
    const clip = try c.addClip(.{ .planes = &.{&ramp}, .frames = ramp.len, .sample_rate = 48000 });
    const stereo = try c.addClip(.{ .planes = &.{ &ramp, &ramp, &ramp }, .frames = ramp.len, .sample_rate = 48000 });
    try t.expectError(error.UnknownClip, c.sampleOn(.{ .clip = .{ .slot = 9999, .generation = 0 }, .root_frequency = 100 }, env, 1, 100, 127, 0, 0, null));
    try t.expectError(error.UnsupportedChannels, c.sampleOn(.{ .clip = stereo, .root_frequency = 100 }, env, 1, 100, 127, 0, 0, null));
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64) }) |root| try t.expectError(error.InvalidSample, c.sampleOn(.{ .clip = clip, .root_frequency = root }, env, 1, 100, 127, 0, 0, null));
    for ([_][2]u32{ .{ 1, 1 }, .{ 5, 2 }, .{ 2, 9 } }) |loop| try t.expectError(error.InvalidSample, c.sampleOn(.{ .clip = clip, .root_frequency = 100, .loop = .{ .start = loop[0], .end = loop[1] } }, env, 1, 100, 127, 0, 0, null));
    var instant = env;
    instant.release = 0;
    const id = try c.sampleOn(.{ .clip = clip, .root_frequency = 100, .loop = .{ .start = 2, .end = 5 } }, instant, 1, 100, 127, 0, 0, 3);
    var out: [8]f32 = undefined;
    r.render(&.{&out}, out.len);
    for (out[3..]) |v| try t.expectEqual(0, v);
    try t.expectEqual(1, events(&c, id));
}

test "fractional loop interpolation wraps neighbour and release resumes tail" {
    var s = try m.Shared.init(t.allocator, .{ .output_channels = 1, .max_frames = 3 });
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    const clip = try c.addClip(.{ .planes = &.{&ramp}, .frames = ramp.len, .sample_rate = 48000 });
    _ = try c.sampleOn(.{ .clip = clip, .root_frequency = 200, .loop = .{ .start = 2, .end = 5, .mode = .held } }, env, 1, 100, 127, 0, 0, 10);
    var out: [13]f32 = undefined;
    r.render(&.{&out}, out.len);
    // At 4.5 the held-loop neighbour is frame 2. Release at position 5
    // continues into the tail instead of wrapping to frame 2.
    try t.expectApproxEqAbs(@as(f32, 0.3), out[9], 1e-6);
    try t.expectApproxEqAbs(@as(f32, 0.5), out[10], 1e-6);
    try t.expectApproxEqAbs(@as(f32, @floatCast(0.55 * @exp(-@as(f64, 1.0 / 48000.0)))), out[11], 1e-6);
}

test "stereo sampled planes balance and mono average" {
    const left = [_]f32{ 0.2, 0.4, 0.6, 0.8 };
    const right = [_]f32{ -0.1, -0.2, -0.3, -0.4 };
    for ([_]u8{ 1, 2 }) |channels| for ([_]f32{ -1, 0, 1 }) |pan| {
        var shared = try m.Shared.init(t.allocator, .{ .output_channels = channels });
        defer shared.deinit();
        var c: m.Control = .{ .shared = &shared };
        var r: m.Renderer = .{ .shared = &shared };
        const clip = try c.addClip(.{ .planes = &.{ &left, &right }, .frames = 4, .sample_rate = 48000 });
        _ = try c.sampleOn(.{ .clip = clip, .root_frequency = 440 }, env, 1, 440, 127, pan, 0, null);
        var a: [4]f32 = undefined;
        var b: [4]f32 = undefined;
        const planes = [_][]f32{ &a, &b };
        r.render(planes[0..channels], 4);
        for (0..4) |i| {
            if (channels == 1) {
                try t.expectApproxEqAbs((left[i] + right[i]) * 0.5, a[i], 1e-6);
            } else {
                const gl: f32 = if (pan == -1) 1 else if (pan == 1) 0 else @sqrt(@as(f32, 0.5));
                const gr: f32 = if (pan == 1) 1 else if (pan == -1) 0 else @sqrt(@as(f32, 0.5));
                try t.expectApproxEqAbs(left[i] * gl, a[i], 1e-6);
                try t.expectApproxEqAbs(right[i] * gr, b[i], 1e-6);
            }
        }
    };
}

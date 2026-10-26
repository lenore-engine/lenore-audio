const std = @import("std");
const m = @import("lenore-audio").mixer;
const t = std.testing;
const Small = m.Mixer(.{ .command_capacity = 8, .event_capacity = 2 });
const config: m.Config = .{ .output_channels = 1, .voice_capacity = 4, .clip_capacity = 2, .max_frames = 4 };

fn finished(control: anytype, id: m.VoiceId) usize {
    var buffer: [32]m.Event = undefined;
    var count: usize = 0;
    for (control.pollEvents(&buffer)) |event| switch (event) {
        .finished => |value| {
            if (value == id) count += 1;
        },
        else => {},
    };
    return count;
}

test "play finishes once with start offset and silence after end" {
    var s = try Small.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: Small.Control = .{ .shared = &s };
    var r: Small.Renderer = .{ .shared = &s };
    const clip = try c.addClip(.{ .planes = &.{&.{ 1, 2, 3 }}, .frames = 3, .sample_rate = 48000 });
    const id = try c.play(clip, .{ .start_frame = 1 });
    var out: [4]f32 = undefined;
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 2, 3, 0, 0 }, &out);
    try t.expectEqual(1, finished(&c, id));
    r.render(&.{&out}, 4);
    try t.expectEqual(0, finished(&c, id));
    try t.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &out);
}

test "loop, linear gain and master ramps, stop and bounded sample steps" {
    var s = try Small.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: Small.Control = .{ .shared = &s };
    var r: Small.Renderer = .{ .shared = &s };
    const clip = try c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 });
    const id = try c.play(clip, .{ .loop = true });
    var out: [4]f32 = undefined;
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 1, 1, 1, 1 }, &out);
    try t.expectEqual(0, finished(&c, id));
    try c.setGain(id, 0, 0);
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 0.75, 0.5, 0.25, 0 }, &out);
    var previous: f32 = 1;
    for (out) |sample| {
        try t.expect(@abs(sample - previous) <= 0.25);
        previous = sample;
    }
    try c.setGain(id, 1, 0);
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 0.25, 0.5, 0.75, 1 }, &out);
    try c.setMasterGain(0);
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 0.75, 0.5, 0.25, 0 }, &out);
    _ = finished(&c, id);
    try c.stop(id);
    try c.stop(id);
    r.render(&.{&out}, 4);
    try t.expectEqual(1, finished(&c, id));
}

test "equal power pan and mono/stereo mapping" {
    var s = try m.Shared.init(t.allocator, .{});
    defer s.deinit();
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    const mono = try c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 });
    var left: [1]f32 = undefined;
    var right: [1]f32 = undefined;
    for ([_]f32{ -1, -0.5, 0, 0.5, 1 }) |pan| {
        _ = try c.play(mono, .{ .pan = pan });
        r.render(&.{ &left, &right }, 1);
        try t.expectApproxEqAbs(@as(f32, 1), left[0] * left[0] + right[0] * right[0], 0.000001);
        const angle = (pan + 1) * std.math.pi / 4;
        try t.expectApproxEqAbs(@cos(angle), left[0], 0.000001);
        try t.expectApproxEqAbs(@sin(angle), right[0], 0.000001);
    }
    const stereo = try c.addClip(.{ .planes = &.{ &.{2}, &.{4} }, .frames = 1, .sample_rate = 48000 });
    _ = try c.play(stereo, .{});
    r.render(&.{ &left, &right }, 1);
    try t.expectApproxEqAbs(@as(f32, @sqrt(2.0)), left[0], 0.000001);
    try t.expectApproxEqAbs(@as(f32, 2 * @sqrt(2.0)), right[0], 0.000001);
}

test "reliable events survive meter saturation and release stops all voices" {
    var s = try Small.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: Small.Control = .{ .shared = &s };
    var r: Small.Renderer = .{ .shared = &s };
    var samples: [4]f32 = .{ 1, 2, 3, 4 };
    const planes = [_][]const f32{&samples};
    const clip = try c.addClip(.{ .planes = &planes, .frames = 4, .sample_rate = 48000 });
    var out: [4]f32 = undefined;
    r.render(&.{&out}, 4);
    r.render(&.{&out}, 4);
    const a = try c.play(clip, .{ .loop = true });
    const b = try c.play(clip, .{ .loop = true });
    try c.releaseClip(clip);
    try t.expectError(error.UnknownClip, c.play(clip, .{}));
    r.render(&.{&out}, 4);
    try t.expectEqual(3, r.pending_count);
    try t.expectEqual(.releasing, s.clip_states[clip.slot].state);
    var buffer: [8]m.Event = undefined;
    _ = c.pollEvents(&buffer);
    var counts: [3]usize = @splat(0);
    for (0..3) |_| {
        r.render(&.{&out}, 4);
        for (c.pollEvents(&buffer)) |event| switch (event) {
            .finished => |id| {
                if (id == a) counts[0] += 1;
                if (id == b) counts[1] += 1;
            },
            .clip_released => |id| {
                try t.expectEqualDeep(clip, id);
                counts[2] += 1;
            },
            .peak => {},
        };
    }
    try t.expectEqualSlices(usize, &.{ 1, 1, 1 }, &counts);
    try t.expectEqualSlices(f32, &.{ 1, 2, 3, 4 }, &samples);
    // Poisoning freed storage exposes stale reads through the output. The
    // renderer must neither read nor write this memory after acknowledgement.
    @memset(&samples, std.math.nan(f32));
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 0, 0, 0, 0 }, &out);
    for (samples) |sample| try t.expect(std.math.isNan(sample));
    const replacement = try c.addClip(.{ .planes = &.{&.{9}}, .frames = 1, .sample_rate = 48000 });
    try t.expectEqual(clip.slot, replacement.slot);
    try t.expect(replacement.generation != clip.generation);
    try t.expectError(error.UnknownClip, c.releaseClip(clip));
}

test "full queue errors leave control state transactional" {
    const Tiny = m.Mixer(.{ .command_capacity = 1, .event_capacity = 1 });
    var s = try Tiny.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: Tiny.Control = .{ .shared = &s };
    var r: Tiny.Renderer = .{ .shared = &s };
    const value: m.Clip = .{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 };
    const clip = try c.addClip(value);
    try t.expectError(error.CommandQueueFull, c.play(clip, .{}));
    try t.expectError(error.CommandQueueFull, c.releaseClip(clip));
    try t.expectError(error.CommandQueueFull, c.addClip(value));
    try t.expectError(error.CommandQueueFull, c.setMasterGain(0));
    var out: [4]f32 = undefined;
    r.render(&.{&out}, 4);
    const id = try c.play(clip, .{ .loop = true });
    try t.expectError(error.CommandQueueFull, c.stop(id));
    try t.expectError(error.CommandQueueFull, c.setGain(id, 0, 0));
    r.render(&.{&out}, 4);
    try t.expectEqualSlices(f32, &.{ 1, 1, 1, 1 }, &out);
    try c.releaseClip(clip);
    r.render(&.{&out}, 4);
}

test "control validation, capacity and voice id wrap skip live instances" {
    var s = try Small.Shared.init(t.allocator, config);
    defer s.deinit();
    var c: Small.Control = .{ .shared = &s };
    var r: Small.Renderer = .{ .shared = &s };
    try t.expectError(error.InvalidClip, c.addClip(.{ .planes = &.{&.{}}, .frames = 1, .sample_rate = 48000 }));
    const bad_rate = try c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 44100 });
    try t.expectError(error.SampleRateMismatch, c.play(bad_rate, .{}));
    const bad_channels = try c.addClip(.{ .planes = &.{ &.{1}, &.{1} }, .frames = 1, .sample_rate = 48000 });
    try t.expectError(error.UnsupportedChannels, c.play(bad_channels, .{}));
    try c.releaseClip(bad_channels);
    var out: [4]f32 = undefined;
    var events: [8]m.Event = undefined;
    r.render(&.{&out}, 4);
    _ = c.pollEvents(&events);
    const clip = try c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 });
    try t.expectError(error.InvalidStartFrame, c.play(clip, .{ .start_frame = 1 }));
    try t.expectError(error.InvalidPan, c.play(clip, .{ .pan = 2 }));
    try t.expectError(error.InvalidGain, c.play(clip, .{ .gain = std.math.nan(f32) }));
    const first = try c.play(clip, .{ .loop = true });
    c.next_voice = std.math.maxInt(u32);
    const last = try c.play(clip, .{ .loop = true });
    const wrapped = try c.play(clip, .{ .loop = true });
    try t.expectEqual(0, first);
    try t.expectEqual(std.math.maxInt(u32), last);
    try t.expectEqual(1, wrapped);
    _ = try c.play(clip, .{});
    try t.expectError(error.VoiceCapacity, c.play(clip, .{}));
}

test "oversized chunks equal separate calls with ramps, no allocations after init" {
    var failing = t.FailingAllocator.init(t.allocator, .{});
    var a = try Small.Shared.init(failing.allocator(), config);
    defer a.deinit();
    var b = try Small.Shared.init(failing.allocator(), config);
    defer b.deinit();
    failing.fail_index = failing.alloc_index;
    var ca: Small.Control = .{ .shared = &a };
    var cb: Small.Control = .{ .shared = &b };
    var ra: Small.Renderer = .{ .shared = &a };
    var rb: Small.Renderer = .{ .shared = &b };
    for ([_]*Small.Control{ &ca, &cb }) |c| {
        const clip = try c.addClip(.{ .planes = &.{&.{ 1, 2, 3 }}, .frames = 3, .sample_rate = 48000 });
        const id = try c.play(clip, .{ .loop = true });
        try c.setGain(id, 0.25, 0);
        try c.setMasterGain(0.5);
    }
    var whole: [11]f32 = undefined;
    var split: [11]f32 = undefined;
    ra.render(&.{&whole}, 11);
    rb.render(&.{split[0..4]}, 4);
    rb.render(&.{split[4..8]}, 4);
    rb.render(&.{split[8..11]}, 3);
    try t.expectEqualSlices(f32, &whole, &split);
    try t.expectEqualSlices(u32, a.voices.items(.position), b.voices.items(.position));
    try t.expect(!failing.has_induced_failure);
}

test "two threads issue play/stop and deliver exactly one finished per instance" {
    const Harness = struct {
        const count = 10000;
        shared: Small.Shared,
        done: std.atomic.Value(bool) = .init(false),
        valid: bool = true,
        seen: [count]bool = @splat(false),
        received: usize = 0,
        fn poll(self: *@This(), c: *Small.Control) void {
            var buffer: [8]m.Event = undefined;
            for (c.pollEvents(&buffer)) |event| switch (event) {
                .finished => |id| {
                    if (id >= count) {
                        self.valid = false;
                        continue;
                    }
                    if (self.seen[id]) self.valid = false;
                    self.seen[id] = true;
                    self.received += 1;
                },
                else => {},
            };
        }
        fn produce(self: *@This()) void {
            var c: Small.Control = .{ .shared = &self.shared };
            const clip = c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 }) catch {
                self.valid = false;
                self.done.store(true, .release);
                return;
            };
            for (0..count) |_| {
                const id = while (true) {
                    const value = c.play(clip, .{ .loop = true }) catch |err| {
                        if (err != error.CommandQueueFull and err != error.VoiceCapacity) {
                            self.valid = false;
                            self.done.store(true, .release);
                            return;
                        }
                        self.poll(&c);
                        std.atomic.spinLoopHint();
                        continue;
                    };
                    break value;
                };
                while (true) {
                    c.stop(id) catch |err| {
                        if (err != error.CommandQueueFull) {
                            self.valid = false;
                            self.done.store(true, .release);
                            return;
                        }
                        self.poll(&c);
                        std.atomic.spinLoopHint();
                        continue;
                    };
                    break;
                }
                self.poll(&c);
            }
            while (self.received < count) {
                self.poll(&c);
                std.atomic.spinLoopHint();
            }
            self.done.store(true, .release);
        }
        fn consume(self: *@This()) void {
            var r: Small.Renderer = .{ .shared = &self.shared };
            var out: [4]f32 = undefined;
            while (!self.done.load(.acquire)) r.render(&.{&out}, 4);
        }
    };
    var h: Harness = .{ .shared = try Small.Shared.init(t.allocator, config) };
    defer h.shared.deinit();
    const consumer = try std.Thread.spawn(.{}, Harness.consume, .{&h});
    errdefer {
        h.done.store(true, .release);
        consumer.join();
    }
    const producer = try std.Thread.spawn(.{}, Harness.produce, .{&h});
    producer.join();
    consumer.join();
    try t.expect(h.valid);
    try t.expectEqual(Harness.count, h.received);
    for (h.seen) |seen| try t.expect(seen);
}

fn allocateMixer(allocator: std.mem.Allocator) m.Error!void {
    var shared = try Small.Shared.init(allocator, config);
    defer shared.deinit();
}

test "initialization unwinds every allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, allocateMixer, .{});
    try t.expectError(error.InvalidConfig, Small.Shared.init(t.allocator, .{ .output_channels = 9 }));
    try t.expectError(error.InvalidConfig, Small.Shared.init(t.allocator, .{ .sample_rate = 0 }));
    try t.expectError(error.InvalidConfig, Small.Shared.init(t.allocator, .{ .max_frames = 0 }));
}

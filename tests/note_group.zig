const std = @import("std");
const m = @import("lenore-audio").mixer;
const t = std.testing;
const instant: m.Instrument = .{ .waveform = .{ .triangle = .{ .stepped = false } }, .gain = 1, .envelope = .{ .attack = 0, .decay = 0, .sustain = 1, .release = 0 } };

test "grouped oscillator and sample stay silent until one commit timestamp" {
    var fail = t.FailingAllocator.init(t.allocator, .{});
    var s = try m.Shared.init(fail.allocator(), .{ .output_channels = 1, .voice_capacity = 4 });
    defer s.deinit();
    fail.fail_index = fail.alloc_index;
    var c: m.Control = .{ .shared = &s };
    var r: m.Renderer = .{ .shared = &s };
    const clip = try c.addClip(.{ .planes = &.{&.{1}}, .frames = 1, .sample_rate = 48000 });
    try c.beginNotes(2);
    const first = try c.noteOn(instant, 100, 127, 0, 0, null);
    var out: [8]f32 = undefined;
    r.render(&.{&out}, out.len);
    for (out) |v| try t.expectEqual(0, v);
    const second = try c.sampleOn(.{ .clip = clip, .root_frequency = 100, .loop = .{ .start = 0, .end = 1 } }, instant.envelope, 0.5, 100, 127, 0, 0, null);
    r.render(&.{&out}, out.len);
    for (out) |v| try t.expectEqual(0, v);
    try c.endNotes(18, false);
    r.render(&.{&out}, out.len);
    try t.expectEqual(0, out[0]);
    try t.expectEqual(0, out[1]);
    try t.expectEqual(-0.5, out[2]);
    try t.expectEqual(18, s.notes.items(.start_at)[0]);
    try t.expectEqual(18, s.samples.items(.note)[0].start_at);
    try c.noteOff(first, null);
    try c.noteOff(second, null);
    r.render(&.{&out}, out.len);
    try t.expectEqual(0, s.notes.len);
    try t.expectEqual(0, s.samples.len);
    try t.expect(!fail.has_induced_failure);
}

test "group preflight and partial cancellation preserve reservations and completions" {
    const Tiny = m.Mixer(.{ .command_capacity = 4, .event_capacity = 1 });
    var s = try Tiny.Shared.init(t.allocator, .{ .output_channels = 1, .voice_capacity = 3 });
    defer s.deinit();
    var c: Tiny.Control = .{ .shared = &s };
    var r: Tiny.Renderer = .{ .shared = &s };
    try t.expectError(error.InvalidConfig, c.beginNotes(0));
    try t.expectError(error.InvalidConfig, c.beginNotes(4));
    try c.setMasterGain(1);
    try c.setMasterGain(1);
    try t.expectError(error.CommandQueueFull, c.beginNotes(2));
    var out: [8]f32 = undefined;
    r.render(&.{&out}, out.len);
    try c.beginNotes(3);
    const id = try c.noteOn(instant, 100, 127, 0, 8, null);
    try t.expectError(error.InvalidFrequency, c.noteOn(instant, 0, 127, 0, 8, null));
    r.render(&.{&out}, out.len);
    try c.endNotes(8, true);
    r.render(&.{&out}, out.len);
    for (out) |v| try t.expectEqual(0, v);
    var buffer: [8]m.Event = undefined;
    _ = c.pollEvents(&buffer);
    r.render(&.{&out}, out.len);
    var finished = false;
    for (c.pollEvents(&buffer)) |e| switch (e) {
        .finished => |v| {
            try t.expectEqual(id, v);
            finished = true;
        },
        else => {},
    };
    try t.expect(finished);
    _ = try c.noteOn(instant, 100, 127, 0, 32, null);
    try t.expectError(error.VoiceCapacity, c.beginNotes(3));
}

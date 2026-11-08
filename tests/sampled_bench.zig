const std = @import("std");
const m = @import("lenore-audio").mixer;

test "ReleaseFast 32 sampled and pulse voices three runs" {
    if (@import("builtin").mode != .fast) return error.SkipZigTest;
    var data: [4096]f32 = undefined;
    for (&data, 0..) |*value, i| value.* = @floatCast(@sin(2 * std.math.pi * @as(f64, @floatFromInt(i)) / data.len));
    for (0..3) |run| for (0..3) |mode| {
        var shared = try m.Shared.init(std.testing.allocator, .{ .voice_capacity = 32, .clip_capacity = 1, .output_channels = if (mode == 2) 2 else 1 });
        defer shared.deinit();
        var control: m.Control = .{ .shared = &shared };
        var renderer: m.Renderer = .{ .shared = &shared };
        const clip = try control.addClip(.{ .planes = if (mode == 2) &.{ &data, &data } else &.{&data}, .frames = data.len, .sample_rate = 48000 });
        const envelope: m.synth.Envelope = .{ .attack = 0, .decay = 10, .sustain = 0.3 };
        for (0..32) |i| {
            const hz = 110 + 13 * @as(f64, @floatFromInt(i));
            if (mode != 0) {
                _ = try control.sampleOn(.{ .clip = clip, .root_frequency = 48000.0 / 4096.0, .loop = .{ .start = 0, .end = data.len } }, envelope, 0.2, hz, 100, 0, 0, null);
            } else _ = try control.noteOn(.{ .waveform = .{ .pulse = 0.5 }, .envelope = envelope }, hz, 100, 0, 0, null);
        }
        var out: [256]f32 = undefined;
        var right: [256]f32 = undefined;
        const planes = [_][]f32{ &out, &right };
        const output = planes[0..if (mode == 2) @as(usize, 2) else 1];
        for (0..128) |_| renderer.render(output, out.len);
        const start = std.Io.Clock.awake.now(std.testing.io);
        var checksum: f64 = 0;
        const blocks = 8192;
        for (0..blocks) |_| {
            renderer.render(output, out.len);
            checksum += out[127];
        }
        const elapsed = start.durationTo(std.Io.Clock.awake.now(std.testing.io));
        std.debug.print("run {d} {s}: {d:.3} ns/output frame, checksum {d:.6}\n", .{ run + 1, if (mode == 2) "stereo sampled" else if (mode == 1) "mono sampled" else "pulse", @as(f64, @floatFromInt(elapsed.nanoseconds)) / (blocks * out.len), checksum });
    };
}

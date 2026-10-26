const std = @import("std");
const m = @import("lenore-audio").mixer;

pub fn main(init: std.process.Init) m.Error!void {
    for ([_]m.synth.Waveform{ .{ .pulse = 0.5 }, .sine }) |waveform| {
        var shared = try m.Shared.init(init.gpa, .{ .voice_capacity = 32, .clip_capacity = 1, .output_channels = 1 });
        defer shared.deinit();
        var control: m.Control = .{ .shared = &shared };
        var renderer: m.Renderer = .{ .shared = &shared };
        for (0..32) |i| {
            _ = try control.noteOn(.{ .waveform = waveform, .envelope = .{ .attack = 0, .decay = 10, .sustain = 0.3 } }, 110 + 13 * @as(f64, @floatFromInt(i)), 100, 0, 0, null);
        }
        var out: [256]f32 = undefined;
        for (0..128) |_| renderer.render(&.{&out}, out.len);
        const start = std.Io.Clock.awake.now(init.io);
        var checksum: f64 = 0;
        const blocks = 8192;
        for (0..blocks) |_| {
            renderer.render(&.{&out}, out.len);
            checksum += out[127];
        }
        const elapsed = start.durationTo(std.Io.Clock.awake.now(init.io));
        std.debug.print("{s}: {d:.3} ns/output sample, checksum {d:.6}\n", .{ @tagName(waveform), @as(f64, @floatFromInt(elapsed.nanoseconds)) / (blocks * out.len), checksum });
    }
}

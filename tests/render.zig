const std = @import("std");
const audio = @import("lenore-audio");

test "queued strike, scoped planar render, filter and offline float WAV" {
    var bank = try audio.modal.Bank.init(std.testing.allocator, 1, 48000);
    defer bank.deinit();
    try bank.setMode(0, 1000, 0.01, 0.5);
    var commands: audio.Ring(f32, 4) = .{};
    try std.testing.expect(commands.push(1));
    var plane: [256]f32 = @splat(0);
    {
        const previous = audio.denormal.enter();
        defer audio.denormal.restore(previous);
        while (commands.pop()) |scale| try bank.strike(scale, &.{1}, &.{0});
        bank.render(&plane);
        var filter: audio.biquad.State = .{};
        const coefficients = try audio.biquad.Coefficients.init(.low_pass, 48000, 6000, 0.707, 0);
        filter.process(coefficients, &plane);
    }
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try audio.wav.write(&writer, .float32, 48000, &.{&plane});
    const description = try audio.wav.read(writer.buffered());
    var decoded: [256]f32 = undefined;
    try std.testing.expectEqual(256, try description.decode(0, &.{&decoded}));
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&plane), std.mem.sliceAsBytes(&decoded));
}

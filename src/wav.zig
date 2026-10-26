const std = @import("std");

// Microsoft Learn, WAVEFORMATEX: Members (nBlockAlign, cbSize), Remarks;
// WAVEFORMATEXTENSIBLE: Members (valid bits, SubFormat), Remarks (channel mask).
// https://learn.microsoft.com/windows/win32/api/mmreg/ns-mmreg-waveformatex
// https://learn.microsoft.com/windows/win32/api/mmreg/ns-mmreg-waveformatextensible
// Microsoft Multimedia Programming Interface and Data Specifications 1.0,
// RIFF/WAVE sections (pp. 56-65), and New Multimedia Data Types and Data
// Techniques revision 3, WAVE sections (pp. 12-22), specify chunks and padding:
// https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/WAVE.html
pub const Encoding = enum { pcm16, float32 };
pub const ReadError = error{
    TruncatedHeader,
    InvalidHeader,
    RiffSizePastEnd,
    TruncatedChunkHeader,
    ChunkSizePastEnd,
    MissingPadding,
    MissingFormat,
    MissingData,
    DuplicateChunk,
    InvalidFormat,
    UnsupportedFormat,
    ZeroChannels,
    InvalidSampleRate,
    InvalidBlockAlign,
    InvalidByteRate,
    InvalidDataSize,
    InvalidChannelMask,
};
pub const DecodeError = error{ InvalidPlanes, FrameOutOfRange };
pub const WriteError = error{ InvalidPlanes, InvalidSampleRate, SizeOverflow, InvalidSample, WriteFailed };
const guid_tail = [_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 };

// Construct with read; keep the descriptor unchanged and its backing bytes
// alive. Decoding borrows the data, allocates nothing, and preserves file order.
pub const Description = struct {
    channels: u16,
    sample_rate: u32,
    bits: u16,
    valid_bits: u16,
    channel_mask: u32,
    block_align: u16,
    is_float: bool,
    data: []const u8,

    pub fn frames(self: Description) usize {
        return self.data.len / self.block_align;
    }

    // Writes as many frames as fit, returning the count. Output planes must be
    // equally sized, disjoint and not alias the source bytes. No partial writes
    // on argument errors. IEEE payloads, including NaN bits, pass unchanged.
    pub fn decode(self: Description, start: usize, planes: []const []f32) DecodeError!usize {
        if (planes.len != self.channels) return error.InvalidPlanes;
        const capacity = planes[0].len;
        for (planes) |plane| if (plane.len != capacity) return error.InvalidPlanes;
        if (start > self.frames()) return error.FrameOutOfRange;
        const count = @min(capacity, self.frames() - start);
        const bytes = self.bits / 8;
        // start+frame is below frames; channel*bytes is below block_align.
        // All offsets therefore fit the validated data slice without overflow.
        for (0..count) |frame| {
            for (planes, 0..) |plane, channel| {
                const offset = (start + frame) * self.block_align + channel * bytes;
                const source = self.data[offset..][0..bytes];
                plane[frame] = if (self.is_float)
                    @bitCast(std.mem.readInt(u32, source[0..4], .little))
                else switch (self.bits) {
                    16 => @as(f32, @floatFromInt(std.mem.readInt(i16, source[0..2], .little))) / 32768,
                    24 => @as(f32, @floatFromInt(std.mem.readInt(i24, source[0..3], .little))) / 8388608,
                    32 => @as(f32, @floatFromInt(std.mem.readInt(i32, source[0..4], .little))) / 2147483648,
                    // Only read constructs descriptors; its bit-depth check
                    // excludes every other value before returning one.
                    else => unreachable,
                };
            }
        }
        return count;
    }
};

fn format(bytes: []const u8) ReadError!Description {
    if (bytes.len < 16) return error.InvalidFormat;
    var tag = std.mem.readInt(u16, bytes[0..2], .little);
    const channels = std.mem.readInt(u16, bytes[2..4], .little);
    if (channels == 0) return error.ZeroChannels;
    const rate = std.mem.readInt(u32, bytes[4..8], .little);
    if (rate == 0) return error.InvalidSampleRate;
    const byte_rate = std.mem.readInt(u32, bytes[8..12], .little);
    const align_bytes = std.mem.readInt(u16, bytes[12..14], .little);
    const bits = std.mem.readInt(u16, bytes[14..16], .little);
    var valid_bits = bits;
    var channel_mask: u32 = 0;
    // Leniency: non-PCM layouts document cbSize, but readers accept its
    // absence for IEEE float (tag 3) with a plain 16-byte fmt chunk.
    if (tag != 1 and !(tag == 3 and bytes.len == 16)) {
        if (bytes.len < 18) return error.InvalidFormat;
        const extension = std.mem.readInt(u16, bytes[16..18], .little);
        if (extension > bytes.len - 18) return error.InvalidFormat;
        if (tag == 0xfffe) {
            if (extension < 22) return error.InvalidFormat;
            valid_bits = std.mem.readInt(u16, bytes[18..20], .little);
            if (valid_bits == 0 or valid_bits > bits) return error.InvalidFormat;
            channel_mask = std.mem.readInt(u32, bytes[20..24], .little);
            if (channel_mask != 0 and @popCount(channel_mask) != channels) return error.InvalidChannelMask;
            if (!std.mem.eql(u8, bytes[26..40], &guid_tail)) return error.UnsupportedFormat;
            tag = std.mem.readInt(u16, bytes[24..26], .little);
        }
    }
    if (tag != 1 and tag != 3) return error.UnsupportedFormat;
    if (tag == 3 and (bits != 32 or valid_bits != 32)) return error.UnsupportedFormat;
    if (tag == 1 and bits != 16 and bits != 24 and bits != 32) return error.UnsupportedFormat;
    // u16 channels * at most four bytes fits u32, even on malformed input.
    const expected_align = @as(u32, channels) * (bits / 8);
    if (expected_align != align_bytes) return error.InvalidBlockAlign;
    // Widen before multiplying: both operands originate in bounded integers.
    if (@as(u64, rate) * align_bytes != byte_rate) return error.InvalidByteRate;
    return .{
        .channels = channels,
        .sample_rate = rate,
        .bits = bits,
        .valid_bits = valid_bits,
        .channel_mask = channel_mask,
        .block_align = align_bytes,
        .is_float = tag == 3,
        .data = &.{},
    };
}

// Trailing bytes outside RIFF are ignored. Duplicate fmt/data are rejected;
// chunks may appear in either order. Every bound uses remaining size before
// addition, including the odd-byte pad. No safety assertion depends on input.
pub fn read(bytes: []const u8) ReadError!Description {
    if (bytes.len < 12) return error.TruncatedHeader;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidHeader;
    const size = std.mem.readInt(u32, bytes[4..8], .little);
    if (size < 4) return error.InvalidHeader;
    if (size > bytes.len - 8) return error.RiffSizePastEnd;
    const end = @as(usize, size) + 8;
    var position: usize = 12;
    var description: ?Description = null;
    var data: ?[]const u8 = null;
    while (position < end) {
        if (end - position < 8) return error.TruncatedChunkHeader;
        const header = bytes[position..][0..8];
        position += 8;
        const length = std.mem.readInt(u32, header[4..8], .little);
        if (length > end - position) return error.ChunkSizePastEnd;
        const chunk = bytes[position..][0..length];
        if (std.mem.eql(u8, header[0..4], "fmt ")) {
            if (description != null) return error.DuplicateChunk;
            description = try format(chunk);
        } else if (std.mem.eql(u8, header[0..4], "data")) {
            if (data != null) return error.DuplicateChunk;
            data = chunk;
        }
        position += length;
        if (length & 1 != 0) {
            if (position == end) return error.MissingPadding;
            position += 1;
        }
    }
    var result = description orelse return error.MissingFormat;
    result.data = data orelse return error.MissingData;
    if (result.data.len % result.block_align != 0) return error.InvalidDataSize;
    return result;
}

fn integer(writer: *std.Io.Writer, comptime T: type, value: T) std.Io.Writer.Error!void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try writer.writeAll(&bytes);
}

// Offline only: std.Io.Writer.writeAll may invoke a caller-provided sink.
// PCM rounds to nearest, clips to [-32768,32767], and rejects nonfinite input.
// Float stores exact f32 bits. More than two channels use extensible fmt with
// mask zero (unspecified speaker assignment). Float includes a fact chunk.
pub fn write(writer: *std.Io.Writer, encoding: Encoding, sample_rate: u32, planes: []const []const f32) WriteError!void {
    if (planes.len == 0 or planes.len > std.math.maxInt(u16)) return error.InvalidPlanes;
    if (sample_rate == 0) return error.InvalidSampleRate;
    const count = planes[0].len;
    for (planes) |plane| {
        if (plane.len != count) return error.InvalidPlanes;
        if (encoding == .pcm16) for (plane) |value| {
            if (!std.math.isFinite(value)) return error.InvalidSample;
        };
    }
    const sample_bytes: u16 = if (encoding == .pcm16) 2 else 4;
    const align_size = planes.len * sample_bytes;
    if (align_size > std.math.maxInt(u16)) return error.SizeOverflow;
    const byte_rate = @as(u64, sample_rate) * align_size;
    if (byte_rate > std.math.maxInt(u32)) return error.SizeOverflow;
    const extended = planes.len > 2;
    const fmt_size: u32 = if (extended) 40 else if (encoding == .float32) 18 else 16;
    const fact_size: u32 = if (encoding == .float32) 12 else 0;
    const overhead = 4 + 8 + fmt_size + fact_size + 8;
    if (count > (std.math.maxInt(u32) - overhead) / align_size) return error.SizeOverflow;
    // Above divisions bound every subsequent narrowing and multiplication.
    const data_size: u32 = @intCast(count * align_size);
    const tag: u16 = if (encoding == .pcm16) 1 else 3;
    try writer.writeAll("RIFF");
    try integer(writer, u32, overhead + data_size);
    try writer.writeAll("WAVEfmt ");
    try integer(writer, u32, fmt_size);
    try integer(writer, u16, if (extended) 0xfffe else tag);
    try integer(writer, u16, @intCast(planes.len));
    try integer(writer, u32, sample_rate);
    try integer(writer, u32, @intCast(byte_rate));
    try integer(writer, u16, @intCast(align_size));
    try integer(writer, u16, sample_bytes * 8);
    if (extended) {
        try integer(writer, u16, 22);
        try integer(writer, u16, sample_bytes * 8);
        try integer(writer, u32, 0);
        try integer(writer, u16, tag);
        try writer.writeAll(&guid_tail);
    } else if (encoding == .float32) try integer(writer, u16, 0);
    if (encoding == .float32) {
        try writer.writeAll("fact");
        try integer(writer, u32, 4);
        try integer(writer, u32, @intCast(count));
    }
    try writer.writeAll("data");
    try integer(writer, u32, data_size);
    for (0..count) |frame| {
        for (planes) |plane| {
            switch (encoding) {
                .float32 => try integer(writer, u32, @bitCast(plane[frame])),
                .pcm16 => {
                    const scaled = @round(@max(-1, @min(1, plane[frame])) * 32768);
                    const sample: i16 = @intFromFloat(@max(-32768, @min(32767, scaled)));
                    try integer(writer, i16, sample);
                },
            }
        }
    }
}

test "float payload bits and PCM16 round trips, interleaving and partial decode" {
    const left = [_]f32{ -1, -0.5, -0.0, 0, 0.1, 0.5, 1 };
    const right = [_]f32{ 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7 };
    for ([_]Encoding{ .float32, .pcm16 }) |encoding| {
        var buffer: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try write(&writer, encoding, 48000, &.{ &left, &right });
        const description = try read(writer.buffered());
        try std.testing.expectEqual(7, description.frames());
        try std.testing.expectEqual(48000, description.sample_rate);
        var a: [7]f32 = undefined;
        var b: [7]f32 = undefined;
        try std.testing.expectEqual(7, try description.decode(0, &.{ &a, &b }));
        for ([_][]const f32{ &left, &right }, [_][]const f32{ &a, &b }) |source, decoded| {
            if (encoding == .float32) {
                try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(source), std.mem.sliceAsBytes(decoded));
            } else for (source, decoded) |x, y| try std.testing.expectApproxEqAbs(x, y, 1.0 / 32768.0);
        }
        var tail: [9]f32 = @splat(42);
        var other = tail;
        try std.testing.expectEqual(2, try description.decode(5, &.{ &tail, &other }));
        try std.testing.expectEqual(42, tail[2]);
        try std.testing.expectEqual(0, try description.decode(7, &.{ &tail, &other }));
        try std.testing.expectError(error.FrameOutOfRange, description.decode(8, &.{ &tail, &other }));
        try std.testing.expectError(error.InvalidPlanes, description.decode(0, &.{&tail}));
        try std.testing.expectError(error.InvalidPlanes, description.decode(0, &.{ &tail, other[0..1] }));
    }
    const special = [_]f32{ @bitCast(@as(u32, 0x7fc12345)), std.math.inf(f32), @bitCast(@as(u32, 1)) };
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try write(&writer, .float32, 48000, &.{&special});
    const description = try read(writer.buffered());
    var decoded: [3]f32 = undefined;
    _ = try description.decode(0, &.{&decoded});
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&special), std.mem.sliceAsBytes(&decoded));
}

// Fixture helper uses the production writer; subsequent independent mutations
// exercise wire layouts and parser validation rather than writer assumptions.
fn fixture(buffer: []u8) WriteError![]u8 {
    var writer = std.Io.Writer.fixed(buffer);
    try write(&writer, .pcm16, 48000, &.{&.{ -1, 0, 0.5, 1 }});
    return writer.buffered();
}

test "odd unknown chunks, trailing bytes and data before format" {
    var buffer: [128]u8 = undefined;
    const original = try fixture(&buffer);
    var reordered: [128]u8 = undefined;
    @memcpy(reordered[0..12], original[0..12]);
    @memcpy(reordered[12..28], original[36..52]);
    @memcpy(reordered[28..52], original[12..36]);
    @memcpy(reordered[52..62], "JUNK\x01\x00\x00\x00x\x00");
    std.mem.writeInt(u32, reordered[4..8], 54, .little);
    const description = try read(reordered[0..70]);
    try std.testing.expectEqual(4, description.frames());
    var decoded: [4]f32 = undefined;
    _ = try description.decode(0, &.{&decoded});
    try std.testing.expectEqual(@as(f32, -1), decoded[0]);
}

test "malformed WAV table returns explicit errors" {
    const Case = struct { offset: usize, value: u32, width: enum { word, dword }, err: ReadError };
    const cases = [_]Case{
        .{ .offset = 4, .value = 0xffffffff, .width = .dword, .err = error.RiffSizePastEnd },
        .{ .offset = 16, .value = 0xffffffff, .width = .dword, .err = error.ChunkSizePastEnd },
        .{ .offset = 22, .value = 0, .width = .word, .err = error.ZeroChannels },
        .{ .offset = 24, .value = 0, .width = .dword, .err = error.InvalidSampleRate },
        .{ .offset = 32, .value = 4, .width = .word, .err = error.InvalidBlockAlign },
        .{ .offset = 22, .value = 65535, .width = .word, .err = error.InvalidBlockAlign },
        .{ .offset = 28, .value = 1, .width = .dword, .err = error.InvalidByteRate },
        .{ .offset = 40, .value = 7, .width = .dword, .err = error.InvalidDataSize },
        .{ .offset = 20, .value = 42, .width = .word, .err = error.InvalidFormat },
        .{ .offset = 34, .value = 8, .width = .word, .err = error.UnsupportedFormat },
        .{ .offset = 16, .value = 14, .width = .dword, .err = error.InvalidFormat },
    };
    for (cases) |case| {
        var buffer: [128]u8 = undefined;
        const bytes = try fixture(&buffer);
        switch (case.width) {
            .word => std.mem.writeInt(u16, bytes[case.offset..][0..2], @intCast(case.value), .little),
            .dword => std.mem.writeInt(u32, bytes[case.offset..][0..4], case.value, .little),
        }
        try std.testing.expectError(case.err, read(bytes));
    }
    var buffer: [128]u8 = undefined;
    const bytes = try fixture(&buffer);
    for (0..12) |length| try std.testing.expectError(error.TruncatedHeader, read(bytes[0..length]));
    bytes[0] = 'X';
    try std.testing.expectError(error.InvalidHeader, read(bytes));
    bytes[0] = 'R';
    std.mem.writeInt(u32, bytes[4..8], 3, .little);
    try std.testing.expectError(error.InvalidHeader, read(bytes));
    std.mem.writeInt(u32, bytes[4..8], 5, .little);
    try std.testing.expectError(error.TruncatedChunkHeader, read(bytes));
    std.mem.writeInt(u32, bytes[4..8], 4, .little);
    try std.testing.expectError(error.MissingFormat, read(bytes));
    std.mem.writeInt(u32, bytes[4..8], 28, .little);
    try std.testing.expectError(error.MissingData, read(bytes));
    std.mem.writeInt(u32, bytes[4..8], 43, .little);
    std.mem.writeInt(u32, bytes[40..44], 7, .little);
    try std.testing.expectError(error.MissingPadding, read(bytes[0..51]));
}

test "PCM24/32 signed decoding and extensible PCM/float GUIDs" {
    for ([_]u16{ 16, 24, 32 }) |bits| {
        // Hand-built mono PCM fixture: negative full scale, zero, half scale.
        var buffer: [80]u8 = @splat(0);
        const width = bits / 8;
        const data_length: u32 = 3 * @as(u32, width);
        const pad = data_length & 1;
        @memcpy(buffer[0..4], "RIFF");
        std.mem.writeInt(u32, buffer[4..8], 36 + data_length + pad, .little);
        @memcpy(buffer[8..16], "WAVEfmt ");
        std.mem.writeInt(u32, buffer[16..20], 16, .little);
        std.mem.writeInt(u16, buffer[20..22], 1, .little);
        std.mem.writeInt(u16, buffer[22..24], 1, .little);
        std.mem.writeInt(u32, buffer[24..28], 48000, .little);
        std.mem.writeInt(u32, buffer[28..32], 48000 * @as(u32, width), .little);
        std.mem.writeInt(u16, buffer[32..34], width, .little);
        std.mem.writeInt(u16, buffer[34..36], bits, .little);
        @memcpy(buffer[36..40], "data");
        std.mem.writeInt(u32, buffer[40..44], data_length, .little);
        buffer[44 + width - 1] = 0x80;
        buffer[44 + 3 * width - 1] = 0x40;
        const description = try read(buffer[0 .. 44 + data_length + pad]);
        var out: [3]f32 = undefined;
        _ = try description.decode(0, &.{&out});
        try std.testing.expectEqualSlices(f32, &.{ -1, 0, 0.5 }, &out);
    }
    for ([_]Encoding{ .pcm16, .float32 }) |encoding| {
        var buffer: [256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        try write(&writer, encoding, 48000, &.{ &.{0.25}, &.{-0.5}, &.{0.75} });
        const bytes = writer.buffered();
        const description = try read(bytes);
        try std.testing.expectEqual(3, description.channels);
        var a: [1]f32 = undefined;
        var b: [1]f32 = undefined;
        var c: [1]f32 = undefined;
        _ = try description.decode(0, &.{ &a, &b, &c });
        try std.testing.expectEqual(@as(f32, 0.25), a[0]);
        try std.testing.expectEqual(@as(f32, -0.5), b[0]);
        try std.testing.expectEqual(@as(f32, 0.75), c[0]);
        // Reduced valid precision is left aligned in the PCM container.
        if (encoding == .pcm16) {
            std.mem.writeInt(u16, bytes[38..40], 12, .little);
            _ = try read(bytes);
        }
        std.mem.writeInt(u32, bytes[40..44], 7, .little);
        try std.testing.expectEqual(7, (try read(bytes)).channel_mask);
        std.mem.writeInt(u32, bytes[40..44], 1, .little);
        try std.testing.expectError(error.InvalidChannelMask, read(bytes));
        std.mem.writeInt(u32, bytes[40..44], 0, .little);
        bytes[59] ^= 1;
        try std.testing.expectError(error.UnsupportedFormat, read(bytes));
        bytes[59] ^= 1;
        std.mem.writeInt(u16, bytes[36..38], 21, .little);
        try std.testing.expectError(error.InvalidFormat, read(bytes));
        std.mem.writeInt(u16, bytes[36..38], 65535, .little);
        try std.testing.expectError(error.InvalidFormat, read(bytes));
    }
}

test "writer validation, clipping, empty data, sink failure and duplicate chunks" {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try std.testing.expectError(error.InvalidPlanes, write(&writer, .pcm16, 48000, &.{}));
    try std.testing.expectError(error.InvalidPlanes, write(&writer, .pcm16, 48000, &.{ &.{1}, &.{} }));
    try std.testing.expectError(error.InvalidSampleRate, write(&writer, .pcm16, 0, &.{&.{}}));
    try std.testing.expectError(error.SizeOverflow, write(&writer, .float32, 0xffffffff, &.{&.{}}));
    try std.testing.expectError(error.InvalidSample, write(&writer, .pcm16, 48000, &.{&.{std.math.nan(f32)}}));
    try std.testing.expectEqual(0, writer.buffered().len);
    try write(&writer, .pcm16, 48000, &.{&.{ -2, 2 }});
    const description = try read(writer.buffered());
    var decoded: [2]f32 = undefined;
    _ = try description.decode(0, &.{&decoded});
    try std.testing.expectEqual(@as(f32, -1), decoded[0]);
    try std.testing.expectEqual(@as(f32, 32767.0 / 32768.0), decoded[1]);
    writer = std.Io.Writer.fixed(&buffer);
    try write(&writer, .float32, 48000, &.{&.{}});
    try std.testing.expectEqual(0, (try read(writer.buffered())).frames());
    var small: [4]u8 = undefined;
    var failing = std.Io.Writer.fixed(&small);
    try std.testing.expectError(error.WriteFailed, write(&failing, .pcm16, 48000, &.{&.{1}}));
    const bytes = try fixture(&buffer);
    @memcpy(buffer[52..76], bytes[12..36]);
    std.mem.writeInt(u32, buffer[4..8], 68, .little);
    try std.testing.expectError(error.DuplicateChunk, read(buffer[0..76]));
    @memcpy(buffer[52..68], bytes[36..52]);
    std.mem.writeInt(u32, buffer[4..8], 60, .little);
    try std.testing.expectError(error.DuplicateChunk, read(buffer[0..68]));
}

test "IEEE float accepts a hand-built 16-byte format without cbSize" {
    var bytes = "RIFF\x2c\x00\x00\x00WAVEfmt \x10\x00\x00\x00".* ++
        "\x03\x00\x01\x00\x80\xbb\x00\x00\x00\xee\x02\x00\x04\x00\x20\x00".* ++
        "data\x08\x00\x00\x00\x00\x00\x80\xbf\x00\x00\x00\x3f".*;
    const description = try read(&bytes);
    try std.testing.expect(description.is_float);
    var decoded: [2]f32 = undefined;
    try std.testing.expectEqual(2, try description.decode(0, &.{&decoded}));
    try std.testing.expectEqualSlices(f32, &.{ -1, 0.5 }, &decoded);
    std.mem.writeInt(u16, bytes[20..22], 0xfffe, .little);
    try std.testing.expectError(error.InvalidFormat, read(&bytes));
    std.mem.writeInt(u16, bytes[20..22], 3, .little);
    std.mem.writeInt(u32, bytes[16..20], 17, .little);
    try std.testing.expectError(error.InvalidFormat, read(&bytes));
}

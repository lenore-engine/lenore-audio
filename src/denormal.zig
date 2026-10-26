const std = @import("std");
const arch = @import("builtin").target.cpu.arch;

pub const Control = switch (arch) {
    .x86_64 => u32,
    .aarch64 => u64,
    else => @compileError("denormal scope supports only x86_64 and aarch64"),
};

// Intel SDM vol. 1, 10.2.3.1/figure 10-3 (underflow mask bit 11),
// 10.2.3.3 (FTZ bit 15), 10.2.3.4 (DAZ bit 6).
// Arm ARM DDI 0487A.k, C5.2.8 FPCR (FZ bit 24); ARMv9-A SME
// supplement DDI 0616, E3.2.7 also specifies AH/FIZ interaction.
// Arm alternate handling (AH) is cleared while scoped so FZ also covers
// inputs. On x86 underflow is masked because FTZ requires it. The caller
// restores the exact MXCSR/FPCR value on the same thread. Arm FPSR is separate.
const mask: Control = switch (arch) {
    .x86_64 => (1 << 15) | (1 << 6),
    .aarch64 => 1 << 24,
    else => unreachable,
};

fn read() Control {
    return switch (arch) {
        .x86_64 => blk: {
            var value: u32 = undefined;
            asm volatile ("stmxcsr (%%rax)"
                :
                : [address] "{rax}" (&value),
                : .{ .memory = true });
            break :blk value;
        },
        .aarch64 => asm volatile ("mrs %[value], fpcr"
            : [value] "=r" (-> u64),
            :
            : .{ .memory = true }),
        else => unreachable,
    };
}

pub fn enter() Control {
    const previous = read();
    restore(switch (arch) {
        .x86_64 => previous | mask | (1 << 11),
        .aarch64 => (previous | mask) & ~@as(Control, 1 << 1),
        else => unreachable,
    });
    return previous;
}

pub fn restore(previous: Control) void {
    switch (arch) {
        .x86_64 => asm volatile ("ldmxcsr (%%rax)"
            :
            : [address] "{rax}" (&previous),
            : .{ .memory = true }),
        .aarch64 => asm volatile ("msr fpcr, %[value]"
            :
            : [value] "r" (previous),
            : .{ .memory = true }),
        else => unreachable,
    }
}

// Explicit arithmetic instructions make the test independent of constant
// folding, CSE across scope changes, and the compiler's fixed FP assumptions.
noinline fn multiply(a: f32, b: f32) f32 {
    return switch (arch) {
        .x86_64 => blk: {
            var result = a;
            asm volatile ("mulss %[b], %[a]"
                : [a] "+x" (result),
                : [b] "x" (b),
                : .{ .memory = true });
            break :blk result;
        },
        .aarch64 => asm volatile ("fmul s0, s0, s1"
            : [result] "={s0}" (-> f32),
            : [a] "{s0}" (a),
              [b] "{s1}" (b),
            : .{ .memory = true }),
        else => unreachable,
    };
}

test "subnormal arithmetic and nested scopes restore the calling thread" {
    const original = read();
    defer restore(original);
    restore(original & ~mask);
    const tiny: f32 = @bitCast(@as(u32, 0x00400000));
    try std.testing.expectEqual(@as(u32, 0x00200000), @as(u32, @bitCast(multiply(tiny, 0.5))));
    const outside = read();
    const previous = enter();
    try std.testing.expectEqual(outside, previous);
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(multiply(tiny, 0.5))));
    // Also test underflow from normal inputs, independently of DAZ.
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(multiply(@bitCast(@as(u32, 0x00800000)), 0.25))));
    const nested = enter();
    restore(nested);
    try std.testing.expectEqual(nested, read());
    restore(previous);
    try std.testing.expectEqual(outside, read());
    try std.testing.expectEqual(@as(u32, 0x00200000), @as(u32, @bitCast(multiply(tiny, 0.5))));
}

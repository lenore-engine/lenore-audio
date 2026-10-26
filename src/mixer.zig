const std = @import("std");
const Ring = @import("ring.zig").Ring;
const denormal = @import("denormal.zig");

pub const synth = @import("synth.zig");
pub const Instrument = synth.Instrument;

pub const max_channels = 8;
pub const ClipId = struct { slot: usize, generation: u64 };
pub const VoiceId = u32;
// Main owns every plane and the plane slice. Keep both immutable until the
// matching clip_released is polled, or until the renderer has been shut down.
pub const Clip = struct { planes: []const []const f32, frames: u32, sample_rate: u32 };
pub const PlayOptions = struct { gain: f32 = 1, pan: f32 = 0, loop: bool = false, start_frame: u32 = 0, start_at: ?u64 = null };
pub const Config = struct {
    sample_rate: u32 = 48000,
    output_channels: usize = 2,
    max_frames: u32 = 256,
    voice_capacity: usize = 64,
    clip_capacity: usize = 64,
};
// Ring capacities determine their types; the remaining configuration is runtime.
pub const Queues = struct { command_capacity: usize = 256, event_capacity: usize = 256 };
pub const Error = error{
    OutOfMemory,
    InvalidConfig,
    InvalidClip,
    UnknownClip,
    ClipCapacity,
    SampleRateMismatch,
    UnsupportedChannels,
    InvalidGain,
    InvalidPan,
    InvalidStartFrame,
    InvalidFrequency,
    InvalidDuty,
    InvalidEnvelope,
    InvalidPitchEnvelope,
    InvalidVelocity,
    InvalidReleaseFrame,
    VoiceCapacity,
    UnknownVoice,
    CommandQueueFull,
};
pub const Event = union(enum) {
    finished: VoiceId,
    clip_released: ClipId,
    peak: struct { channel: usize, value: f32 },
};
const Gains = [max_channels]f32;
const Voice = struct {
    id: VoiceId,
    clip: ClipId,
    position: u32,
    start_at: u64,
    loop: bool,
    current: Gains,
    target: Gains,
};
const NoteVoice = struct {
    id: VoiceId,
    instrument: Instrument,
    step: f64,
    values: Gains,
    start_at: u64,
    release_at: ?u64,
    oscillator: synth.Oscillator = .{},
    contour: synth.Contour = .{},
    coefficients: synth.Contour.Coefficients,
    pitch_offset: f64,
    pitch_multiplier: f64,
};
const Command = union(enum) {
    publish: ClipId,
    release: ClipId,
    play: Voice,
    stop: VoiceId,
    note: NoteVoice,
    note_off: struct { id: VoiceId, at: ?u64 },
    stop_all,
    gain: struct { id: VoiceId, values: Gains },
    master: f32,
};
const ClipState = struct { generation: u64 = 0, state: enum { free, live, releasing } = .free };

fn same(a: ClipId, b: ClipId) bool {
    return a.slot == b.slot and a.generation == b.generation;
}

fn gains(channels: usize, gain: f32, pan: f32) Error!Gains {
    if (!std.math.isFinite(gain) or gain < 0) return error.InvalidGain;
    if (!std.math.isFinite(pan) or pan < -1 or pan > 1) return error.InvalidPan;
    var result: Gains = @splat(gain);
    if (channels == 2) {
        // Equal power: cos(theta), sin(theta), theta=(pan+1)*pi/4.
        // Squared gains sum to gain^2, preserving mono power across the pan.
        const angle = (pan + 1) * (std.math.pi / 4.0);
        result[0] = gain * @cos(angle);
        result[1] = gain * @sin(angle);
        // Exact endpoint silence avoids a residual from f32 pi rounding.
        if (pan == -1) result[1] = 0;
        if (pan == 1) result[0] = 0;
    }
    return result;
}

pub fn Mixer(comptime queues: Queues) type {
    return struct {
        const Family = @This();
        // Caller keeps Shared alive and unmoved while either endpoint exists.
        // Only rings, atomic diagnostics and published immutable clip slots
        // cross threads.
        pub const Shared = struct {
            allocator: std.mem.Allocator,
            config: Config,
            commands: Ring(Command, queues.command_capacity) = .{},
            events: Ring(Event, queues.event_capacity) = .{},
            clips: []Clip,
            clip_states: []ClipState,
            reservations: []?VoiceId,
            voices: std.MultiArrayList(Voice),
            notes: std.MultiArrayList(NoteVoice),
            rendered_frames: std.atomic.Value(u64) = .init(0),
            late: std.atomic.Value(u64) = .init(0),
            pending: []Event,

            pub fn init(allocator: std.mem.Allocator, config: Config) Error!@This() {
                if (config.sample_rate == 0 or config.output_channels == 0 or
                    config.output_channels > max_channels or config.max_frames == 0 or
                    config.voice_capacity == 0 or config.voice_capacity >= std.math.maxInt(u32) or config.clip_capacity == 0)
                    return error.InvalidConfig;
                const pending_count = std.math.add(usize, config.voice_capacity, config.clip_capacity) catch return error.InvalidConfig;
                const clips = try allocator.alloc(Clip, config.clip_capacity);
                errdefer allocator.free(clips);
                const states = try allocator.alloc(ClipState, config.clip_capacity);
                errdefer allocator.free(states);
                @memset(states, .{});
                const reservations = try allocator.alloc(?VoiceId, config.voice_capacity);
                errdefer allocator.free(reservations);
                @memset(reservations, null);
                var voices = try std.MultiArrayList(Voice).initCapacity(allocator, config.voice_capacity);
                errdefer voices.deinit(allocator);
                var notes = try std.MultiArrayList(NoteVoice).initCapacity(allocator, config.voice_capacity);
                errdefer notes.deinit(allocator);
                const pending = try allocator.alloc(Event, pending_count);
                return .{ .allocator = allocator, .config = config, .clips = clips, .clip_states = states, .reservations = reservations, .voices = voices, .notes = notes, .pending = pending };
            }

            // Stop/join the audio thread before deinit. No clip memory is freed.
            pub fn deinit(self: *@This()) void {
                self.allocator.free(self.pending);
                self.notes.deinit(self.allocator);
                self.voices.deinit(self.allocator);
                self.allocator.free(self.reservations);
                self.allocator.free(self.clip_states);
                self.allocator.free(self.clips);
                self.* = undefined;
            }
        };

        // Single main-thread endpoint. Clip states and voice reservations are
        // never read by Renderer, even though Shared owns their allocation.
        pub const Control = struct {
            shared: *Family.Shared,
            next_voice: VoiceId = 0,

            fn send(self: *@This(), command: Command) Error!void {
                if (!self.shared.commands.push(command)) return error.CommandQueueFull;
            }

            fn clip(self: *@This(), id: ClipId) Error!Clip {
                if (id.slot >= self.shared.clip_states.len) return error.UnknownClip;
                const state = self.shared.clip_states[id.slot];
                if (state.state != .live or state.generation != id.generation) return error.UnknownClip;
                return self.shared.clips[id.slot];
            }

            pub fn addClip(self: *@This(), value: Clip) Error!ClipId {
                if (value.frames == 0 or value.sample_rate == 0 or value.planes.len == 0) return error.InvalidClip;
                for (value.planes) |plane| if (plane.len < value.frames) return error.InvalidClip;
                for (self.shared.clip_states, 0..) |*state, i| {
                    if (state.state != .free) continue;
                    const id: ClipId = .{ .slot = i, .generation = state.generation +% 1 };
                    self.shared.clips[i] = value;
                    // Ring release/acquire publishes this immutable table slot
                    // before Renderer observes publish or a subsequent play.
                    try self.send(.{ .publish = id });
                    state.* = .{ .generation = id.generation, .state = .live };
                    return id;
                }
                return error.ClipCapacity;
            }

            // Returns after enqueue. Only pollEvents' acknowledgement permits
            // freeing the caller's planes and reusing this table slot.
            pub fn releaseClip(self: *@This(), id: ClipId) Error!void {
                _ = try self.clip(id);
                try self.send(.{ .release = id });
                self.shared.clip_states[id.slot].state = .releasing;
            }

            fn reserved(self: *@This(), id: VoiceId) bool {
                for (self.shared.reservations) |entry| if (entry == id) return true;
                return false;
            }

            pub fn play(self: *@This(), id: ClipId, options: PlayOptions) Error!VoiceId {
                const value = try self.clip(id);
                const config = self.shared.config;
                if (value.sample_rate != config.sample_rate) return error.SampleRateMismatch;
                if (value.planes.len != 1 and value.planes.len != config.output_channels) return error.UnsupportedChannels;
                if (options.start_frame >= value.frames) return error.InvalidStartFrame;
                const values = try gains(config.output_channels, options.gain, options.pan);
                for (self.shared.reservations) |*entry| {
                    if (entry.* != null) continue;
                    // A loop may live across u32 wrap. Skip reserved instances,
                    // including finished events not yet polled. With fewer than
                    // 2^32 reservations a free number always exists.
                    var candidate = self.next_voice;
                    while (self.reserved(candidate)) candidate +%= 1;
                    try self.send(.{ .play = .{ .id = candidate, .clip = id, .position = options.start_frame, .start_at = options.start_at orelse self.renderedFrames(), .loop = options.loop, .current = values, .target = values } });
                    entry.* = candidate;
                    self.next_voice = candidate +% 1;
                    return candidate;
                }
                return error.VoiceCapacity;
            }

            // Renderer release-publishes completed frames; acquire observes a
            // monotonic device timeline, including all chunks of a render call.
            pub fn renderedFrames(self: *const @This()) u64 {
                return self.shared.rendered_frames.load(.acquire);
            }
            pub fn lateCount(self: *const @This()) u64 {
                return self.shared.late.load(.acquire);
            }
            pub fn sampleRate(self: *const @This()) u32 {
                return self.shared.config.sample_rate;
            }
            pub fn noteOn(self: *@This(), instrument: Instrument, frequency_hz: f64, velocity: u7, pan: f32, start_at: u64, release_at: ?u64) Error!VoiceId {
                const rate: f64 = @floatFromInt(self.sampleRate());
                if (!std.math.isFinite(frequency_hz) or frequency_hz <= 0 or frequency_hz >= rate / 2) return error.InvalidFrequency;
                if (velocity == 0) return error.InvalidVelocity;
                if (release_at) |at| if (at <= start_at) return error.InvalidReleaseFrame;
                switch (instrument.waveform) {
                    .pulse => |duty| if (duty != 0.125 and duty != 0.25 and duty != 0.5 and duty != 0.75) return error.InvalidDuty,
                    else => {},
                }
                const e = instrument.envelope;
                for ([_]f64{ e.attack, e.decay, e.release }) |time| if (!std.math.isFinite(time) or time < 0) return error.InvalidEnvelope;
                if (!std.math.isFinite(e.sustain) or e.sustain < 0 or e.sustain > 1) return error.InvalidEnvelope;
                const dt = 1 / rate;
                var pitch_offset: f64 = 0;
                var pitch_multiplier: f64 = 0;
                if (instrument.pitch_envelope) |pitch| {
                    if (!std.math.isFinite(pitch.start_ratio) or pitch.start_ratio <= 0 or
                        !std.math.isFinite(pitch.time_constant) or pitch.time_constant < 0) return error.InvalidPitchEnvelope;
                    if (pitch.time_constant > 0) {
                        if (frequency_hz >= (rate / 2) / @max(1, pitch.start_ratio)) return error.InvalidFrequency;
                        pitch_offset = (frequency_hz / rate) * (pitch.start_ratio - 1);
                        pitch_multiplier = @exp(-dt / pitch.time_constant);
                    }
                }
                _ = try gains(self.shared.config.output_channels, instrument.gain, pan);
                const values = try gains(self.shared.config.output_channels, instrument.gain * synth.velocityGain(velocity), pan);
                for (self.shared.reservations) |*entry| {
                    if (entry.* != null) continue;
                    var candidate = self.next_voice;
                    while (self.reserved(candidate)) candidate +%= 1;
                    try self.send(.{ .note = .{
                        .id = candidate,
                        .instrument = instrument,
                        .step = frequency_hz / rate,
                        .values = values,
                        .start_at = start_at,
                        .release_at = release_at,
                        .coefficients = synth.Contour.Coefficients.init(e, dt),
                        .pitch_offset = pitch_offset,
                        .pitch_multiplier = pitch_multiplier,
                    } });
                    entry.* = candidate;
                    self.next_voice = candidate +% 1;
                    return candidate;
                }
                return error.VoiceCapacity;
            }
            pub fn noteOff(self: *@This(), id: VoiceId, at: ?u64) Error!void {
                if (!self.reserved(id)) return error.UnknownVoice;
                try self.send(.{ .note_off = .{ .id = id, .at = at } });
            }
            pub fn stopAll(self: *@This()) Error!void {
                try self.send(.stop_all);
            }

            pub fn stop(self: *@This(), id: VoiceId) Error!void {
                if (!self.reserved(id)) return error.UnknownVoice;
                try self.send(.{ .stop = id });
            }

            pub fn setGain(self: *@This(), id: VoiceId, gain: f32, pan: f32) Error!void {
                if (!self.reserved(id)) return error.UnknownVoice;
                try self.send(.{ .gain = .{ .id = id, .values = try gains(self.shared.config.output_channels, gain, pan) } });
            }

            pub fn setMasterGain(self: *@This(), gain: f32) Error!void {
                if (!std.math.isFinite(gain) or gain < 0) return error.InvalidGain;
                try self.send(.{ .master = gain });
            }

            pub fn pollEvents(self: *@This(), buffer: []Event) []Event {
                var count: usize = 0;
                while (count < buffer.len) {
                    const event = self.shared.events.pop() orelse break;
                    switch (event) {
                        .finished => |id| for (self.shared.reservations) |*entry| {
                            if (entry.* == id) {
                                entry.* = null;
                                break;
                            }
                        },
                        .clip_released => |id| self.shared.clip_states[id.slot].state = .free,
                        .peak => {},
                    }
                    buffer[count] = event;
                    count += 1;
                }
                return buffer[0..count];
            }
        };

        // Single audio-thread endpoint; each active pool is a dense SoA.
        pub const Renderer = struct {
            shared: *Family.Shared,
            pending_head: usize = 0,
            pending_count: usize = 0,
            frame: u64 = 0,
            master_current: f32 = 1,
            master_target: f32 = 1,

            fn emit(self: *@This(), event: Event) void {
                // Each reliable event consumes one main-thread reservation,
                // held until polling. Thus voices+clips bounds pending events,
                // even if meters fill the event ring and main stops polling.
                std.debug.assert(self.pending_count < self.shared.pending.len);
                const index = (self.pending_head + self.pending_count) % self.shared.pending.len;
                self.shared.pending[index] = event;
                self.pending_count += 1;
            }

            fn flush(self: *@This()) void {
                // Snapshot count bounds work even while main polls concurrently.
                const count = self.pending_count;
                for (0..count) |_| {
                    if (!self.shared.events.push(self.shared.pending[self.pending_head])) break;
                    self.pending_head = (self.pending_head + 1) % self.shared.pending.len;
                    self.pending_count -= 1;
                }
            }

            fn finish(self: *@This(), index: usize) void {
                self.emit(.{ .finished = self.shared.voices.items(.id)[index] });
                self.shared.voices.swapRemove(index);
            }

            fn finishNote(self: *@This(), index: usize) void {
                self.emit(.{ .finished = self.shared.notes.items(.id)[index] });
                self.shared.notes.swapRemove(index);
            }
            fn timestamp(self: *@This(), at: u64) u64 {
                if (at >= self.frame) return at;
                _ = self.shared.late.fetchAdd(1, .release);
                return self.frame;
            }
            fn releaseNotes(self: *@This(), id: ?VoiceId, at: u64) void {
                for (self.shared.notes.items(.id), 0..) |live, i| {
                    if (id == null or live == id.?) {
                        const old = self.shared.notes.items(.release_at)[i];
                        self.shared.notes.items(.release_at)[i] = if (old) |value| @min(value, at) else at;
                    }
                }
            }

            fn commands(self: *@This()) void {
                for (0..queues.command_capacity) |_| {
                    const command = self.shared.commands.pop() orelse break;
                    switch (command) {
                        // Ring acquire makes the main thread's clip-table write
                        // visible here and to every subsequent play command.
                        .publish => {},
                        .play => |value| {
                            var voice = value;
                            voice.start_at = self.timestamp(voice.start_at);
                            self.shared.voices.appendAssumeCapacity(voice);
                        },
                        .note => |value| {
                            var voice = value;
                            voice.start_at = self.timestamp(voice.start_at);
                            if (voice.release_at) |at| voice.release_at = self.timestamp(at);
                            self.shared.notes.appendAssumeCapacity(voice);
                        },
                        .note_off => |off| self.releaseNotes(off.id, if (off.at) |at| self.timestamp(at) else self.frame),
                        .stop_all => {
                            while (self.shared.voices.len > 0) self.finish(self.shared.voices.len - 1);
                            // Pending notes are cancelled; sounding notes release.
                            var i: usize = 0;
                            while (i < self.shared.notes.len) {
                                if (self.shared.notes.items(.start_at)[i] >= self.frame) self.finishNote(i) else {
                                    self.shared.notes.items(.release_at)[i] = self.frame;
                                    i += 1;
                                }
                            }
                        },
                        .release => |id| {
                            var i: usize = 0;
                            while (i < self.shared.voices.len) {
                                if (same(self.shared.voices.items(.clip)[i], id)) self.finish(i) else i += 1;
                            }
                            self.emit(.{ .clip_released = id });
                        },
                        .stop => |id| {
                            self.releaseNotes(id, self.frame);
                            for (self.shared.voices.items(.id), 0..) |live, i| {
                                if (live == id) {
                                    self.finish(i);
                                    break;
                                }
                            }
                        },
                        .gain => |change| {
                            for (self.shared.notes.items(.id), 0..) |live, i| {
                                if (live == change.id) self.shared.notes.items(.values)[i] = change.values;
                            }
                            for (self.shared.voices.items(.id), 0..) |live, i| {
                                if (live == change.id) {
                                    self.shared.voices.items(.target)[i] = change.values;
                                    break;
                                }
                            }
                        },
                        .master => |value| self.master_target = value,
                    }
                }
            }

            // Plane count and lengths are caller contracts, as is disjointness
            // from clip storage. Chunk views use caller buffers directly, so no
            // intermediate sample scratch or callback allocation is necessary.
            pub fn render(self: *@This(), planes: []const []f32, frames: u32) void {
                const previous = denormal.enter();
                defer denormal.restore(previous);
                std.debug.assert(planes.len == self.shared.config.output_channels);
                for (planes) |plane| std.debug.assert(plane.len >= frames);
                self.commands();
                for (planes) |plane| @memset(plane[0..frames], 0);
                var offset: u32 = 0;
                while (offset < frames) {
                    const count = @min(frames - offset, self.shared.config.max_frames);
                    var chunk: [max_channels][]f32 = undefined;
                    for (planes, 0..) |plane, c| chunk[c] = plane[offset..][0..count];
                    self.mix(chunk[0..planes.len], count);
                    offset += count;
                    self.frame +|= count;
                }
                self.shared.rendered_frames.store(self.frame, .release);
                self.flush();
                // Meters are droppable. Reliable pending events always go first;
                // peaks describe this entire call, including all its chunks.
                if (self.pending_count == 0) for (planes, 0..) |plane, c| {
                    var peak: f32 = 0;
                    for (plane[0..frames]) |sample| peak = @max(peak, @abs(sample));
                    _ = self.shared.events.push(.{ .peak = .{ .channel = c, .value = peak } });
                };
            }

            fn mixNotes(self: *@This(), planes: []const []f32, frames: u32) void {
                var i: usize = 0;
                while (i < self.shared.notes.len) {
                    var voice = self.shared.notes.get(i);
                    var ended = false;
                    for (0..frames) |f| {
                        const now = self.frame +| f;
                        if (voice.release_at) |at| if (now >= at) {
                            if (now < voice.start_at) {
                                ended = true;
                                break;
                            }
                            voice.contour.release();
                        };
                        if (now < voice.start_at) continue;
                        const level = voice.contour.sample(voice.instrument.envelope, voice.coefficients);
                        if (voice.contour.stage == .release and level < synth.release_floor) {
                            ended = true;
                            break;
                        }
                        const value: f32 = @floatCast(voice.oscillator.sample(voice.instrument.waveform, voice.step + voice.pitch_offset) * level);
                        voice.pitch_offset *= voice.pitch_multiplier;
                        for (planes, 0..) |plane, c| plane[f] += value * voice.values[c];
                    }
                    self.shared.notes.set(i, voice);
                    if (ended) self.finishNote(i) else i += 1;
                }
            }

            fn mix(self: *@This(), planes: []const []f32, frames: u32) void {
                var v: usize = 0;
                while (v < self.shared.voices.len) {
                    const hot = self.shared.voices.slice();
                    const id = hot.items(.clip)[v];
                    const value = self.shared.clips[id.slot];
                    var position = hot.items(.position)[v];
                    const current = hot.items(.current)[v];
                    const target = hot.items(.target)[v];
                    var ended = false;
                    for (0..frames) |f| {
                        if (self.frame +| f < hot.items(.start_at)[v]) continue;
                        // First sample advances 1/N; last reaches target exactly.
                        // Starting a voice uses its target immediately. Changes
                        // ramp over one processing block, also under chunking.
                        const t = @as(f32, @floatFromInt(f + 1)) / @as(f32, @floatFromInt(frames));
                        for (planes, 0..) |plane, c| {
                            const source = if (value.planes.len == 1) 0 else c;
                            const gain = if (f + 1 == frames) target[c] else current[c] + (target[c] - current[c]) * t;
                            plane[f] += value.planes[source][position] * gain;
                        }
                        position += 1;
                        if (position == value.frames) {
                            if (hot.items(.loop)[v]) position = 0 else {
                                ended = true;
                                break;
                            }
                        }
                    }
                    hot.items(.position)[v] = position;
                    hot.items(.current)[v] = target;
                    if (ended) self.finish(v) else v += 1;
                }
                self.mixNotes(planes, frames);
                for (0..frames) |f| {
                    const t = @as(f32, @floatFromInt(f + 1)) / @as(f32, @floatFromInt(frames));
                    const gain = if (f + 1 == frames) self.master_target else self.master_current + (self.master_target - self.master_current) * t;
                    for (planes) |plane| plane[f] *= gain;
                }
                self.master_current = self.master_target;
            }
        };
    };
}

pub const Default = Mixer(.{});
pub const Shared = Default.Shared;
pub const Control = Default.Control;
pub const Renderer = Default.Renderer;

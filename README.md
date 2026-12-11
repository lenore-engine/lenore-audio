# lenore-audio

Audio has a deadline graphics does not. A late frame is a stutter. A late audio buffer is a click every listener hears, and the thread that fills it, the audio server's realtime thread, must never allocate, lock or wait. Most audio bugs come from sharing data across that boundary. `lenore-audio` divides ownership along it explicitly: the game's thread owns every clip and every decision, the audio thread owns rendering, and the only things that cross between them are fixed-size messages in lock-free rings.

It is part of [Lenore](https://github.com/lenore-engine/lenore), and it has no sibling dependency and no OS code. The engine wires the renderer to `lenore-platform`'s audio output. Here it is DSP and a mixer: pure functions over sample planes, tested on the host.

---

## Two endpoints

```zig
const audio = @import("lenore-audio");

var shared: audio.mixer.Shared = try .init(gpa, .{ .sample_rate = 48000, .output_channels = 2 });
defer shared.deinit();
var control: audio.mixer.Control = .{ .shared = &shared };    // the game's thread
var renderer: audio.mixer.Renderer = .{ .shared = &shared };  // the audio thread: renderer.render(planes, frames)
```

`Control` is the game's single endpoint. It adds and releases clips, plays them and starts synthesized notes, and polls events. `Renderer` runs inside the output callback and fills each block. Between them there are two single-producer, single-consumer rings, commands one way and events the other, whose capacities are compile-time parameters of `Mixer(.{ ... })`. The rings carry values only: a pointer copied through one would leave its lifetime outside the queue's publication protocol.

The caller's sample memory follows one rule. A clip's planes belong to the caller and must stay unchanged until the mixer reports `clip_released` through `pollEvents`. The mixer never frees them, and the audio thread never sees a clip that is still being written.

A group of notes that must start together, a chord or a drum hit with layers, is a transaction. `beginNotes` reserves room for the whole group before any note is published, so a group either starts complete or does not start.

---

## The primitives

| File | Holds | Reference |
| --- | --- | --- |
| `biquad` | all seven cookbook filters in transposed direct form II, one state per plane, coefficients shareable | RBJ, W3C Audio EQ Cookbook (2021) |
| `modal` | a bank of decaying resonant modes, vectorized across modes, with silent modes skipped | |
| `synth` | oscillators, envelopes and pitch contours for chip-style instruments, with drum presets as starting points | |
| `ring` | the single-producer, single-consumer queue the mixer is built on | |
| `denormal` | flush-to-zero and denormals-are-zero, scoped and restored exactly, on x86 and Arm | Intel SDM vol. 1; Arm ARM DDI 0487 |
| `wav` | reading PCM16 and float32 WAV, including `WAVE_FORMAT_EXTENSIBLE`, and writing them | Microsoft RIFF/WAVE specifications |

Where a file implements a specification, it cites the section next to the line that implements it.

Two decisions keep output bit-exact across block sizes. Filters use strict floating-point arithmetic, so the compiler cannot contract operations differently at block boundaries. Envelopes and decays work from absolute positions, so a render does not depend on how it is split into blocks. Denormal floats, which are far slower than normal ones on x86 and appear in every decaying tail, are avoided twice: tails end at a floor above the denormal range, and `denormal` scopes flush-to-zero for code that cannot guarantee that floor.

---

## Building

Zig 0.17.1. No C dependency.

```sh
zig build test
```

`zig build synth-bench` measures the cost of 32 active synth voices.

As a dependency:

```sh
zig fetch --save git+https://github.com/lenore-engine/lenore-audio
```

```zig
const audio = b.dependency("lenore_audio", .{ .target = target, .optimize = optimize });
module.addImport("lenore-audio", audio.module("lenore-audio"));
```

## Licence

BSD-3-Clause; see [`LICENSE`](LICENSE).

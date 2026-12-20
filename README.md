# triolet

A tempo-synced VST® 3 effect that forces incoming audio into a triplet groove.

triolet continuously records its input and, locked to the host transport,
replays the first third of each cycle three times. Straight eighth or sixteenth
patterns come out as rolling triplets. It is a single-purpose take on the
classic triplet-repeat effect: drop it on a track, automate Bypass for builds
and breaks, done.

## Parameters

| # | Name   | Range                    | Description                                            |
|---|--------|--------------------------|--------------------------------------------------------|
| 0 | Bypass | on / off                 | Standard host bypass. Click-free and safe to automate. |
| 1 | Depth  | 0–100 %                  | Wet/dry mix.                                           |
| 2 | Rate   | 1/2T, 1/4T, 1/8T, 1/16T  | Triplet rate: 3 hits per 4 / 2 / 1 / 0.5 beats.        |
| 3 | Smooth | 1–50 ms                  | Crossfade length at grain boundaries.                  |
| 4 | Style  | Repeat / Slow             | Repeat preserves pitch; Slow plays at 0.75× speed.     |
| 5 | Pitch  | −24–+24 st                | Shifts the wet signal; about +5 st restores Slow's pitch. |

There is no custom GUI; the host's generic parameter view is used.

## Download

Prebuilt `.vst3` bundles for Windows, macOS, and Linux are attached to
[GitHub Releases](../../releases).

## Building

Requires Zig 0.17.1.

```sh
zig build              # native shared library (debug)
zig build test         # unit tests
zig build integration  # dlopen harness driving the full VST 3 ABI
zig build benchmark    # worst-case realtime DSP throughput (built with optimize=fast)
zig build package      # .vst3 bundles for all targets (built with optimize=fast)
```

`zig build package` stages bundles under `zig-out/vst3/`:

```
windows-x86_64/triolet.vst3
macos-aarch64/triolet.vst3
macos-x86_64/triolet.vst3
linux-x86_64/triolet.vst3
```

macOS bundles are per-architecture (no universal binary yet) and unsigned; you
may need to ad-hoc codesign or clear quarantine.

## Installing

| OS      | Destination                            |
|---------|----------------------------------------|
| Windows | `C:\Program Files\Common Files\VST3\`  |
| macOS   | `~/Library/Audio/Plug-Ins/VST3/`       |
| Linux   | `~/.vst3/`                             |

## Design notes

- Repeat uses switched delay taps: `cycle = beats(rate)`, delay =
  `grain_index * cycle/3`, with equal-power crossfades on tap switches.
  Grain length equals the subdivision, so there is no resampling and no pitch
  shift.
- Slow reads the same ring buffer at 0.75× using linear interpolation. Three
  source subdivisions expand to fill a four-subdivision span, producing a
  triplet feel and a varispeed pitch drop of about five semitones. Cycle resets
  are crossfaded.
- Pitch applies stereo-aware, waveform-matched overlapping grains to either
  Style without changing its rhythmic motion. `0 st` bypasses pitch processing
  exactly; on Slow, approximately `+4.98 st` restores the input pitch. The
  intentionally wide ±24 st range can also be used for octave effects and more
  pronounced artifacts.
- `process()` is realtime-safe: no allocation, no locks. Parameters cross
  threads as atomics.
- Single-component design: one object implements both the processor and the
  controller.
- Interface layouts and IIDs are transcribed from Steinberg's
  [VST 3 C API header](https://github.com/steinbergmedia/vst3_c_api); no SDK
  code is compiled or linked. See [Third-party notices](THIRD_PARTY_NOTICES.md).

## License

[MIT](LICENSE)

Third-party material is covered by the licenses in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

VST is a registered trademark of Steinberg Media Technologies GmbH.

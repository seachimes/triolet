const std = @import("std");
const StereoRing = @import("ring_buffer.zig").StereoRing;
const pitch_dsp = @import("pitch.zig");

pub const max_sample_rate: f64 = 768_000.0;
const slow_playback_speed = 0.75;
const slow_delay_slope = 1.0 - slow_playback_speed;

pub const Transport = struct {
    playing: bool,
    tempo_valid: bool,
    tempo: f64,
    project_time_samples: i64,
    project_time_music_valid: bool = false,
    project_time_music: f64 = 0,
};

/// Map cycle position to delay: grain n (0..2) reads n*grain_len into the
/// past, so the first grain of each cycle keeps replaying.
pub fn delayForPosition(pos: f64, beat_len: f64) f64 {
    const grain = beat_len / 3.0;
    const pos_in_beat = @mod(pos, beat_len);
    const idx = @min(@floor(pos_in_beat / grain), 2.0);
    return @round(idx * grain);
}

const DelayTiming = struct {
    start_samples: f64,
    cycle_len: f64,
    cap: usize,

    fn delayAt(self: DelayTiming, sample_offset: usize) usize {
        return self.delayAtPhase(self.phaseAt(sample_offset));
    }

    fn delayAtPhase(self: DelayTiming, phase: f64) usize {
        return @min(@as(usize, @intFromFloat(delayForPosition(phase, self.cycle_len))), self.cap - 1);
    }

    fn phaseAt(self: DelayTiming, sample_offset: usize) f64 {
        const offset: f64 = @floatFromInt(sample_offset);
        return @mod(self.start_samples + offset, self.cycle_len);
    }
};

pub const TripletEngine = struct {
    sample_rate: f64,
    ring: StereoRing,
    cur_delay: usize,
    prev_delay: usize,
    fade_pos: usize,
    fade_total: usize, // length of the fade in progress
    fade_len: usize, // next fade length, from the Smooth parameter
    slow_last_phase: f64,
    slow_phase_valid: bool,
    slow_fade_pos: usize,
    slow_fade_total: usize,
    slow_old_delay: f64,
    style_mix: f32,
    style_initialized: bool,
    pitch_shifter: pitch_dsp.PitchShifter,
    mix: f32,

    /// Ring covers the worst-case delay: 1/2T at 20 BPM = 8 s, plus one
    /// sample so the maximum delay remains strictly smaller than the capacity.
    /// Not for the audio thread.
    pub fn init(alloc: std.mem.Allocator, sample_rate: f64) !TripletEngine {
        if (!std.math.isFinite(sample_rate) or sample_rate < 1.0 or sample_rate > max_sample_rate) {
            return error.InvalidSampleRate;
        }
        const cap = @as(usize, @intFromFloat(@ceil(sample_rate * 8.0))) + 1;
        var ring = try StereoRing.init(alloc, cap);
        errdefer ring.deinit(alloc);
        const pitch_shifter = try pitch_dsp.PitchShifter.init(alloc, sample_rate);
        var self: TripletEngine = .{
            .sample_rate = sample_rate,
            .ring = ring,
            .cur_delay = 0,
            .prev_delay = 0,
            .fade_pos = 0,
            .fade_total = @intFromFloat(@round(sample_rate * 0.005)),
            .fade_len = @intFromFloat(@round(sample_rate * 0.005)),
            .slow_last_phase = 0,
            .slow_phase_valid = false,
            .slow_fade_pos = 0,
            .slow_fade_total = 0,
            .slow_old_delay = 0,
            .style_mix = 0,
            .style_initialized = false,
            .pitch_shifter = pitch_shifter,
            .mix = 0,
        };
        self.reset();
        return self;
    }

    pub fn deinit(self: *TripletEngine, alloc: std.mem.Allocator) void {
        self.ring.deinit(alloc);
        self.pitch_shifter.deinit(alloc);
    }

    pub fn reset(self: *TripletEngine) void {
        self.ring.reset();
        self.cur_delay = 0;
        self.prev_delay = 0;
        self.fade_pos = self.fade_total; // marks fade finished
        self.slow_last_phase = 0;
        self.slow_phase_valid = false;
        self.slow_fade_pos = self.slow_fade_total;
        self.slow_old_delay = 0;
        self.style_mix = 0;
        self.style_initialized = false;
        self.pitch_shifter.reset();
        self.mix = 0;
    }

    fn delayTiming(self: *const TripletEngine, transport: Transport, cycle_beats: f64) DelayTiming {
        const samples_per_beat = self.sample_rate * 60.0 / transport.tempo;
        const cycle_len = samples_per_beat * cycle_beats;
        const start_samples = if (transport.project_time_music_valid and std.math.isFinite(transport.project_time_music))
            transport.project_time_music * samples_per_beat
        else
            @as(f64, @floatFromInt(transport.project_time_samples));
        return .{ .start_samples = start_samples, .cycle_len = cycle_len, .cap = self.ring.capacity() };
    }

    /// Realtime-safe; in/out may alias.
    pub fn process(
        self: *TripletEngine,
        in_l: []const f32,
        in_r: []const f32,
        out_l: []f32,
        out_r: []f32,
        transport: Transport,
        enabled: bool,
        depth: f32,
        style_slow: bool,
        pitch_semitones: f64,
        cycle_beats: f64,
        fade_seconds: f64,
    ) void {
        const n = in_l.len;
        const active = enabled and transport.playing and transport.tempo_valid and
            std.math.isFinite(transport.tempo) and transport.tempo > 0 and cycle_beats > 0;
        const target: f32 = if (active) std.math.clamp(depth, 0.0, 1.0) else 0.0;
        const mix_step: f32 = @floatCast(1.0 / (self.sample_rate * 0.005)); // 5 ms on/off ramp
        const timing = if (active) self.delayTiming(transport, cycle_beats) else null;
        self.fade_len = @max(1, @as(usize, @intFromFloat(@round(std.math.clamp(fade_seconds, 0.0, 0.5) * self.sample_rate))));
        const style_target: f32 = if (style_slow) 1.0 else 0.0;
        if (!self.style_initialized) {
            self.style_mix = style_target;
            self.style_initialized = true;
        }
        const style_step: f32 = 1.0 / @as(f32, @floatFromInt(self.fade_len));
        self.pitch_shifter.configure(pitch_semitones, self.fade_len);

        for (0..n) |i| {
            const dry_l = in_l[i];
            const dry_r = in_r[i];
            // write before read so delay 0 yields dry
            self.ring.write(dry_l, dry_r);
            const phase = if (active) timing.?.phaseAt(i) else 0;
            const pitch_frame = self.pitch_shifter.beginSample(active);

            if (active) {
                const wanted_delay = timing.?.delayAtPhase(phase);
                // Delay zero is the just-written sample. Larger delays require
                // that many previously received samples; use dry until ready.
                const d = if (wanted_delay <= self.ring.valid_samples) wanted_delay else 0;
                if (d != self.cur_delay) {
                    self.prev_delay = self.cur_delay;
                    self.cur_delay = d;
                    self.fade_pos = 0;
                    self.fade_total = self.fade_len;
                }
            } else if (self.cur_delay != 0) {
                self.prev_delay = self.cur_delay;
                self.cur_delay = 0;
                self.fade_pos = 0;
                self.fade_total = self.fade_len;
            }

            var repeat_l = self.ring.tapLeft(self.cur_delay);
            var repeat_r = self.ring.tapRight(self.cur_delay);
            if (self.fade_pos < self.fade_total) {
                const w: f32 = @as(f32, @floatFromInt(self.fade_pos)) / @as(f32, @floatFromInt(self.fade_total));
                const gi = @cos(w * std.math.pi / 2.0);
                const go = @sin(w * std.math.pi / 2.0);
                repeat_l = self.ring.tapLeft(self.prev_delay) * gi + repeat_l * go;
                repeat_r = self.ring.tapRight(self.prev_delay) * gi + repeat_r * go;
                self.fade_pos += 1;
            }

            var slow_l = dry_l;
            var slow_r = dry_r;
            if (active) {
                if (self.slow_phase_valid) {
                    const expected_phase = @mod(self.slow_last_phase + 1.0, timing.?.cycle_len);
                    if (phase < self.slow_last_phase or @abs(phase - expected_phase) > 0.5) {
                        self.slow_fade_pos = 0;
                        self.slow_fade_total = self.fade_len;
                        self.slow_old_delay = self.slow_last_phase * slow_delay_slope + slow_delay_slope;
                    }
                }
                self.slow_last_phase = phase;
                self.slow_phase_valid = true;

                if (self.style_mix > 0 or style_target > 0) {
                    // A delay increasing by 0.25 samples per output sample
                    // makes the read head advance at 0.75x, about five
                    // semitones down.
                    const delay = phase * slow_delay_slope;
                    slow_l = self.ring.linearLeft(dry_l, delay);
                    slow_r = self.ring.linearRight(dry_r, delay);
                    if (self.slow_fade_pos < self.slow_fade_total) {
                        const w: f32 = @as(f32, @floatFromInt(self.slow_fade_pos)) /
                            @as(f32, @floatFromInt(self.slow_fade_total));
                        const gi = @cos(w * std.math.pi / 2.0);
                        const go = @sin(w * std.math.pi / 2.0);
                        slow_l = self.ring.linearLeft(dry_l, self.slow_old_delay) * gi + slow_l * go;
                        slow_r = self.ring.linearRight(dry_r, self.slow_old_delay) * gi + slow_r * go;
                    }
                }
                if (self.slow_fade_pos < self.slow_fade_total) {
                    self.slow_old_delay += slow_delay_slope;
                    self.slow_fade_pos += 1;
                }

                const pitched_repeat = self.pitch_shifter.processPath(
                    &self.ring,
                    .repeat,
                    .{ .left = repeat_l, .right = repeat_r },
                    @floatFromInt(self.cur_delay),
                    1.0,
                    pitch_frame,
                    self.style_mix < 1 or style_target < 1,
                );
                repeat_l = pitched_repeat.left;
                repeat_r = pitched_repeat.right;
                const pitched_slow = self.pitch_shifter.processPath(
                    &self.ring,
                    .slow,
                    .{ .left = slow_l, .right = slow_r },
                    phase * slow_delay_slope,
                    slow_playback_speed,
                    pitch_frame,
                    self.style_mix > 0 or style_target > 0,
                );
                slow_l = pitched_slow.left;
                slow_r = pitched_slow.right;
            } else {
                self.slow_phase_valid = false;
            }
            self.pitch_shifter.endSample();

            if (self.style_mix < style_target) {
                self.style_mix = @min(self.style_mix + style_step, style_target);
            } else if (self.style_mix > style_target) {
                self.style_mix = @max(self.style_mix - style_step, style_target);
            }
            const wet_l = repeat_l + self.style_mix * (slow_l - repeat_l);
            const wet_r = repeat_r + self.style_mix * (slow_r - repeat_r);

            if (self.mix < target) {
                self.mix = @min(self.mix + mix_step, target);
            } else if (self.mix > target) {
                self.mix = @max(self.mix - mix_step, target);
            }

            out_l[i] = dry_l + self.mix * (wet_l - dry_l);
            out_r[i] = dry_r + self.mix * (wet_r - dry_r);
            self.ring.advance();
        }
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "delayForPosition maps beat phase to grain delay" {
    const beat: f64 = 24000; // 120bpm @ 48k
    try std.testing.expectEqual(@as(f64, 0), delayForPosition(0, beat));
    try std.testing.expectEqual(@as(f64, 0), delayForPosition(7999, beat));
    try std.testing.expectEqual(@as(f64, 8000), delayForPosition(8000, beat));
    try std.testing.expectEqual(@as(f64, 16000), delayForPosition(16001, beat));
    try std.testing.expectEqual(@as(f64, 0), delayForPosition(24000, beat)); // next beat
}

test "init rejects invalid sample rates" {
    for ([_]f64{ 0, 0.5, std.math.nan(f64), std.math.inf(f64), 768_001 }) |sample_rate| {
        try std.testing.expectError(error.InvalidSampleRate, TripletEngine.init(std.testing.allocator, sample_rate));
    }
}

test "ring covers maximum supported triplet delay without excess history" {
    const sample_rate = 48_000.0;
    var e = try TripletEngine.init(std.testing.allocator, sample_rate);
    defer e.deinit(std.testing.allocator);

    const longest_cycle = sample_rate * 60.0 / 20.0 * 4.0; // 1/2T at 20 BPM
    const maximum_delay = delayForPosition(longest_cycle - 1.0, longest_cycle);
    try std.testing.expect(maximum_delay < @as(f64, @floatFromInt(e.ring.capacity())));
    try std.testing.expectEqual(@as(usize, 384_001), e.ring.capacity());
}

test "musical project position keeps the grain phase across tempo changes" {
    var e = try TripletEngine.init(std.testing.allocator, 48_000);
    defer e.deinit(std.testing.allocator);

    var transport: Transport = .{
        .playing = true,
        .tempo_valid = true,
        .tempo = 120,
        .project_time_samples = 0,
        .project_time_music_valid = true,
        .project_time_music = 0.5,
    };
    try std.testing.expectEqual(@as(usize, 8_000), e.delayTiming(transport, 1.0).delayAt(0));

    transport.tempo = 60;
    try std.testing.expectEqual(@as(usize, 16_000), e.delayTiming(transport, 1.0).delayAt(0));

    transport.project_time_music_valid = false;
    try std.testing.expectEqual(@as(usize, 0), e.delayTiming(transport, 1.0).delayAt(0));
}

test "mid-cycle startup stays dry until the requested history exists" {
    var e = try TripletEngine.init(std.testing.allocator, 48_000);
    defer e.deinit(std.testing.allocator);

    var input: [64]f32 = undefined;
    var output_l: [64]f32 = undefined;
    var output_r: [64]f32 = undefined;
    for (&input, 0..) |*sample, i| sample.* = @floatFromInt(i + 1);
    const transport: Transport = .{
        .playing = true,
        .tempo_valid = true,
        .tempo = 120,
        .project_time_samples = 12_000,
        .project_time_music_valid = true,
        .project_time_music = 0.5,
    };

    e.process(&input, &input, &output_l, &output_r, transport, true, 1.0, false, 0, 1.0, 0.005);
    try std.testing.expectEqualSlices(f32, &input, &output_l);
    try std.testing.expectEqualSlices(f32, &input, &output_r);
    try std.testing.expectEqual(@as(usize, input.len), e.ring.valid_samples);
}

test "disabled is bit-exact passthrough" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    var in: [1024]f32 = undefined;
    var out: [1024]f32 = undefined;
    for (0..1024) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(&in, &in, &out, &out, t, false, 1.0, false, 0, 1.0, 0.005);
    for (0..1024) |i| try std.testing.expectEqual(in[i], out[i]);
}

test "enabled repeats first grain of the beat" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    const n = 24000; // one beat @120bpm 48k
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    for (0..n) |i| in[i] = @floatFromInt(i % 997);
    e.process(in, in, out, out, t, true, 1.0, false, 0, 1.0, 0.005);
    // grain 0 is passthrough (dry==wet even during the mix ramp)
    for (0..2000) |p| try std.testing.expectApproxEqAbs(in[p], out[p], 1e-4);
    // grain 1: past the 240-sample fade, expect in[p-8000]
    for (9000..15000) |p| try std.testing.expectApproxEqAbs(in[p - 8000], out[p], 1e-4);
    // grain 2: expect in[p-16000]
    for (17000..23000) |p| try std.testing.expectApproxEqAbs(in[p - 16000], out[p], 1e-4);
}

test "not playing falls back to passthrough" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    var in: [1024]f32 = undefined;
    var out: [1024]f32 = undefined;
    for (0..1024) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = false, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(&in, &in, &out, &out, t, true, 1.0, false, 0, 1.0, 0.005);
    for (0..1024) |i| try std.testing.expectEqual(in[i], out[i]);
}

test "adversarial: extreme tempos stay finite and bounded" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    var in: [512]f32 = undefined;
    var out: [512]f32 = undefined;
    for (0..512) |i| in[i] = @sin(@as(f32, @floatFromInt(i)) * 0.1);
    // Exercise a broad practical tempo range, plus tempo=0 for the
    // divide-by-zero guard.
    for ([_]f64{ 20, 60, 200, 999, 0 }) |bpm| {
        e.reset();
        var pos: i64 = 0;
        for (0..20) |_| {
            const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = bpm, .project_time_samples = pos };
            e.process(&in, &in, &out, &out, t, true, 1.0, false, 0, 1.0, 0.005);
            for (out) |v| {
                try std.testing.expect(std.math.isFinite(v));
                try std.testing.expect(@abs(v) <= 2.0); // <= ~1.41x input even mid-fade
            }
            pos += 512;
        }
    }
}

test "adversarial: NaN tempo is treated as inactive" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    var in: [256]f32 = undefined;
    var out: [256]f32 = undefined;
    for (0..256) |i| in[i] = @floatFromInt(i % 97);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = std.math.nan(f64), .project_time_samples = 0 };
    e.process(&in, &in, &out, &out, t, true, 1.0, false, 0, 1.0, 0.005);
    for (0..256) |i| try std.testing.expectEqual(in[i], out[i]); // mix stays 0
}

test "adversarial: negative project time (count-in) is safe" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    var in: [512]f32 = undefined;
    var out: [512]f32 = undefined;
    for (0..512) |i| in[i] = @floatFromInt(i % 97);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = -48000 };
    e.process(&in, &in, &out, &out, t, true, 1.0, false, 0, 1.0, 0.005);
    for (out) |v| try std.testing.expect(std.math.isFinite(v));
}

test "adversarial: in-place processing (in==out) matches out-of-place" {
    const alloc = std.testing.allocator;
    var e1 = try TripletEngine.init(alloc, 48000);
    defer e1.deinit(alloc);
    var e2 = try TripletEngine.init(alloc, 48000);
    defer e2.deinit(alloc);
    const n = 24000;
    const src = try alloc.alloc(f32, n);
    defer alloc.free(src);
    const inplace = try alloc.alloc(f32, n);
    defer alloc.free(inplace);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for (0..n) |i| {
        src[i] = @floatFromInt(i % 997);
        inplace[i] = src[i];
    }
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e1.process(src, src, out, out, t, true, 1.0, false, 0, 1.0, 0.005);
    e2.process(inplace, inplace, inplace, inplace, t, true, 1.0, false, 0, 1.0, 0.005); // in==out
    for (0..n) |i| try std.testing.expectEqual(out[i], inplace[i]);
}

test "rate 1/4T: grain spans two beats" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    const n = 48000; // one 2-beat cycle @120bpm 48k, grain = 16000
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for (0..n) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(in, in, out, out, t, true, 1.0, false, 0, 2.0, 0.005);
    for (18000..31000) |p| try std.testing.expectApproxEqAbs(in[p - 16000], out[p], 1e-4);
    for (34000..47000) |p| try std.testing.expectApproxEqAbs(in[p - 32000], out[p], 1e-4);
}

test "rate 1/16T: grain spans half beat" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    const n = 12000; // one half-beat cycle @120bpm 48k, grain = 4000
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for (0..n) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(in, in, out, out, t, true, 1.0, false, 0, 0.5, 0.005);
    for (5000..7800) |p| try std.testing.expectApproxEqAbs(in[p - 4000], out[p], 1e-4);
    for (9000..11800) |p| try std.testing.expectApproxEqAbs(in[p - 8000], out[p], 1e-4);
}

test "smooth widens the crossfade window" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    const n = 16000;
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for (0..n) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    // 20 ms fade = 960 samples: 300 past the boundary is still blending
    e.process(in, in, out, out, t, true, 1.0, false, 0, 1.0, 0.02);
    const p = 8300;
    try std.testing.expect(@abs(out[p] - in[p - 8000]) > 5.0); // not wet yet
    try std.testing.expect(@abs(out[p] - in[p]) > 5.0); // not dry either
    // past the fade, expect wet
    for (9200..15000) |q| try std.testing.expectApproxEqAbs(in[q - 8000], out[q], 1e-4);
}

test "rate 1/2T: grain spans four beats" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    const n = 96000; // one 4-beat cycle @120bpm 48k, grain = 32000
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for (0..n) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(in, in, out, out, t, true, 1.0, false, 0, 4.0, 0.005);
    for (34000..63000) |p| try std.testing.expectApproxEqAbs(in[p - 32000], out[p], 1e-4);
    for (66000..95000) |p| try std.testing.expectApproxEqAbs(in[p - 64000], out[p], 1e-4);
}

test "slow style reads the ring at three-quarter speed" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48_000);
    defer e.deinit(alloc);
    const n = 12_000;
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const out = try alloc.alloc(f32, n);
    defer alloc.free(out);
    for (0..n) |i| in[i] = @floatFromInt(i);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };

    e.process(in, in, out, out, t, true, 1.0, true, 0, 1.0, 0.005);

    // Before the first cycle reset, a ramp makes the fractional read position
    // directly observable: output sample p reads source sample speed*p.
    for (1000..11_000) |p| {
        const expected = @as(f32, @floatFromInt(p)) * slow_playback_speed;
        try std.testing.expectApproxEqAbs(expected, out[p], 1e-3);
    }
}

test "style changes are smoothed" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48_000);
    defer e.deinit(alloc);
    var in: [512]f32 = undefined;
    var out: [512]f32 = undefined;
    for (0..512) |i| in[i] = @floatFromInt(i);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 1000 };

    e.process(&in, &in, &out, &out, t, true, 1.0, false, 0, 1.0, 0.005);
    try std.testing.expectEqual(@as(f32, 0), e.style_mix);
    e.process(&in, &in, &out, &out, t, true, 1.0, true, 0, 1.0, 0.005);
    try std.testing.expect(e.style_mix > 0 and e.style_mix <= 1);
    for (out) |sample| try std.testing.expect(std.math.isFinite(sample));
}

test "positive pitch correction restores the slow style frequency" {
    const alloc = std.testing.allocator;
    var uncorrected = try TripletEngine.init(alloc, 48_000);
    defer uncorrected.deinit(alloc);
    var corrected = try TripletEngine.init(alloc, 48_000);
    defer corrected.deinit(alloc);
    const n = 24_000;
    const in = try alloc.alloc(f32, n);
    defer alloc.free(in);
    const slow_out = try alloc.alloc(f32, n);
    defer alloc.free(slow_out);
    const corrected_out = try alloc.alloc(f32, n);
    defer alloc.free(corrected_out);
    for (0..n) |i| {
        const phase = @as(f64, @floatFromInt(i)) * 440.0 * 2.0 * std.math.pi / 48_000.0;
        in[i] = @floatCast(@sin(phase));
    }
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    const restore_pitch = 12.0 * std.math.log2(4.0 / 3.0);
    uncorrected.process(in, in, slow_out, slow_out, t, true, 1.0, true, 0, 1.0, 0.005);
    corrected.process(in, in, corrected_out, corrected_out, t, true, 1.0, true, restore_pitch, 1.0, 0.005);

    var slow_crossings: usize = 0;
    var corrected_crossings: usize = 0;
    for (4001..22_000) |i| {
        if (slow_out[i - 1] <= 0 and slow_out[i] > 0) slow_crossings += 1;
        if (corrected_out[i - 1] <= 0 and corrected_out[i] > 0) corrected_crossings += 1;
    }
    try std.testing.expect(corrected_crossings > slow_crossings + 25);
    try std.testing.expect(corrected_crossings >= 155 and corrected_crossings <= 175);

    // Waveform-matched grains should not create strong periodic level pumping.
    var min_rms: f64 = std.math.inf(f64);
    var max_rms: f64 = 0;
    var start: usize = 4_000;
    while (start + 480 <= 22_000) : (start += 480) {
        var energy: f64 = 0;
        for (corrected_out[start .. start + 480]) |sample| {
            energy += @as(f64, sample) * @as(f64, sample);
        }
        const rms = @sqrt(energy / 480.0);
        min_rms = @min(min_rms, rms);
        max_rms = @max(max_rms, rms);
    }
    try std.testing.expect(max_rms - min_rms < 0.15);
}

test "pitch also shifts repeat style" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48_000);
    defer e.deinit(alloc);
    const n = 24_000;
    const in_l = try alloc.alloc(f32, n);
    defer alloc.free(in_l);
    const in_r = try alloc.alloc(f32, n);
    defer alloc.free(in_r);
    const out_l = try alloc.alloc(f32, n);
    defer alloc.free(out_l);
    const out_r = try alloc.alloc(f32, n);
    defer alloc.free(out_r);
    for (0..n) |i| {
        const phase = @as(f64, @floatFromInt(i)) * 440.0 * 2.0 * std.math.pi / 48_000.0;
        in_l[i] = @floatCast(@sin(phase));
        in_r[i] = -in_l[i]; // correlation must remain valid for anti-phase stereo
    }
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(in_l, in_r, out_l, out_r, t, true, 1.0, false, 12, 1.0, 0.005);

    var crossings: usize = 0;
    for (4001..22_000) |i| {
        if (out_l[i - 1] <= 0 and out_l[i] > 0) crossings += 1;
        try std.testing.expectApproxEqAbs(-out_l[i], out_r[i], 1e-5);
    }
    try std.testing.expect(crossings >= 315 and crossings <= 345);
}

test "pitch extremes remain finite" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48_000);
    defer e.deinit(alloc);
    var in: [2048]f32 = undefined;
    var out: [2048]f32 = undefined;
    for (0..in.len) |i| in[i] = @sin(@as(f32, @floatFromInt(i)) * 0.11);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 8_000 };
    for ([_]f64{ -24, 24 }) |pitch| {
        e.reset();
        e.process(&in, &in, &out, &out, t, true, 1.0, true, pitch, 1.0, 0.005);
        for (out) |sample| try std.testing.expect(std.math.isFinite(sample));
    }
}

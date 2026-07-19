const std = @import("std");

pub const max_sample_rate: f64 = 768_000.0;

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
        const offset: f64 = @floatFromInt(sample_offset);
        return @min(@as(usize, @intFromFloat(delayForPosition(self.start_samples + offset, self.cycle_len))), self.cap - 1);
    }
};

pub const TripletEngine = struct {
    sample_rate: f64,
    cap: usize,
    ring_l: []f32,
    ring_r: []f32,
    write_pos: usize,
    valid_samples: usize,
    cur_delay: usize,
    prev_delay: usize,
    fade_pos: usize,
    fade_total: usize, // length of the fade in progress
    fade_len: usize, // next fade length, from the Smooth parameter
    mix: f32,

    /// Ring covers the worst-case delay: 1/2T at 20 BPM = 8 s, plus one
    /// sample so the maximum delay remains strictly smaller than the capacity.
    /// Not for the audio thread.
    pub fn init(alloc: std.mem.Allocator, sample_rate: f64) !TripletEngine {
        if (!std.math.isFinite(sample_rate) or sample_rate < 1.0 or sample_rate > max_sample_rate) {
            return error.InvalidSampleRate;
        }
        const cap = @as(usize, @intFromFloat(@ceil(sample_rate * 8.0))) + 1;
        const ring_l = try alloc.alloc(f32, cap);
        errdefer alloc.free(ring_l);
        const ring_r = try alloc.alloc(f32, cap);
        var self: TripletEngine = .{
            .sample_rate = sample_rate,
            .cap = cap,
            .ring_l = ring_l,
            .ring_r = ring_r,
            .write_pos = 0,
            .valid_samples = 0,
            .cur_delay = 0,
            .prev_delay = 0,
            .fade_pos = 0,
            .fade_total = @intFromFloat(@round(sample_rate * 0.005)),
            .fade_len = @intFromFloat(@round(sample_rate * 0.005)),
            .mix = 0,
        };
        self.reset();
        return self;
    }

    pub fn deinit(self: *TripletEngine, alloc: std.mem.Allocator) void {
        alloc.free(self.ring_l);
        alloc.free(self.ring_r);
    }

    pub fn reset(self: *TripletEngine) void {
        @memset(self.ring_l, 0);
        @memset(self.ring_r, 0);
        self.write_pos = 0;
        self.valid_samples = 0;
        self.cur_delay = 0;
        self.prev_delay = 0;
        self.fade_pos = self.fade_total; // marks fade finished
        self.mix = 0;
    }

    fn tap(ring: []const f32, cap: usize, write_pos: usize, delay: usize) f32 {
        // delay < cap, so a conditional subtract avoids the per-sample modulo
        const idx = write_pos + cap - delay;
        return ring[if (idx >= cap) idx - cap else idx];
    }

    fn delayTiming(self: *const TripletEngine, transport: Transport, cycle_beats: f64) DelayTiming {
        const samples_per_beat = self.sample_rate * 60.0 / transport.tempo;
        const cycle_len = samples_per_beat * cycle_beats;
        const start_samples = if (transport.project_time_music_valid and std.math.isFinite(transport.project_time_music))
            transport.project_time_music * samples_per_beat
        else
            @as(f64, @floatFromInt(transport.project_time_samples));
        return .{ .start_samples = start_samples, .cycle_len = cycle_len, .cap = self.cap };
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

        for (0..n) |i| {
            const dry_l = in_l[i];
            const dry_r = in_r[i];
            // write before read so delay 0 yields dry
            self.ring_l[self.write_pos] = dry_l;
            self.ring_r[self.write_pos] = dry_r;

            if (active) {
                const wanted_delay = timing.?.delayAt(i);
                // Delay zero is the just-written sample. Larger delays require
                // that many previously received samples; use dry until ready.
                const d = if (wanted_delay <= self.valid_samples) wanted_delay else 0;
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

            var wet_l = tap(self.ring_l, self.cap, self.write_pos, self.cur_delay);
            var wet_r = tap(self.ring_r, self.cap, self.write_pos, self.cur_delay);
            if (self.fade_pos < self.fade_total) {
                const w: f32 = @as(f32, @floatFromInt(self.fade_pos)) / @as(f32, @floatFromInt(self.fade_total));
                const gi = @cos(w * std.math.pi / 2.0);
                const go = @sin(w * std.math.pi / 2.0);
                wet_l = tap(self.ring_l, self.cap, self.write_pos, self.prev_delay) * gi + wet_l * go;
                wet_r = tap(self.ring_r, self.cap, self.write_pos, self.prev_delay) * gi + wet_r * go;
                self.fade_pos += 1;
            }

            if (self.mix < target) {
                self.mix = @min(self.mix + mix_step, target);
            } else if (self.mix > target) {
                self.mix = @max(self.mix - mix_step, target);
            }

            out_l[i] = dry_l + self.mix * (wet_l - dry_l);
            out_r[i] = dry_r + self.mix * (wet_r - dry_r);
            self.write_pos += 1;
            if (self.write_pos == self.cap) self.write_pos = 0;
            self.valid_samples = @min(self.valid_samples + 1, self.cap - 1);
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
    try std.testing.expect(maximum_delay < @as(f64, @floatFromInt(e.cap)));
    try std.testing.expectEqual(@as(usize, 384_001), e.cap);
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

    e.process(&input, &input, &output_l, &output_r, transport, true, 1.0, 1.0, 0.005);
    try std.testing.expectEqualSlices(f32, &input, &output_l);
    try std.testing.expectEqualSlices(f32, &input, &output_r);
    try std.testing.expectEqual(@as(usize, input.len), e.valid_samples);
}

test "disabled is bit-exact passthrough" {
    const alloc = std.testing.allocator;
    var e = try TripletEngine.init(alloc, 48000);
    defer e.deinit(alloc);
    var in: [1024]f32 = undefined;
    var out: [1024]f32 = undefined;
    for (0..1024) |i| in[i] = @floatFromInt(i % 997);
    const t: Transport = .{ .playing = true, .tempo_valid = true, .tempo = 120, .project_time_samples = 0 };
    e.process(&in, &in, &out, &out, t, false, 1.0, 1.0, 0.005);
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
    e.process(in, in, out, out, t, true, 1.0, 1.0, 0.005);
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
    e.process(&in, &in, &out, &out, t, true, 1.0, 1.0, 0.005);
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
            e.process(&in, &in, &out, &out, t, true, 1.0, 1.0, 0.005);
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
    e.process(&in, &in, &out, &out, t, true, 1.0, 1.0, 0.005);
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
    e.process(&in, &in, &out, &out, t, true, 1.0, 1.0, 0.005);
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
    e1.process(src, src, out, out, t, true, 1.0, 1.0, 0.005);
    e2.process(inplace, inplace, inplace, inplace, t, true, 1.0, 1.0, 0.005); // in==out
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
    e.process(in, in, out, out, t, true, 1.0, 2.0, 0.005);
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
    e.process(in, in, out, out, t, true, 1.0, 0.5, 0.005);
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
    e.process(in, in, out, out, t, true, 1.0, 1.0, 0.02);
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
    e.process(in, in, out, out, t, true, 1.0, 4.0, 0.005);
    for (34000..63000) |p| try std.testing.expectApproxEqAbs(in[p - 32000], out[p], 1e-4);
    for (66000..95000) |p| try std.testing.expectApproxEqAbs(in[p - 64000], out[p], 1e-4);
}

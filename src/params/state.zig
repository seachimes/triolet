const std = @import("std");
const pitch_config = @import("pitch_config");

pub const param_count: i32 = 6;
pub const id_bypass: u32 = 0;
pub const id_depth: u32 = 1;
pub const id_rate: u32 = 2;
pub const id_smooth: u32 = 3;
pub const id_style: u32 = 4;
pub const id_pitch: u32 = 5;

/// Rate steps: 0=1/2T (4-beat cycle), 1=1/4T (2), 2=1/8T (1), 3=1/16T (0.5).
pub const rate_step_count: i32 = 3;
pub const rate_default_normalized: f64 = 2.0 / 3.0; // 1/8T

/// Smooth: grain-boundary crossfade length, linear 1..50 ms.
pub const smooth_max_seconds: f64 = 0.05;
pub const smooth_min_seconds: f64 = 0.001;
pub const pitch_min_semitones = pitch_config.min_semitones;
pub const pitch_max_semitones = pitch_config.max_semitones;

pub fn pitchSemitonesFromNormalized(v: f64) f64 {
    return pitch_min_semitones + std.math.clamp(v, 0.0, 1.0) *
        (pitch_max_semitones - pitch_min_semitones);
}

pub fn pitchNormalizedFromSemitones(v: f64) f64 {
    return std.math.clamp(
        (v - pitch_min_semitones) / (pitch_max_semitones - pitch_min_semitones),
        0.0,
        1.0,
    );
}

pub fn rateIndexFromNormalized(v: f64) u2 {
    const idx: i32 = @intFromFloat(@round(std.math.clamp(v, 0.0, 1.0) * 3.0));
    return @intCast(std.math.clamp(idx, 0, 3));
}

pub fn cycleBeatsFromNormalized(v: f64) f64 {
    return switch (rateIndexFromNormalized(v)) {
        0 => 4.0, // 1/2T
        1 => 2.0, // 1/4T
        2 => 1.0, // 1/8T
        else => 0.5, // 1/16T
    };
}

pub fn fadeSecondsFromNormalized(v: f64) f64 {
    return @max(smooth_min_seconds, std.math.clamp(v, 0.0, 1.0) * smooth_max_seconds);
}

pub const Snapshot = struct {
    enabled: bool,
    depth: f32,
    cycle_beats: f64,
    fade_seconds: f64,
    slow: bool,
    pitch_semitones: f64,
};

/// Lock-free sharing between host and audio threads: f64 bits in u64 atomics.
pub const ParamState = struct {
    bypass: std.atomic.Value(u64),
    depth: std.atomic.Value(u64),
    rate: std.atomic.Value(u64),
    smooth: std.atomic.Value(u64),
    style: std.atomic.Value(u64),
    pitch: std.atomic.Value(u64),

    pub fn init() ParamState {
        return .{
            .bypass = std.atomic.Value(u64).init(@bitCast(@as(f64, 0.0))),
            .depth = std.atomic.Value(u64).init(@bitCast(@as(f64, 1.0))),
            .rate = std.atomic.Value(u64).init(@bitCast(rate_default_normalized)),
            .smooth = std.atomic.Value(u64).init(@bitCast(@as(f64, 0.1))), // default 5ms
            .style = std.atomic.Value(u64).init(@bitCast(@as(f64, 0.0))), // Repeat
            .pitch = std.atomic.Value(u64).init(@bitCast(@as(f64, 0.5))), // 0 st
        };
    }

    fn slot(self: anytype, id: u32) ?@TypeOf(&self.bypass) {
        return switch (id) {
            id_bypass => &self.bypass,
            id_depth => &self.depth,
            id_rate => &self.rate,
            id_smooth => &self.smooth,
            id_style => &self.style,
            id_pitch => &self.pitch,
            else => null,
        };
    }

    pub fn setNormalized(self: *ParamState, id: u32, v: f64) bool {
        const p = slot(self, id) orelse return false;
        if (!std.math.isFinite(v)) return false;
        p.store(@bitCast(std.math.clamp(v, 0.0, 1.0)), .monotonic);
        return true;
    }

    pub fn getNormalized(self: *const ParamState, id: u32) f64 {
        const p = slot(@constCast(self), id) orelse return 0.0;
        return @bitCast(p.load(.monotonic));
    }

    pub fn snapshot(self: *const ParamState) Snapshot {
        return .{
            .enabled = self.getNormalized(id_bypass) < 0.5,
            .depth = @floatCast(self.getNormalized(id_depth)),
            .cycle_beats = cycleBeatsFromNormalized(self.getNormalized(id_rate)),
            .fade_seconds = fadeSecondsFromNormalized(self.getNormalized(id_smooth)),
            .slow = self.getNormalized(id_style) >= 0.5,
            .pitch_semitones = pitchSemitonesFromNormalized(self.getNormalized(id_pitch)),
        };
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "defaults" {
    var s = ParamState.init();
    try std.testing.expectEqual(@as(f64, 0.0), s.getNormalized(id_bypass));
    try std.testing.expectEqual(@as(f64, 1.0), s.getNormalized(id_depth));
    try std.testing.expectEqual(rate_default_normalized, s.getNormalized(id_rate));
    try std.testing.expectEqual(@as(f64, 0.1), s.getNormalized(id_smooth));
    try std.testing.expectEqual(@as(f64, 0.0), s.getNormalized(id_style));
    try std.testing.expectEqual(@as(f64, 0.5), s.getNormalized(id_pitch));
    const snap = s.snapshot();
    try std.testing.expect(snap.enabled);
    try std.testing.expectEqual(@as(f32, 1.0), snap.depth);
    try std.testing.expectEqual(@as(f64, 1.0), snap.cycle_beats); // 1/8T
    try std.testing.expectApproxEqAbs(@as(f64, 0.005), snap.fade_seconds, 1e-9); // 5ms
    try std.testing.expect(!snap.slow);
    try std.testing.expectEqual(@as(f64, 0), snap.pitch_semitones);
}

test "pitch mapping" {
    try std.testing.expectEqual(pitch_min_semitones, pitchSemitonesFromNormalized(0));
    try std.testing.expectEqual(@as(f64, 0), pitchSemitonesFromNormalized(0.5));
    try std.testing.expectEqual(pitch_max_semitones, pitchSemitonesFromNormalized(1));
    try std.testing.expectEqual(@as(f64, 0.5), pitchNormalizedFromSemitones(0));
    try std.testing.expectEqual(@as(f64, 1), pitchNormalizedFromSemitones(99));
}

test "style mapping" {
    var s = ParamState.init();
    try std.testing.expect(s.setNormalized(id_style, 0.49));
    try std.testing.expect(!s.snapshot().slow);
    try std.testing.expect(s.setNormalized(id_style, 0.5));
    try std.testing.expect(s.snapshot().slow);
}

test "set/get/clamp/invalid id" {
    var s = ParamState.init();
    try std.testing.expect(s.setNormalized(id_depth, 0.25));
    try std.testing.expectEqual(@as(f64, 0.25), s.getNormalized(id_depth));
    try std.testing.expect(s.setNormalized(id_bypass, 1.5)); // clamp to 1.0
    try std.testing.expectEqual(@as(f64, 1.0), s.getNormalized(id_bypass));
    try std.testing.expect(!s.setNormalized(99, 0.5));
    try std.testing.expect(!s.setNormalized(id_depth, std.math.nan(f64)));
    try std.testing.expectEqual(@as(f64, 0.25), s.getNormalized(id_depth));
    try std.testing.expect(s.setNormalized(id_bypass, 0.2));
    try std.testing.expect(s.snapshot().enabled);
    try std.testing.expect(s.setNormalized(id_bypass, 0.8));
    try std.testing.expect(!s.snapshot().enabled);
}

test "rate mapping" {
    var s = ParamState.init();
    try std.testing.expect(s.setNormalized(id_rate, 0.0));
    try std.testing.expectEqual(@as(f64, 4.0), s.snapshot().cycle_beats); // 1/2T
    try std.testing.expect(s.setNormalized(id_rate, 1.0 / 3.0));
    try std.testing.expectEqual(@as(f64, 2.0), s.snapshot().cycle_beats); // 1/4T
    try std.testing.expect(s.setNormalized(id_rate, 2.0 / 3.0));
    try std.testing.expectEqual(@as(f64, 1.0), s.snapshot().cycle_beats); // 1/8T
    try std.testing.expect(s.setNormalized(id_rate, 1.0));
    try std.testing.expectEqual(@as(f64, 0.5), s.snapshot().cycle_beats); // 1/16T
    // rounds to the nearest step
    try std.testing.expect(s.setNormalized(id_rate, 0.6));
    try std.testing.expectEqual(@as(f64, 1.0), s.snapshot().cycle_beats);
    // NaN must not trip UB
    _ = cycleBeatsFromNormalized(std.math.nan(f64));
}

test "smooth mapping" {
    var s = ParamState.init();
    try std.testing.expect(s.setNormalized(id_smooth, 0.0));
    try std.testing.expectEqual(smooth_min_seconds, s.snapshot().fade_seconds); // 1 ms floor
    try std.testing.expect(s.setNormalized(id_smooth, 1.0));
    try std.testing.expectEqual(smooth_max_seconds, s.snapshot().fade_seconds); // 50 ms ceiling
}

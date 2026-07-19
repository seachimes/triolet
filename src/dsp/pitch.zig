const std = @import("std");
const pitch_config = @import("pitch_config");
const StereoRing = @import("ring_buffer.zig").StereoRing;

const grain_seconds = 0.04;
const correlation_seconds = 0.01;
const search_radius_seconds = 0.012;
const minimum_smoothing_seconds = 0.02;
const correlation_sample_rate = 12_000.0;

const Grain = struct {
    age: usize = 0,
    anchor_delay: f64 = 0,
    active: bool = false,
};

const PathState = struct {
    a: Grain = .{ .active = true },
    b: Grain = .{},
};

pub const Path = enum { repeat, slow };
pub const StereoSample = struct { left: f32, right: f32 };

pub const Frame = struct {
    enabled: bool,
    ratio: f64,
    mix: f32,
};

pub const PitchShifter = struct {
    sample_rate: f64,
    grain_len: usize,
    window: []f32,
    repeat: PathState = .{},
    slow: PathState = .{},
    current: f64 = 0,
    target: f64 = 0,
    step: f64 = 0,
    mix: f32 = 0,
    mix_target: f32 = 0,
    mix_step: f32 = 1,
    initialized: bool = false,

    pub fn init(alloc: std.mem.Allocator, sample_rate: f64) !PitchShifter {
        var grain_len = @max(4, @as(usize, @intFromFloat(@round(sample_rate * grain_seconds))));
        if (grain_len % 2 != 0) grain_len += 1;
        const window = try alloc.alloc(f32, grain_len);
        for (window, 0..) |*weight, i| {
            const phase = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(grain_len));
            const sine = @sin(phase * std.math.pi);
            weight.* = sine * sine;
        }
        return .{ .sample_rate = sample_rate, .grain_len = grain_len, .window = window };
    }

    pub fn deinit(self: *PitchShifter, alloc: std.mem.Allocator) void {
        alloc.free(self.window);
    }

    pub fn reset(self: *PitchShifter) void {
        self.repeat = .{};
        self.slow = .{};
        self.current = 0;
        self.target = 0;
        self.step = 0;
        self.mix = 0;
        self.mix_target = 0;
        self.mix_step = 1;
        self.initialized = false;
    }

    pub fn configure(self: *PitchShifter, semitones: f64, requested_fade_len: usize) void {
        const clamped = std.math.clamp(
            semitones,
            pitch_config.min_semitones,
            pitch_config.max_semitones,
        );
        const fade_len = @max(
            requested_fade_len,
            @as(usize, @intFromFloat(@round(self.sample_rate * minimum_smoothing_seconds))),
        );
        self.mix_step = 1.0 / @as(f32, @floatFromInt(fade_len));
        self.mix_target = if (@abs(clamped) > 1e-9) 1.0 else 0.0;

        if (!self.initialized) {
            self.current = clamped;
            self.target = clamped;
            self.mix = self.mix_target;
            self.initialized = true;
        } else if (clamped != self.target) {
            self.target = clamped;
            self.step = (self.target - self.current) / @as(f64, @floatFromInt(fade_len));
        }
    }

    pub fn beginSample(self: *PitchShifter, active: bool) Frame {
        if (!active) {
            self.repeat = .{};
            self.slow = .{};
        } else if (self.step != 0) {
            const next = self.current + self.step;
            if ((self.step > 0 and next >= self.target) or
                (self.step < 0 and next <= self.target))
            {
                self.current = self.target;
                self.step = 0;
            } else {
                self.current = next;
            }
        }
        const enabled = self.mix > 0 or self.mix_target > 0;
        return .{
            .enabled = enabled,
            .ratio = if (enabled) std.math.exp2(self.current / 12.0) else 1.0,
            .mix = self.mix,
        };
    }

    pub fn endSample(self: *PitchShifter) void {
        if (self.mix < self.mix_target) {
            self.mix = @min(self.mix + self.mix_step, self.mix_target);
        } else if (self.mix > self.mix_target) {
            self.mix = @max(self.mix - self.mix_step, self.mix_target);
        }
    }

    pub fn processPath(
        self: *PitchShifter,
        ring: *const StereoRing,
        id: Path,
        fallback: StereoSample,
        nominal_delay: f64,
        source_speed: f64,
        frame: Frame,
        render: bool,
    ) StereoSample {
        const path = switch (id) {
            .repeat => &self.repeat,
            .slow => &self.slow,
        };
        self.preparePath(ring, path, nominal_delay, frame.ratio, source_speed, frame.enabled);
        const pitched = if (frame.enabled and render)
            self.renderPath(ring, path, fallback, frame.ratio, source_speed)
        else
            fallback;
        path.a.age += 1;
        if (path.b.active) path.b.age += 1;
        return .{
            .left = fallback.left + frame.mix * (pitched.left - fallback.left),
            .right = fallback.right + frame.mix * (pitched.right - fallback.right),
        };
    }

    fn grainTap(
        ring: *const StereoRing,
        left: bool,
        fallback: f32,
        grain: Grain,
        ratio: f64,
        source_speed: f64,
    ) f32 {
        const age: f64 = @floatFromInt(grain.age);
        const delay = grain.anchor_delay + age * (1.0 - source_speed * ratio);
        return if (left)
            ring.cubicLeft(fallback, delay)
        else
            ring.cubicRight(fallback, delay);
    }

    fn renderPath(
        self: *const PitchShifter,
        ring: *const StereoRing,
        path: *const PathState,
        fallback: StereoSample,
        ratio: f64,
        source_speed: f64,
    ) StereoSample {
        var result: StereoSample = .{ .left = 0, .right = 0 };
        var weight_sum: f32 = 0;
        for ([_]*const Grain{ &path.a, &path.b }) |grain| {
            if (!grain.active) continue;
            const weight = self.window[grain.age];
            result.left += grainTap(ring, true, fallback.left, grain.*, ratio, source_speed) * weight;
            result.right += grainTap(ring, false, fallback.right, grain.*, ratio, source_speed) * weight;
            weight_sum += weight;
        }
        if (weight_sum <= 1e-6) return fallback;
        result.left /= weight_sum;
        result.right /= weight_sum;
        return result;
    }

    fn preparePath(
        self: *const PitchShifter,
        ring: *const StereoRing,
        path: *PathState,
        nominal_delay: f64,
        ratio: f64,
        source_speed: f64,
        enabled: bool,
    ) void {
        const slope = 1.0 - source_speed * ratio;
        const future_guard = if (slope < 0)
            -slope * @as(f64, @floatFromInt(self.grain_len - 1))
        else
            0.0;
        const safe_nominal = @max(nominal_delay, future_guard);

        if (path.a.age >= self.grain_len) {
            const anchor = if (enabled)
                self.matchedAnchor(ring, safe_nominal, path.b, ratio, source_speed, future_guard)
            else
                safe_nominal;
            path.a = .{ .active = true, .anchor_delay = anchor };
        }
        if (!path.b.active and path.a.age == self.grain_len / 2) {
            const anchor = if (enabled)
                self.matchedAnchor(ring, safe_nominal, path.a, ratio, source_speed, future_guard)
            else
                safe_nominal;
            path.b = .{ .active = true, .anchor_delay = anchor };
        } else if (path.b.active and path.b.age >= self.grain_len) {
            const anchor = if (enabled)
                self.matchedAnchor(ring, safe_nominal, path.a, ratio, source_speed, future_guard)
            else
                safe_nominal;
            path.b = .{ .active = true, .anchor_delay = anchor };
        }
    }

    fn matchedAnchor(
        self: *const PitchShifter,
        ring: *const StereoRing,
        nominal_delay: f64,
        other: Grain,
        ratio: f64,
        source_speed: f64,
        minimum_delay: f64,
    ) f64 {
        if (!other.active or ring.valid_samples < 16) return nominal_delay;
        const other_age: f64 = @floatFromInt(other.age);
        const reference_delay = other.anchor_delay + other_age * (1.0 - source_speed * ratio);
        if (reference_delay < 0 or reference_delay >= @as(f64, @floatFromInt(ring.valid_samples))) {
            return nominal_delay;
        }

        const target_length = @max(8, @as(usize, @intFromFloat(@round(self.sample_rate * correlation_seconds))));
        const reference_base: usize = @intFromFloat(@ceil(reference_delay));
        const length = @min(target_length, ring.valid_samples - reference_base);
        if (length < 8) return nominal_delay;

        const stride = @max(1, @as(usize, @intFromFloat(@round(self.sample_rate / correlation_sample_rate))));
        const radius = @as(usize, @intFromFloat(@round(self.sample_rate * search_radius_seconds)));
        const max_candidate = ring.valid_samples - length;
        if (nominal_delay > @as(f64, @floatFromInt(max_candidate))) return nominal_delay;
        const nominal: usize = @intFromFloat(@round(std.math.clamp(
            nominal_delay,
            0.0,
            @as(f64, @floatFromInt(max_candidate)),
        )));
        const minimum: usize = @intFromFloat(@ceil(@max(0.0, minimum_delay)));
        const start = @max(nominal -| radius, @min(minimum, max_candidate));
        const end = @min(nominal +| radius, max_candidate);

        var best = nominal;
        var best_score = correlation(ring, reference_delay, @floatFromInt(nominal), length, stride);
        var candidate = start;
        while (candidate <= end) : (candidate +|= stride) {
            const score = correlation(ring, reference_delay, @floatFromInt(candidate), length, stride);
            if (score > best_score) {
                best = candidate;
                best_score = score;
            }
            if (end - candidate < stride) break;
        }

        const refine_start = @max(best -| stride, @min(minimum, max_candidate));
        const refine_end = @min(best +| stride, max_candidate);
        candidate = refine_start;
        while (candidate <= refine_end) : (candidate += 1) {
            const score = correlation(ring, reference_delay, @floatFromInt(candidate), length, stride);
            if (score > best_score) {
                best = candidate;
                best_score = score;
            }
        }
        return @floatFromInt(best);
    }

    fn correlation(
        ring: *const StereoRing,
        reference_delay: f64,
        candidate_delay: f64,
        length: usize,
        stride: usize,
    ) f64 {
        var cross: f64 = 0;
        var reference_energy: f64 = 0;
        var candidate_energy: f64 = 0;
        var i: usize = 0;
        while (i < length) : (i += stride) {
            const offset: f64 = @floatFromInt(i);
            const reference_l = @as(f64, ring.linearLeft(0, reference_delay + offset));
            const reference_r = @as(f64, ring.linearRight(0, reference_delay + offset));
            const candidate_l = @as(f64, ring.linearLeft(0, candidate_delay + offset));
            const candidate_r = @as(f64, ring.linearRight(0, candidate_delay + offset));
            cross += reference_l * candidate_l + reference_r * candidate_r;
            reference_energy += reference_l * reference_l + reference_r * reference_r;
            candidate_energy += candidate_l * candidate_l + candidate_r * candidate_r;
        }
        const energy = reference_energy * candidate_energy;
        if (energy <= 1e-20) return -1.0;
        return cross / @sqrt(energy);
    }
};

test "zero pitch config disables processing" {
    var shifter = try PitchShifter.init(std.testing.allocator, 48_000);
    defer shifter.deinit(std.testing.allocator);
    shifter.configure(0, 240);
    const frame = shifter.beginSample(true);
    try std.testing.expect(!frame.enabled);
    try std.testing.expectEqual(@as(f64, 1), frame.ratio);
}

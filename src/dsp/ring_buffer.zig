const std = @import("std");

pub const StereoRing = struct {
    left: []f32,
    right: []f32,
    write_pos: usize = 0,
    valid_samples: usize = 0,

    pub fn init(alloc: std.mem.Allocator, requested_capacity: usize) !StereoRing {
        const left = try alloc.alloc(f32, requested_capacity);
        errdefer alloc.free(left);
        const right = try alloc.alloc(f32, requested_capacity);
        return .{ .left = left, .right = right };
    }

    pub fn deinit(self: *StereoRing, alloc: std.mem.Allocator) void {
        alloc.free(self.left);
        alloc.free(self.right);
    }

    pub fn reset(self: *StereoRing) void {
        @memset(self.left, 0);
        @memset(self.right, 0);
        self.write_pos = 0;
        self.valid_samples = 0;
    }

    pub fn capacity(self: *const StereoRing) usize {
        return self.left.len;
    }

    pub fn write(self: *StereoRing, left: f32, right: f32) void {
        self.left[self.write_pos] = left;
        self.right[self.write_pos] = right;
    }

    pub fn advance(self: *StereoRing) void {
        self.write_pos += 1;
        if (self.write_pos == self.capacity()) self.write_pos = 0;
        self.valid_samples = @min(self.valid_samples + 1, self.capacity() - 1);
    }

    fn tap(self: *const StereoRing, samples: []const f32, delay: usize) f32 {
        const index = self.write_pos + self.capacity() - delay;
        return samples[if (index >= self.capacity()) index - self.capacity() else index];
    }

    pub fn tapLeft(self: *const StereoRing, delay: usize) f32 {
        return self.tap(self.left, delay);
    }

    pub fn tapRight(self: *const StereoRing, delay: usize) f32 {
        return self.tap(self.right, delay);
    }

    fn linear(self: *const StereoRing, samples: []const f32, fallback: f32, requested_delay: f64) f32 {
        const delay = std.math.clamp(requested_delay, 0.0, @as(f64, @floatFromInt(self.capacity() - 1)));
        const base: usize = @intFromFloat(@floor(delay));
        const fraction: f32 = @floatCast(delay - @as(f64, @floatFromInt(base)));
        const oldest_required = if (fraction > 0) base + 1 else base;
        if (oldest_required > self.valid_samples or oldest_required >= self.capacity()) return fallback;
        const a = self.tap(samples, base);
        if (fraction == 0) return a;
        const b = self.tap(samples, base + 1);
        return a + fraction * (b - a);
    }

    pub fn linearLeft(self: *const StereoRing, fallback: f32, delay: f64) f32 {
        return self.linear(self.left, fallback, delay);
    }

    pub fn linearRight(self: *const StereoRing, fallback: f32, delay: f64) f32 {
        return self.linear(self.right, fallback, delay);
    }

    fn cubic(self: *const StereoRing, samples: []const f32, fallback: f32, requested_delay: f64) f32 {
        if (requested_delay < 1.0) return self.linear(samples, fallback, requested_delay);
        const delay = @min(requested_delay, @as(f64, @floatFromInt(self.capacity() - 1)));
        const base: usize = @intFromFloat(@floor(delay));
        if (base + 2 > self.valid_samples or base + 2 >= self.capacity()) {
            return self.linear(samples, fallback, delay);
        }
        const fraction: f32 = @floatCast(delay - @as(f64, @floatFromInt(base)));
        if (fraction == 0) return self.tap(samples, base);
        const y0 = self.tap(samples, base - 1);
        const y1 = self.tap(samples, base);
        const y2 = self.tap(samples, base + 1);
        const y3 = self.tap(samples, base + 2);
        const f2 = fraction * fraction;
        const f3 = f2 * fraction;
        return 0.5 * ((2.0 * y1) +
            (-y0 + y2) * fraction +
            (2.0 * y0 - 5.0 * y1 + 4.0 * y2 - y3) * f2 +
            (-y0 + 3.0 * y1 - 3.0 * y2 + y3) * f3);
    }

    pub fn cubicLeft(self: *const StereoRing, fallback: f32, delay: f64) f32 {
        return self.cubic(self.left, fallback, delay);
    }

    pub fn cubicRight(self: *const StereoRing, fallback: f32, delay: f64) f32 {
        return self.cubic(self.right, fallback, delay);
    }
};

test "linear and cubic taps read fractional history" {
    var ring = try StereoRing.init(std.testing.allocator, 16);
    defer ring.deinit(std.testing.allocator);
    ring.reset();
    for (0..8) |i| {
        const sample: f32 = @floatFromInt(i);
        ring.write(sample, -sample);
        if (i == 7) break;
        ring.advance();
    }
    try std.testing.expectApproxEqAbs(@as(f32, 6.5), ring.linearLeft(0, 0.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 4.5), ring.cubicLeft(0, 2.5), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -4.5), ring.cubicRight(0, 2.5), 1e-6);
}

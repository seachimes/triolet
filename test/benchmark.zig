const std = @import("std");
const dsp = @import("dsp");

const block_size = 512;
const audio_seconds = 5;

fn runCase(alloc: std.mem.Allocator, io: std.Io, sample_rate: f64, slow: bool) !void {
    var engine = try dsp.TripletEngine.init(alloc, sample_rate);
    defer engine.deinit(alloc);
    var input_l: [block_size]f32 = undefined;
    var input_r: [block_size]f32 = undefined;
    var output_l: [block_size]f32 = undefined;
    var output_r: [block_size]f32 = undefined;
    const total_samples: usize = @intFromFloat(sample_rate * audio_seconds);
    var position: usize = 0;
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    while (position < total_samples) : (position += block_size) {
        for (0..block_size) |i| {
            const phase = @as(f64, @floatFromInt(position + i)) * 440.0 * 2.0 * std.math.pi / sample_rate;
            input_l[i] = @floatCast(@sin(phase));
            input_r[i] = input_l[i] * 0.7;
        }
        const transport: dsp.Transport = .{
            .playing = true,
            .tempo_valid = true,
            .tempo = 120,
            .project_time_samples = @intCast(position),
        };
        engine.process(
            &input_l,
            &input_r,
            &output_l,
            &output_r,
            transport,
            true,
            1.0,
            slow,
            24.0,
            1.0,
            0.005,
        );
    }
    const elapsed = started.untilNow(io).raw.toNanoseconds();
    const realtime = audio_seconds * @as(f64, @floatFromInt(std.time.ns_per_s)) /
        @as(f64, @floatFromInt(elapsed));
    std.debug.print("{d: >6.0} Hz {s: <6}: {d: >7.1}x realtime\n", .{
        sample_rate,
        if (slow) "Slow" else "Repeat",
        realtime,
    });
}

pub fn main(init: std.process.Init) !void {
    for ([_]f64{ 48_000, 192_000, 384_000 }) |sample_rate| {
        try runCase(init.gpa, init.io, sample_rate, false);
        try runCase(init.gpa, init.io, sample_rate, true);
    }
}

//! Integration harness that loads the built library via dlopen and drives the
//! full VST3 ABI as a host would.
const std = @import("std");
const vst3 = @import("vst3abi");
const iface = vst3.interfaces;
const t = vst3.types;

fn fail(comptime msg: []const u8) noreturn {
    std.debug.print("FAIL: " ++ msg ++ "\n", .{});
    std.process.exit(1);
}

fn check(cond: bool, comptime msg: []const u8) void {
    if (!cond) fail(msg);
}

const block = 512;
const sr: f64 = 48000;

fn fillSine(in_l: []f32, in_r: []f32, pos: i64) void {
    for (0..in_l.len) |i| {
        const ph = @as(f64, @floatFromInt(pos + @as(i64, @intCast(i)))) * 440.0 * 2.0 * std.math.pi / sr;
        const v: f32 = @floatCast(@sin(ph));
        in_l[i] = v;
        in_r[i] = v;
    }
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args_it = std.process.Args.Iterator.init(init.args);
    _ = args_it.skip(); // argv[0]
    const lib_path = args_it.next() orelse fail("usage: harness <libpath>");

    var lib = try std.DynLib.open(lib_path);
    defer lib.close();
    const getFactory = lib.lookup(*const fn () callconv(.c) ?*iface.IPluginFactory, "GetPluginFactory") orelse fail("GetPluginFactory not found");

    const f = getFactory() orelse fail("factory is null");
    check(f.vtable.countClasses(f) == 1, "countClasses != 1");
    var info: iface.PClassInfo = undefined;
    check(f.vtable.getClassInfo(f, 0, &info) == t.kResultOk, "getClassInfo failed");
    check(std.mem.eql(u8, "Audio Module Class", std.mem.sliceTo(&info.category, 0)), "wrong category");

    var obj: ?*anyopaque = null;
    check(f.vtable.createInstance(f, @ptrCast(&info.cid), @ptrCast(&iface.IComponent.iid), &obj) == t.kResultOk, "createInstance failed");
    const comp: *iface.IComponent = @ptrCast(@alignCast(obj.?));

    var pobj: ?*anyopaque = null;
    check(comp.vtable.base.base.queryInterface(@ptrCast(comp), &iface.IAudioProcessor.iid, &pobj) == t.kResultOk, "QI IAudioProcessor failed");
    const proc: *iface.IAudioProcessor = @ptrCast(@alignCast(pobj.?));
    var cobj: ?*anyopaque = null;
    check(comp.vtable.base.base.queryInterface(@ptrCast(comp), &iface.IEditController.iid, &cobj) == t.kResultOk, "QI IEditController failed");
    const ctrl: *iface.IEditController = @ptrCast(@alignCast(cobj.?));
    var robj: ?*anyopaque = null;
    check(comp.vtable.base.base.queryInterface(@ptrCast(comp), &iface.IProcessContextRequirements.iid, &robj) == t.kResultOk, "QI IProcessContextRequirements failed");
    const ctx_req: *iface.IProcessContextRequirements = @ptrCast(@alignCast(robj.?));
    check(ctx_req.vtable.getProcessContextRequirements(ctx_req) != 0, "context requirements empty");

    check(comp.vtable.base.initialize(@ptrCast(comp), null) == t.kResultOk, "initialize failed");
    var setup: iface.ProcessSetup = .{ .processMode = 0, .symbolicSampleSize = 0, .maxSamplesPerBlock = block, .sampleRate = sr };
    check(proc.vtable.setupProcessing(proc, &setup) == t.kResultOk, "setupProcessing failed");
    check(comp.vtable.setActive(comp, 1) == t.kResultOk, "setActive failed");
    check(proc.vtable.setProcessing(proc, 1) == t.kResultOk, "setProcessing failed");
    check(ctrl.vtable.getParameterCount(ctrl) == 6, "parameter count != 6");

    var in_l: [block]f32 = undefined;
    var in_r: [block]f32 = undefined;
    var out_l: [block]f32 = undefined;
    var out_r: [block]f32 = undefined;
    var in_ptrs = [2]?[*]f32{ &in_l, &in_r };
    var out_ptrs = [2]?[*]f32{ &out_l, &out_r };
    var in_bus: iface.AudioBusBuffers = .{ .numChannels = 2, .silenceFlags = 0, .buffers = .{ .channelBuffers32 = &in_ptrs } };
    var out_bus: iface.AudioBusBuffers = .{ .numChannels = 2, .silenceFlags = 0, .buffers = .{ .channelBuffers32 = &out_ptrs } };
    var ctx: iface.ProcessContext = std.mem.zeroes(iface.ProcessContext);
    ctx.state = iface.ProcessContextStates.kPlaying | iface.ProcessContextStates.kTempoValid;
    ctx.sampleRate = sr;
    ctx.tempo = 120;
    var data: iface.ProcessData = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .numSamples = block,
        .numInputs = 1,
        .numOutputs = 1,
        .inputs = @ptrCast(&in_bus),
        .outputs = @ptrCast(&out_bus),
        .inputParameterChanges = null,
        .outputParameterChanges = null,
        .inputEvents = null,
        .outputEvents = null,
        .processContext = &ctx,
    };

    // 100 blocks with On (default): finite, non-silent output
    var pos: i64 = 0;
    var max_abs: f32 = 0;
    for (0..100) |_| {
        fillSine(&in_l, &in_r, pos);
        ctx.projectTimeSamples = pos;
        check(proc.vtable.process(proc, &data) == t.kResultOk, "process failed");
        for (out_l, out_r) |l, r| {
            check(std.math.isFinite(l) and std.math.isFinite(r), "non-finite output");
            max_abs = @max(max_abs, @abs(l));
        }
        pos += block;
    }
    check(max_abs > 0.1, "output is silent");

    // Pitch is shared by both styles; exercise it on Repeat first.
    check(ctrl.vtable.setParamNormalized(ctrl, 5, 0.75) == t.kResultOk, "set repeat pitch failed"); // +12 st
    for (0..4) |_| {
        fillSine(&in_l, &in_r, pos);
        ctx.projectTimeSamples = pos;
        check(proc.vtable.process(proc, &data) == t.kResultOk, "process (repeat pitch) failed");
        for (out_l, out_r) |l, r| {
            check(std.math.isFinite(l) and std.math.isFinite(r), "non-finite repeat pitch output");
        }
        pos += block;
    }
    check(ctrl.vtable.setParamNormalized(ctrl, 5, 0.5) == t.kResultOk, "reset pitch failed");

    // Slow style: the full ABI path remains finite and audible.
    check(ctrl.vtable.setParamNormalized(ctrl, 4, 1.0) == t.kResultOk, "set style failed");
    max_abs = 0;
    for (0..4) |_| {
        fillSine(&in_l, &in_r, pos);
        ctx.projectTimeSamples = pos;
        check(proc.vtable.process(proc, &data) == t.kResultOk, "process (slow) failed");
        for (out_l, out_r) |l, r| {
            check(std.math.isFinite(l) and std.math.isFinite(r), "non-finite slow output");
            max_abs = @max(max_abs, @abs(l));
        }
        pos += block;
    }
    check(max_abs > 0.1, "slow output is silent");

    // Pitch correction on Slow: exercise the added parameter through the ABI.
    const restore_pitch_normalized = 0.5 + (12.0 * std.math.log2(4.0 / 3.0)) / 48.0;
    check(ctrl.vtable.setParamNormalized(ctrl, 5, restore_pitch_normalized) == t.kResultOk, "set pitch failed");
    for (0..4) |_| {
        fillSine(&in_l, &in_r, pos);
        ctx.projectTimeSamples = pos;
        check(proc.vtable.process(proc, &data) == t.kResultOk, "process (pitch) failed");
        for (out_l, out_r) |l, r| {
            check(std.math.isFinite(l) and std.math.isFinite(r), "non-finite pitched output");
        }
        pos += block;
    }

    // Bypassed: bit-exact passthrough once the mix ramp settles
    check(ctrl.vtable.setParamNormalized(ctrl, 0, 1.0) == t.kResultOk, "set bypass failed");
    for (0..2) |_| {
        fillSine(&in_l, &in_r, pos);
        ctx.projectTimeSamples = pos;
        check(proc.vtable.process(proc, &data) == t.kResultOk, "process (off) failed");
        pos += block;
    }
    for (0..block) |i| {
        check(out_l[i] == in_l[i] and out_r[i] == in_r[i], "off is not bit-exact passthrough");
    }

    check(comp.vtable.base.terminate(@ptrCast(comp)) == t.kResultOk, "terminate failed");
    _ = ctrl.vtable.base.base.release(@ptrCast(ctrl));
    _ = proc.vtable.base.release(@ptrCast(proc));
    _ = ctx_req.vtable.base.release(@ptrCast(ctx_req));
    const remaining = comp.vtable.base.base.release(@ptrCast(comp));
    check(remaining == 0, "refcount not zero after final release");

    std.debug.print("integration OK\n", .{});
}

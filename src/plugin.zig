const std = @import("std");
const params = @import("params");
const dsp = @import("dsp");
const vst3 = @import("vst3abi");
const iface = vst3.interfaces;
const t = vst3.types;

pub const class_id = t.uid(0x54524950, 0x4C455401, 0x6A7B8C9D, 0x00000001);

const persisted_param_ids = [_]u32{
    params.id_bypass,
    params.id_depth,
    params.id_rate,
    params.id_smooth,
    params.id_style,
    params.id_pitch,
};
const persisted_defaults = [_]f64{ 0.0, 1.0, params.rate_default_normalized, 0.1, 0.0, 0.5 };
const state_size = persisted_param_ids.len * @sizeOf(f64);

fn decodeState(state: *params.ParamState, bytes: []const u8) void {
    if (bytes.len < 2 * @sizeOf(f64)) return; // empty/invalid stream: keep current state
    for (persisted_param_ids, persisted_defaults, 0..) |id, default, index| {
        const start = index * @sizeOf(f64);
        const end = start + @sizeOf(f64);
        const value = if (bytes.len >= end)
            @as(f64, @bitCast(std.mem.readInt(u64, bytes[start..][0..@sizeOf(f64)], .little)))
        else
            default;
        _ = state.setNormalized(id, value);
    }
}

fn encodeState(state: *const params.ParamState) [state_size]u8 {
    var bytes: [state_size]u8 = undefined;
    for (persisted_param_ids, 0..) |id, index| {
        const start = index * @sizeOf(f64);
        std.mem.writeInt(
            u64,
            bytes[start..][0..@sizeOf(f64)],
            @bitCast(state.getNormalized(id)),
            .little,
        );
    }
    return bytes;
}

fn writeStr128(dst: *t.String128, ascii: []const u8) void {
    @memset(dst, 0);
    for (ascii, 0..) |ch, i| {
        if (i >= dst.len - 1) break;
        dst[i] = ch;
    }
}

/// Single-component plugin: processor and controller in one object.
pub const Component = struct {
    comp: iface.IComponent,
    proc: iface.IAudioProcessor,
    ctrl: iface.IEditController,
    ctx_req: iface.IProcessContextRequirements,
    refcount: std.atomic.Value(u32),
    alloc: std.mem.Allocator,
    state: params.ParamState,
    engine: ?dsp.TripletEngine,
    sample_rate: f64,

    pub fn create(alloc: std.mem.Allocator) !*Component {
        const self = try alloc.create(Component);
        self.* = .{
            .comp = .{ .vtable = &comp_vtable },
            .proc = .{ .vtable = &proc_vtable },
            .ctrl = .{ .vtable = &ctrl_vtable },
            .ctx_req = .{ .vtable = &ctx_req_vtable },
            .refcount = std.atomic.Value(u32).init(1),
            .alloc = alloc,
            .state = params.ParamState.init(),
            .engine = null,
            .sample_rate = 44100,
        };
        return self;
    }

    fn destroy(self: *Component) void {
        if (self.engine) |*e| e.deinit(self.alloc);
        const alloc = self.alloc;
        alloc.destroy(self);
    }

    fn query(self: *Component, iid: *const t.TUID, obj: *?*anyopaque) t.tresult {
        const target: ?*anyopaque = blk: {
            if (t.iidEql(iid, &iface.FUnknown.iid) or
                t.iidEql(iid, &iface.IPluginBase.iid) or
                t.iidEql(iid, &iface.IComponent.iid)) break :blk @ptrCast(&self.comp);
            if (t.iidEql(iid, &iface.IAudioProcessor.iid)) break :blk @ptrCast(&self.proc);
            if (t.iidEql(iid, &iface.IEditController.iid)) break :blk @ptrCast(&self.ctrl);
            if (t.iidEql(iid, &iface.IProcessContextRequirements.iid)) break :blk @ptrCast(&self.ctx_req);
            break :blk null;
        };
        obj.* = target;
        if (target == null) return t.kNoInterface;
        _ = self.retain();
        return t.kResultOk;
    }

    fn retain(self: *Component) u32 {
        return self.refcount.fetchAdd(1, .monotonic) + 1;
    }

    fn releaseRef(self: *Component) u32 {
        const prev = self.refcount.fetchSub(1, .acq_rel);
        if (prev == 1) {
            self.destroy();
            return 0;
        }
        return prev - 1;
    }

    /// Per-interface FUnknown/IPluginBase thunks; this points at the embedded
    /// header, @fieldParentPtr recovers the Component.
    fn Thunk(comptime field_name: []const u8, comptime IfaceT: type) type {
        return struct {
            fn toComp(raw: anytype) *Component {
                const typed: *IfaceT = @ptrCast(@alignCast(raw));
                return @alignCast(@fieldParentPtr(field_name, typed));
            }
            fn queryInterface(unk: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
                return toComp(unk).query(iid, obj);
            }
            fn addRef(unk: *iface.FUnknown) callconv(.c) u32 {
                return toComp(unk).retain();
            }
            fn release(unk: *iface.FUnknown) callconv(.c) u32 {
                return toComp(unk).releaseRef();
            }
            fn initialize(base: *iface.IPluginBase, context: ?*iface.FUnknown) callconv(.c) t.tresult {
                _ = base;
                _ = context;
                return t.kResultOk;
            }
            fn terminate(base: *iface.IPluginBase) callconv(.c) t.tresult {
                _ = base;
                return t.kResultOk;
            }
            fn unknown() iface.FUnknown.VTable {
                return .{ .queryInterface = queryInterface, .addRef = addRef, .release = release };
            }
            fn pluginBase() iface.IPluginBase.VTable {
                return .{ .base = unknown(), .initialize = initialize, .terminate = terminate };
            }
        };
    }

    const CompThunk = Thunk("comp", iface.IComponent);
    const ProcThunk = Thunk("proc", iface.IAudioProcessor);
    const CtrlThunk = Thunk("ctrl", iface.IEditController);
    const CtxReqThunk = Thunk("ctx_req", iface.IProcessContextRequirements);

    fn fromComp(self_i: *iface.IComponent) *Component {
        return @alignCast(@fieldParentPtr("comp", self_i));
    }
    fn fromProc(self_i: *iface.IAudioProcessor) *Component {
        return @alignCast(@fieldParentPtr("proc", self_i));
    }
    fn fromCtrl(self_i: *iface.IEditController) *Component {
        return @alignCast(@fieldParentPtr("ctrl", self_i));
    }

    // ---- IComponent ----
    const comp_vtable = iface.IComponent.VTable{
        .base = CompThunk.pluginBase(),
        .getControllerClassId = compGetControllerClassId,
        .setIoMode = compSetIoMode,
        .getBusCount = compGetBusCount,
        .getBusInfo = compGetBusInfo,
        .getRoutingInfo = compGetRoutingInfo,
        .activateBus = compActivateBus,
        .setActive = compSetActive,
        .setState = compSetState,
        .getState = compGetState,
    };

    fn compGetControllerClassId(self_i: *iface.IComponent, cid: *t.TUID) callconv(.c) t.tresult {
        _ = self_i;
        _ = cid;
        return t.kResultFalse; // no separate controller class
    }

    fn compSetIoMode(self_i: *iface.IComponent, mode: i32) callconv(.c) t.tresult {
        _ = self_i;
        _ = mode;
        return t.kResultOk;
    }

    fn compGetBusCount(self_i: *iface.IComponent, media_type: i32, dir: i32) callconv(.c) i32 {
        _ = self_i;
        _ = dir;
        return if (media_type == iface.MediaTypes.kAudio) 1 else 0;
    }

    fn compGetBusInfo(self_i: *iface.IComponent, media_type: i32, dir: i32, index: i32, bus: *iface.BusInfo) callconv(.c) t.tresult {
        _ = self_i;
        if (media_type != iface.MediaTypes.kAudio or index != 0) return t.kInvalidArgument;
        if (dir != iface.BusDirections.kInput and dir != iface.BusDirections.kOutput) return t.kInvalidArgument;
        bus.* = std.mem.zeroes(iface.BusInfo);
        bus.mediaType = iface.MediaTypes.kAudio;
        bus.direction = dir;
        bus.channelCount = 2;
        bus.busType = iface.BusTypes.kMain;
        bus.flags = iface.BusFlags.kDefaultActive;
        writeStr128(&bus.name, if (dir == iface.BusDirections.kInput) "Input" else "Output");
        return t.kResultOk;
    }

    fn compGetRoutingInfo(self_i: *iface.IComponent, in_info: *iface.RoutingInfo, out_info: *iface.RoutingInfo) callconv(.c) t.tresult {
        _ = self_i;
        _ = in_info;
        _ = out_info;
        return t.kNotImplemented;
    }

    fn compActivateBus(self_i: *iface.IComponent, media_type: i32, dir: i32, index: i32, state: t.TBool) callconv(.c) t.tresult {
        _ = self_i;
        _ = media_type;
        _ = dir;
        _ = index;
        _ = state;
        return t.kResultOk;
    }

    fn compSetActive(self_i: *iface.IComponent, state: t.TBool) callconv(.c) t.tresult {
        const self = fromComp(self_i);
        if (state != 0) {
            if (self.engine == null) {
                self.engine = dsp.TripletEngine.init(self.alloc, self.sample_rate) catch return t.kOutOfMemory;
            }
        }
        if (self.engine) |*e| e.reset();
        return t.kResultOk;
    }

    fn compSetState(self_i: *iface.IComponent, stream_o: ?*iface.IBStream) callconv(.c) t.tresult {
        const self = fromComp(self_i);
        const stream = stream_o orelse return t.kResultFalse;
        var buf: [state_size]u8 = undefined;
        var nread: i32 = 0;
        const res = stream.vtable.read(stream, &buf, state_size, &nread);
        if (res != t.kResultOk and res != t.kResultFalse) return t.kResultOk;
        if (nread < 0) return t.kResultOk;
        decodeState(&self.state, buf[0..@min(@as(usize, @intCast(nread)), state_size)]);
        return t.kResultOk;
    }

    fn compGetState(self_i: *iface.IComponent, stream_o: ?*iface.IBStream) callconv(.c) t.tresult {
        const self = fromComp(self_i);
        const stream = stream_o orelse return t.kResultFalse;
        var buf = encodeState(&self.state);
        var nwritten: i32 = 0;
        if (stream.vtable.write(stream, &buf, state_size, &nwritten) != t.kResultOk or nwritten != state_size) {
            return t.kResultFalse;
        }
        return t.kResultOk;
    }

    // ---- IAudioProcessor ----
    const proc_vtable = iface.IAudioProcessor.VTable{
        .base = ProcThunk.unknown(),
        .setBusArrangements = procSetBusArrangements,
        .getBusArrangement = procGetBusArrangement,
        .canProcessSampleSize = procCanProcessSampleSize,
        .getLatencySamples = procGetLatencySamples,
        .setupProcessing = procSetupProcessing,
        .setProcessing = procSetProcessing,
        .process = procProcess,
        .getTailSamples = procGetTailSamples,
    };

    fn procSetBusArrangements(self_i: *iface.IAudioProcessor, inputs: ?[*]u64, num_ins: i32, outputs: ?[*]u64, num_outs: i32) callconv(.c) t.tresult {
        _ = self_i;
        if (num_ins != 1 or num_outs != 1) return t.kResultFalse;
        const ins = inputs orelse return t.kResultFalse;
        const outs = outputs orelse return t.kResultFalse;
        if (ins[0] == iface.SpeakerArr.kStereo and outs[0] == iface.SpeakerArr.kStereo) return t.kResultOk;
        return t.kResultFalse; // stereo only
    }

    fn procGetBusArrangement(self_i: *iface.IAudioProcessor, dir: i32, index: i32, arr: *u64) callconv(.c) t.tresult {
        _ = self_i;
        _ = dir;
        if (index != 0) return t.kInvalidArgument;
        arr.* = iface.SpeakerArr.kStereo;
        return t.kResultOk;
    }

    fn procCanProcessSampleSize(self_i: *iface.IAudioProcessor, symbolic_size: i32) callconv(.c) t.tresult {
        _ = self_i;
        return if (symbolic_size == iface.SymbolicSampleSizes.kSample32) t.kResultOk else t.kResultFalse;
    }

    fn procGetLatencySamples(self_i: *iface.IAudioProcessor) callconv(.c) u32 {
        _ = self_i;
        return 0;
    }

    fn procSetupProcessing(self_i: *iface.IAudioProcessor, setup: *iface.ProcessSetup) callconv(.c) t.tresult {
        const self = fromProc(self_i);
        if (!std.math.isFinite(setup.sampleRate) or
            setup.sampleRate < 1.0 or
            setup.sampleRate > dsp.max_sample_rate or
            setup.maxSamplesPerBlock <= 0)
        {
            return t.kInvalidArgument;
        }
        if (self.engine != null and self.sample_rate != setup.sampleRate) {
            var e = self.engine.?;
            e.deinit(self.alloc);
            self.engine = null;
        }
        self.sample_rate = setup.sampleRate;
        if (self.engine == null) {
            self.engine = dsp.TripletEngine.init(self.alloc, self.sample_rate) catch return t.kOutOfMemory;
        }
        return t.kResultOk;
    }

    fn applyLastParameterChanges(self: *Component, changes: *iface.IParameterChanges) void {
        const count = changes.vtable.getParameterCount(changes);
        var qi: i32 = 0;
        while (qi < count) : (qi += 1) {
            const queue = changes.vtable.getParameterData(changes, qi) orelse continue;
            const points = queue.vtable.getPointCount(queue);
            if (points <= 0) continue;
            var offset: i32 = 0;
            var value: f64 = 0;
            if (queue.vtable.getPoint(queue, points - 1, &offset, &value) == t.kResultOk) {
                _ = self.state.setNormalized(queue.vtable.getParameterId(queue), value);
            }
        }
    }

    /// Allocation-free merge cursor for the host's per-parameter, sorted queues.
    /// VST 3 provides at most one queue per parameter, so a fixed-size array is
    /// sufficient and each automation point is visited only once.
    const ParameterChangesCursor = struct {
        const max_queues: usize = @intCast(params.param_count);

        queues: [max_queues]?*iface.IParamValueQueue = @splat(null),
        indices: [max_queues]i32 = @splat(0),

        fn init(changes: *iface.IParameterChanges) ParameterChangesCursor {
            var cursor: ParameterChangesCursor = .{};
            const count = @min(changes.vtable.getParameterCount(changes), params.param_count);
            var qi: i32 = 0;
            while (qi < count) : (qi += 1) {
                cursor.queues[@intCast(qi)] = changes.vtable.getParameterData(changes, qi);
            }
            return cursor;
        }

        fn readCurrent(self: *ParameterChangesCursor, queue_index: usize, offset: *i32, value: *f64) bool {
            const queue = self.queues[queue_index] orelse return false;
            const point_count = queue.vtable.getPointCount(queue);
            while (self.indices[queue_index] < point_count) {
                if (queue.vtable.getPoint(queue, self.indices[queue_index], offset, value) == t.kResultOk) {
                    return true;
                }
                self.indices[queue_index] += 1;
            }
            return false;
        }

        fn applyAt(self: *ParameterChangesCursor, component: *Component, wanted_offset: i32) void {
            for (self.queues, 0..) |queue_o, qi| {
                const queue = queue_o orelse continue;
                while (true) {
                    var offset: i32 = 0;
                    var value: f64 = 0;
                    if (!self.readCurrent(qi, &offset, &value) or offset > wanted_offset) break;
                    self.indices[qi] += 1;
                    if (offset == wanted_offset) {
                        _ = component.state.setNormalized(queue.vtable.getParameterId(queue), value);
                    }
                }
            }
        }

        fn nextOffset(self: *ParameterChangesCursor, after: i32, num_samples: i32) ?i32 {
            var next: ?i32 = null;
            for (self.queues, 0..) |queue_o, qi| {
                if (queue_o == null) continue;
                while (true) {
                    var offset: i32 = 0;
                    var value: f64 = 0;
                    if (!self.readCurrent(qi, &offset, &value)) break;
                    if (offset <= after) {
                        self.indices[qi] += 1;
                        continue;
                    }
                    if (offset < num_samples and (next == null or offset < next.?)) next = offset;
                    break;
                }
            }
            return next;
        }
    };

    fn processAudioRange(
        self: *Component,
        in_l: []const f32,
        in_r: []const f32,
        out_l: []f32,
        out_r: []f32,
        transport: dsp.Transport,
        start: usize,
        end: usize,
    ) void {
        if (start == end) return;
        var segment_transport = transport;
        segment_transport.project_time_samples +|= @intCast(start);
        if (segment_transport.project_time_music_valid and segment_transport.tempo_valid) {
            segment_transport.project_time_music +=
                @as(f64, @floatFromInt(start)) * segment_transport.tempo / (60.0 * self.sample_rate);
        }
        const snap = self.state.snapshot();
        if (self.engine) |*e| {
            e.process(
                in_l[start..end],
                in_r[start..end],
                out_l[start..end],
                out_r[start..end],
                segment_transport,
                snap.enabled,
                snap.depth,
                snap.slow,
                snap.pitch_semitones,
                snap.cycle_beats,
                snap.fade_seconds,
            );
        } else {
            const in_l_range = in_l[start..end];
            const in_r_range = in_r[start..end];
            const out_l_range = out_l[start..end];
            const out_r_range = out_r[start..end];
            // @memcpy forbids aliasing; hosts may process in place.
            if (out_l_range.ptr != in_l_range.ptr) @memcpy(out_l_range, in_l_range);
            if (out_r_range.ptr != out_l_range.ptr and out_r_range.ptr != in_r_range.ptr) {
                @memcpy(out_r_range, in_r_range);
            }
        }
    }

    fn channelIsSilent(samples: []const f32) bool {
        for (samples) |sample| {
            if (sample != 0.0) return false;
        }
        return true;
    }

    fn outputSilenceFlags(out_l: []const f32, out_r: []const f32, channel_count: i32) u64 {
        var flags: u64 = 0;
        if (channelIsSilent(out_l)) flags |= 1;
        if (channel_count > 1 and channelIsSilent(out_r)) flags |= 2;
        return flags;
    }

    fn procSetProcessing(self_i: *iface.IAudioProcessor, state: t.TBool) callconv(.c) t.tresult {
        const self = fromProc(self_i);
        if (state != 0) {
            if (self.engine) |*e| e.reset();
        }
        return t.kResultOk;
    }

    fn procProcess(self_i: *iface.IAudioProcessor, data: *iface.ProcessData) callconv(.c) t.tresult {
        const self = fromProc(self_i);

        if (data.symbolicSampleSize != iface.SymbolicSampleSizes.kSample32) {
            if (data.inputParameterChanges) |changes| self.applyLastParameterChanges(changes);
            return t.kInvalidArgument;
        }
        if (data.numSamples <= 0 or data.numInputs < 1 or data.numOutputs < 1) {
            if (data.inputParameterChanges) |changes| self.applyLastParameterChanges(changes);
            return t.kResultOk;
        }
        const ns: usize = @intCast(data.numSamples);
        const inputs = data.inputs orelse return t.kResultOk;
        const outputs = data.outputs orelse return t.kResultOk;
        const in_bus = &inputs[0];
        const out_bus = &outputs[0];
        if (in_bus.numChannels < 1 or out_bus.numChannels < 1) return t.kResultOk;
        const in_ch = in_bus.buffers.channelBuffers32 orelse return t.kResultOk;
        const out_ch = out_bus.buffers.channelBuffers32 orelse return t.kResultOk;
        const in_l = (in_ch[0] orelse return t.kResultOk)[0..ns];
        const in_r = if (in_bus.numChannels > 1 and in_ch[1] != null) in_ch[1].?[0..ns] else in_l;
        const out_l = (out_ch[0] orelse return t.kResultOk)[0..ns];
        const out_r = if (out_bus.numChannels > 1 and out_ch[1] != null) out_ch[1].?[0..ns] else out_l;
        var transport: dsp.Transport = .{ .playing = false, .tempo_valid = false, .tempo = 0, .project_time_samples = 0 };
        if (data.processContext) |ctx| {
            transport = .{
                .playing = ctx.state & iface.ProcessContextStates.kPlaying != 0,
                .tempo_valid = ctx.state & iface.ProcessContextStates.kTempoValid != 0,
                .tempo = ctx.tempo,
                .project_time_samples = ctx.projectTimeSamples,
                .project_time_music_valid = ctx.state & iface.ProcessContextStates.kProjectTimeMusicValid != 0,
                .project_time_music = ctx.projectTimeMusic,
            };
        }

        if (data.inputParameterChanges) |changes| {
            var cursor = ParameterChangesCursor.init(changes);
            cursor.applyAt(self, 0);
            var start: i32 = 0;
            while (start < data.numSamples) {
                const end = cursor.nextOffset(start, data.numSamples) orelse data.numSamples;
                self.processAudioRange(in_l, in_r, out_l, out_r, transport, @intCast(start), @intCast(end));
                if (end == data.numSamples) break;
                cursor.applyAt(self, end);
                start = end;
            }
        } else {
            self.processAudioRange(in_l, in_r, out_l, out_r, transport, 0, ns);
        }
        out_bus.silenceFlags = outputSilenceFlags(out_l, out_r, out_bus.numChannels);
        return t.kResultOk;
    }

    fn procGetTailSamples(self_i: *iface.IAudioProcessor) callconv(.c) u32 {
        _ = self_i;
        return 0;
    }

    // ---- IEditController ----
    const ctrl_vtable = iface.IEditController.VTable{
        .base = CtrlThunk.pluginBase(),
        .setComponentState = ctrlSetComponentState,
        .setState = ctrlSetState,
        .getState = ctrlGetState,
        .getParameterCount = ctrlGetParameterCount,
        .getParameterInfo = ctrlGetParameterInfo,
        .getParamStringByValue = ctrlGetParamStringByValue,
        .getParamValueByString = ctrlGetParamValueByString,
        .normalizedParamToPlain = ctrlNormalizedParamToPlain,
        .plainParamToNormalized = ctrlPlainParamToNormalized,
        .getParamNormalized = ctrlGetParamNormalized,
        .setParamNormalized = ctrlSetParamNormalized,
        .setComponentHandler = ctrlSetComponentHandler,
        .createView = ctrlCreateView,
    };

    fn ctrlSetComponentState(self_i: *iface.IEditController, stream: ?*iface.IBStream) callconv(.c) t.tresult {
        _ = self_i;
        _ = stream;
        return t.kResultOk; // state lives on the IComponent side
    }

    fn ctrlSetState(self_i: *iface.IEditController, stream: ?*iface.IBStream) callconv(.c) t.tresult {
        _ = self_i;
        _ = stream;
        return t.kResultOk;
    }

    fn ctrlGetState(self_i: *iface.IEditController, stream: ?*iface.IBStream) callconv(.c) t.tresult {
        _ = self_i;
        _ = stream;
        return t.kResultOk;
    }

    fn ctrlGetParameterCount(self_i: *iface.IEditController) callconv(.c) i32 {
        _ = self_i;
        return params.param_count;
    }

    fn ctrlGetParameterInfo(self_i: *iface.IEditController, index: i32, info: *iface.ParameterInfo) callconv(.c) t.tresult {
        _ = self_i;
        info.* = std.mem.zeroes(iface.ParameterInfo);
        switch (index) {
            0 => {
                info.id = params.id_bypass;
                writeStr128(&info.title, "Bypass");
                writeStr128(&info.shortTitle, "Byp");
                info.stepCount = 1;
                info.defaultNormalizedValue = 0.0;
                info.flags = iface.ParameterFlags.kCanAutomate | iface.ParameterFlags.kIsBypass;
            },
            1 => {
                info.id = params.id_depth;
                writeStr128(&info.title, "Depth");
                writeStr128(&info.shortTitle, "Depth");
                writeStr128(&info.units, "%");
                info.stepCount = 0;
                info.defaultNormalizedValue = 1.0;
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            2 => {
                info.id = params.id_rate;
                writeStr128(&info.title, "Rate");
                writeStr128(&info.shortTitle, "Rate");
                info.stepCount = params.rate_step_count;
                info.defaultNormalizedValue = params.rate_default_normalized;
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            3 => {
                info.id = params.id_smooth;
                writeStr128(&info.title, "Smooth");
                writeStr128(&info.shortTitle, "Smth");
                writeStr128(&info.units, "ms");
                info.stepCount = 0;
                info.defaultNormalizedValue = 0.1; // 5 ms
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            4 => {
                info.id = params.id_style;
                writeStr128(&info.title, "Style");
                writeStr128(&info.shortTitle, "Style");
                info.stepCount = 1;
                info.defaultNormalizedValue = 0.0;
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            5 => {
                info.id = params.id_pitch;
                writeStr128(&info.title, "Pitch");
                writeStr128(&info.shortTitle, "Pitch");
                writeStr128(&info.units, "st");
                info.stepCount = 0;
                info.defaultNormalizedValue = 0.5;
                info.flags = iface.ParameterFlags.kCanAutomate;
            },
            else => return t.kInvalidArgument,
        }
        return t.kResultOk;
    }

    fn ctrlGetParamStringByValue(self_i: *iface.IEditController, id: u32, value: f64, string: *t.String128) callconv(.c) t.tresult {
        _ = self_i;
        switch (id) {
            params.id_bypass => writeStr128(string, if (value >= 0.5) "On" else "Off"),
            params.id_depth => {
                var buf: [16]u8 = undefined;
                // host may pass NaN/out-of-range; @intFromFloat would be UB
                const clamped = std.math.clamp(value, 0.0, 1.0);
                const pct: i64 = @intFromFloat(@round(clamped * 100.0));
                const s = std.fmt.bufPrint(&buf, "{d}", .{pct}) catch return t.kInternalError;
                writeStr128(string, s);
            },
            params.id_rate => writeStr128(string, switch (params.rateIndexFromNormalized(value)) {
                0 => "1/2 T",
                1 => "1/4 T",
                2 => "1/8 T",
                else => "1/16 T",
            }),
            params.id_smooth => {
                var buf: [16]u8 = undefined;
                const ms: i64 = @intFromFloat(@round(params.fadeSecondsFromNormalized(value) * 1000.0));
                const s = std.fmt.bufPrint(&buf, "{d}", .{ms}) catch return t.kInternalError;
                writeStr128(string, s);
            },
            params.id_style => writeStr128(string, if (value >= 0.5) "Slow" else "Repeat"),
            params.id_pitch => {
                var buf: [16]u8 = undefined;
                const semitones = params.pitchSemitonesFromNormalized(value);
                const s = std.fmt.bufPrint(&buf, "{d:.1}", .{semitones}) catch return t.kInternalError;
                writeStr128(string, s);
            },
            else => return t.kInvalidArgument,
        }
        return t.kResultOk;
    }

    fn ctrlGetParamValueByString(self_i: *iface.IEditController, id: u32, string: ?[*]u16, value: *f64) callconv(.c) t.tresult {
        _ = self_i;
        _ = id;
        _ = string;
        _ = value;
        return t.kNotImplemented;
    }

    fn ctrlNormalizedParamToPlain(self_i: *iface.IEditController, id: u32, value: f64) callconv(.c) f64 {
        _ = self_i;
        return switch (id) {
            params.id_depth => value * 100.0,
            params.id_rate => @floatFromInt(params.rateIndexFromNormalized(value)),
            params.id_smooth => params.fadeSecondsFromNormalized(value) * 1000.0,
            params.id_pitch => params.pitchSemitonesFromNormalized(value),
            else => value,
        };
    }

    fn ctrlPlainParamToNormalized(self_i: *iface.IEditController, id: u32, plain: f64) callconv(.c) f64 {
        _ = self_i;
        return switch (id) {
            params.id_depth => plain / 100.0,
            params.id_rate => std.math.clamp(plain / 3.0, 0.0, 1.0),
            params.id_smooth => std.math.clamp(plain / 1000.0 / params.smooth_max_seconds, 0.0, 1.0),
            params.id_pitch => params.pitchNormalizedFromSemitones(plain),
            else => plain,
        };
    }

    fn ctrlGetParamNormalized(self_i: *iface.IEditController, id: u32) callconv(.c) f64 {
        return fromCtrl(self_i).state.getNormalized(id);
    }

    fn ctrlSetParamNormalized(self_i: *iface.IEditController, id: u32, value: f64) callconv(.c) t.tresult {
        return if (fromCtrl(self_i).state.setNormalized(id, value)) t.kResultOk else t.kInvalidArgument;
    }

    fn ctrlSetComponentHandler(self_i: *iface.IEditController, handler: ?*iface.FUnknown) callconv(.c) t.tresult {
        _ = self_i;
        _ = handler;
        return t.kResultOk;
    }

    fn ctrlCreateView(self_i: *iface.IEditController, name: ?[*]const u8) callconv(.c) ?*anyopaque {
        _ = self_i;
        _ = name;
        return null; // no GUI; host shows its generic editor
    }

    // ---- IProcessContextRequirements ----
    const ctx_req_vtable = iface.IProcessContextRequirements.VTable{
        .base = CtxReqThunk.unknown(),
        .getProcessContextRequirements = ctxReqGet,
    };

    fn ctxReqGet(self_i: *iface.IProcessContextRequirements) callconv(.c) u32 {
        _ = self_i;
        return iface.ContextRequirements.kNeedTempo |
            iface.ContextRequirements.kNeedTransportState |
            iface.ContextRequirements.kNeedProjectTimeMusic;
    }
};

// ---- Factory ----
fn copyAscii(dst: []u8, src: []const u8) void {
    @memset(dst, 0);
    const n = @min(src.len, dst.len - 1);
    @memcpy(dst[0..n], src[0..n]);
}

/// Static singleton; refcounting is a no-op.
const Factory = struct {
    fn queryInterface(unk: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
        if (t.iidEql(iid, &iface.FUnknown.iid) or
            t.iidEql(iid, &iface.IPluginFactory.iid) or
            t.iidEql(iid, &iface.IPluginFactory2.iid))
        {
            obj.* = unk;
            return t.kResultOk;
        }
        obj.* = null;
        return t.kNoInterface;
    }

    fn addRef(unk: *iface.FUnknown) callconv(.c) u32 {
        _ = unk;
        return 1;
    }

    fn release(unk: *iface.FUnknown) callconv(.c) u32 {
        _ = unk;
        return 1;
    }

    fn getFactoryInfo(self: *iface.IPluginFactory, info: *iface.PFactoryInfo) callconv(.c) t.tresult {
        _ = self;
        info.* = std.mem.zeroes(iface.PFactoryInfo);
        copyAscii(&info.vendor, "seachimes");
        info.flags = iface.FactoryFlags.kUnicode;
        return t.kResultOk;
    }

    fn countClasses(self: *iface.IPluginFactory) callconv(.c) i32 {
        _ = self;
        return 1;
    }

    fn getClassInfo(self: *iface.IPluginFactory, index: i32, info: *iface.PClassInfo) callconv(.c) t.tresult {
        _ = self;
        if (index != 0) return t.kInvalidArgument;
        info.* = std.mem.zeroes(iface.PClassInfo);
        info.cid = class_id;
        info.cardinality = iface.kManyInstances;
        copyAscii(&info.category, "Audio Module Class");
        copyAscii(&info.name, "triolet");
        return t.kResultOk;
    }

    fn createInstance(self: *iface.IPluginFactory, cid: ?[*]const u8, iid: ?[*]const u8, obj: *?*anyopaque) callconv(.c) t.tresult {
        _ = self;
        obj.* = null;
        const cid_p = cid orelse return t.kInvalidArgument;
        const iid_p = iid orelse return t.kInvalidArgument;
        const cid_t: *const t.TUID = @ptrCast(cid_p);
        if (!t.iidEql(cid_t, &class_id)) return t.kNoInterface;
        const c = Component.create(std.heap.smp_allocator) catch return t.kOutOfMemory;
        const iid_t: *const t.TUID = @ptrCast(iid_p);
        const res = c.query(iid_t, obj);
        _ = c.releaseRef(); // drop create ref; query added one on success
        return res;
    }

    fn getClassInfo2(self: *iface.IPluginFactory2, index: i32, info: *iface.PClassInfo2) callconv(.c) t.tresult {
        _ = self;
        if (index != 0) return t.kInvalidArgument;
        info.* = std.mem.zeroes(iface.PClassInfo2);
        info.cid = class_id;
        info.cardinality = iface.kManyInstances;
        copyAscii(&info.category, "Audio Module Class");
        copyAscii(&info.name, "triolet");
        copyAscii(&info.subCategories, "Fx");
        copyAscii(&info.vendor, "seachimes");
        copyAscii(&info.version, "0.2.0");
        copyAscii(&info.sdkVersion, "VST 3.8");
        return t.kResultOk;
    }

    const vtable = iface.IPluginFactory2.VTable{
        .base = .{
            .base = .{ .queryInterface = queryInterface, .addRef = addRef, .release = release },
            .getFactoryInfo = getFactoryInfo,
            .countClasses = countClasses,
            .getClassInfo = getClassInfo,
            .createInstance = createInstance,
        },
        .getClassInfo2 = getClassInfo2,
    };
};

var factory_instance = iface.IPluginFactory2{ .vtable = &Factory.vtable };

pub export fn GetPluginFactory() callconv(.c) ?*iface.IPluginFactory {
    return @ptrCast(&factory_instance);
}

// Module entry points for every OS; foreign ones are harmless.
export fn ModuleEntry(_: ?*anyopaque) callconv(.c) bool {
    return true;
}
export fn ModuleExit() callconv(.c) bool {
    return true;
}
export fn bundleEntry(_: ?*anyopaque) callconv(.c) bool {
    return true;
}
export fn bundleExit() callconv(.c) bool {
    return true;
}
export fn InitDll() callconv(.c) bool {
    return true;
}
export fn ExitDll() callconv(.c) bool {
    return true;
}

// ---- Tests ----
test {
    std.testing.refAllDecls(@This());
}

const TestParamPoint = struct { offset: i32, value: f64 };

const TestParamQueue = struct {
    iface_value: iface.IParamValueQueue,
    id: u32,
    points: []const TestParamPoint,

    fn fromIface(raw: *iface.IParamValueQueue) *TestParamQueue {
        return @alignCast(@fieldParentPtr("iface_value", raw));
    }
    fn query(raw: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
        _ = raw;
        _ = iid;
        obj.* = null;
        return t.kNoInterface;
    }
    fn addRef(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn release(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn getParameterId(raw: *iface.IParamValueQueue) callconv(.c) u32 {
        return fromIface(raw).id;
    }
    fn getPointCount(raw: *iface.IParamValueQueue) callconv(.c) i32 {
        return @intCast(fromIface(raw).points.len);
    }
    fn getPoint(raw: *iface.IParamValueQueue, index: i32, offset: *i32, value: *f64) callconv(.c) t.tresult {
        const self = fromIface(raw);
        if (index < 0 or index >= self.points.len) return t.kInvalidArgument;
        const point = self.points[@intCast(index)];
        offset.* = point.offset;
        value.* = point.value;
        return t.kResultOk;
    }
    fn addPoint(raw: *iface.IParamValueQueue, offset: i32, value: f64, index: *i32) callconv(.c) t.tresult {
        _ = raw;
        _ = offset;
        _ = value;
        _ = index;
        return t.kNotImplemented;
    }

    const vtable = iface.IParamValueQueue.VTable{
        .base = .{ .queryInterface = query, .addRef = addRef, .release = release },
        .getParameterId = getParameterId,
        .getPointCount = getPointCount,
        .getPoint = getPoint,
        .addPoint = addPoint,
    };
};

const TestParameterChanges = struct {
    iface_value: iface.IParameterChanges,
    queue: *iface.IParamValueQueue,

    fn fromIface(raw: *iface.IParameterChanges) *TestParameterChanges {
        return @alignCast(@fieldParentPtr("iface_value", raw));
    }
    fn query(raw: *iface.FUnknown, iid: *const t.TUID, obj: *?*anyopaque) callconv(.c) t.tresult {
        _ = raw;
        _ = iid;
        obj.* = null;
        return t.kNoInterface;
    }
    fn addRef(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn release(raw: *iface.FUnknown) callconv(.c) u32 {
        _ = raw;
        return 1;
    }
    fn getParameterCount(raw: *iface.IParameterChanges) callconv(.c) i32 {
        _ = raw;
        return 1;
    }
    fn getParameterData(raw: *iface.IParameterChanges, index: i32) callconv(.c) ?*iface.IParamValueQueue {
        if (index != 0) return null;
        return fromIface(raw).queue;
    }
    fn addParameterData(raw: *iface.IParameterChanges, id: *const u32, index: *i32) callconv(.c) ?*iface.IParamValueQueue {
        _ = raw;
        _ = id;
        _ = index;
        return null;
    }

    const vtable = iface.IParameterChanges.VTable{
        .base = .{ .queryInterface = query, .addRef = addRef, .release = release },
        .getParameterCount = getParameterCount,
        .getParameterData = getParameterData,
        .addParameterData = addParameterData,
    };
};

test "saved state remains compatible across appended parameters" {
    var source = params.ParamState.init();
    try std.testing.expect(source.setNormalized(params.id_style, 1.0));
    try std.testing.expect(source.setNormalized(params.id_pitch, 1.0));
    const bytes = encodeState(&source);

    var from_v0_1 = params.ParamState.init();
    try std.testing.expect(from_v0_1.setNormalized(params.id_style, 1.0));
    try std.testing.expect(from_v0_1.setNormalized(params.id_pitch, 0.0));
    decodeState(&from_v0_1, bytes[0..32]);
    try std.testing.expectEqual(@as(f64, 0.0), from_v0_1.getNormalized(params.id_style));
    try std.testing.expectEqual(@as(f64, 0.5), from_v0_1.getNormalized(params.id_pitch));

    var from_early_v0_2 = params.ParamState.init();
    decodeState(&from_early_v0_2, bytes[0..40]);
    try std.testing.expectEqual(@as(f64, 1.0), from_early_v0_2.getNormalized(params.id_style));
    try std.testing.expectEqual(@as(f64, 0.5), from_early_v0_2.getNormalized(params.id_pitch));

    var current = params.ParamState.init();
    decodeState(&current, &bytes);
    try std.testing.expectEqual(@as(f64, 1.0), current.getNormalized(params.id_style));
    try std.testing.expectEqual(@as(f64, 1.0), current.getNormalized(params.id_pitch));
}

test "queryInterface round-trip and refcount" {
    const c = try Component.create(std.testing.allocator);
    const unk: *iface.FUnknown = @ptrCast(&c.comp);
    var obj: ?*anyopaque = null;
    try std.testing.expectEqual(t.kResultOk, unk.vtable.queryInterface(unk, &iface.IAudioProcessor.iid, &obj));
    try std.testing.expect(obj != null);
    const proc: *iface.IAudioProcessor = @ptrCast(@alignCast(obj.?));
    try std.testing.expectEqual(t.kResultOk, proc.vtable.canProcessSampleSize(proc, iface.SymbolicSampleSizes.kSample32));
    try std.testing.expectEqual(t.kResultFalse, proc.vtable.canProcessSampleSize(proc, iface.SymbolicSampleSizes.kSample64));
    _ = proc.vtable.base.release(@ptrCast(proc)); // ref added by queryInterface
    const bad = comptime t.uid(0x11111111, 0x22222222, 0x33333333, 0x44444444);
    try std.testing.expectEqual(t.kNoInterface, unk.vtable.queryInterface(unk, &bad, &obj));
    _ = unk.vtable.release(unk); // create ref; destroys
}

test "controller reports all automatable params" {
    const c = try Component.create(std.testing.allocator);
    defer _ = c.ctrl.vtable.base.base.release(@ptrCast(&c.ctrl));
    const ctrl = &c.ctrl;
    try std.testing.expectEqual(params.param_count, ctrl.vtable.getParameterCount(ctrl));
    var info: iface.ParameterInfo = undefined;
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.getParameterInfo(ctrl, 0, &info));
    try std.testing.expectEqual(@as(u32, 0), info.id);
    try std.testing.expectEqual(@as(i32, 1), info.stepCount);
    try std.testing.expectEqual(
        @as(i32, iface.ParameterFlags.kCanAutomate | iface.ParameterFlags.kIsBypass),
        info.flags,
    );
    try std.testing.expectEqual(@as(f64, 0.0), info.defaultNormalizedValue);
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.getParameterInfo(ctrl, 5, &info));
    try std.testing.expectEqual(params.id_pitch, info.id);
    try std.testing.expectEqual(@as(f64, 0.5), info.defaultNormalizedValue);
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.getParameterInfo(ctrl, 1, &info));
    try std.testing.expectEqual(@as(u32, 1), info.id);
    try std.testing.expectEqual(@as(i32, 0), info.stepCount);
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.setParamNormalized(ctrl, 1, 0.5));
    try std.testing.expectEqual(@as(f64, 0.5), ctrl.vtable.getParamNormalized(ctrl, 1));
    try std.testing.expectEqual(@as(f64, 50.0), ctrl.vtable.normalizedParamToPlain(ctrl, 1, 0.5));
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.getParameterInfo(ctrl, 2, &info));
    try std.testing.expectEqual(params.id_rate, info.id);
    try std.testing.expectEqual(params.rate_step_count, info.stepCount);
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.getParameterInfo(ctrl, 3, &info));
    try std.testing.expectEqual(params.id_smooth, info.id);
    try std.testing.expectEqual(t.kResultOk, ctrl.vtable.getParameterInfo(ctrl, 4, &info));
    try std.testing.expectEqual(params.id_style, info.id);
    try std.testing.expectEqual(@as(i32, 1), info.stepCount);
    try std.testing.expectEqual(@as(f64, 0.0), info.defaultNormalizedValue);
    try std.testing.expectEqual(@as(f64, 0.0), ctrl.vtable.normalizedParamToPlain(ctrl, 2, 0.0)); // 1/2T = index 0
    try std.testing.expectEqual(@as(f64, 3.0), ctrl.vtable.normalizedParamToPlain(ctrl, 2, 1.0)); // 1/16T = index 3
    try std.testing.expectEqual(@as(f64, 50.0), ctrl.vtable.normalizedParamToPlain(ctrl, 3, 1.0)); // 50ms
    try std.testing.expectEqual(params.pitch_min_semitones, ctrl.vtable.normalizedParamToPlain(ctrl, 5, 0.0));
    try std.testing.expectEqual(params.pitch_max_semitones, ctrl.vtable.normalizedParamToPlain(ctrl, 5, 1.0));
    try std.testing.expectEqual(t.kInvalidArgument, ctrl.vtable.setParamNormalized(ctrl, 99, 0.5));
}

test "process passes audio through when bypassed" {
    const c = try Component.create(std.testing.allocator);
    defer _ = c.comp.vtable.base.base.release(@ptrCast(&c.comp));
    var setup: iface.ProcessSetup = .{ .processMode = 0, .symbolicSampleSize = 0, .maxSamplesPerBlock = 512, .sampleRate = 48000 };
    const proc = &c.proc;
    try std.testing.expectEqual(t.kResultOk, proc.vtable.setupProcessing(proc, &setup));
    try std.testing.expectEqual(t.kResultOk, c.comp.vtable.setActive(&c.comp, 1));
    _ = proc.vtable.setProcessing(proc, 1);
    _ = c.ctrl.vtable.setParamNormalized(&c.ctrl, params.id_bypass, 1.0);

    var in_l: [64]f32 = undefined;
    var in_r: [64]f32 = undefined;
    var out_l: [64]f32 = undefined;
    var out_r: [64]f32 = undefined;
    for (0..64) |i| {
        in_l[i] = @floatFromInt(i);
        in_r[i] = @floatFromInt(i);
    }
    var in_ptrs = [2]?[*]f32{ &in_l, &in_r };
    var out_ptrs = [2]?[*]f32{ &out_l, &out_r };
    var in_bus: iface.AudioBusBuffers = .{ .numChannels = 2, .silenceFlags = 0, .buffers = .{ .channelBuffers32 = &in_ptrs } };
    var out_bus: iface.AudioBusBuffers = .{ .numChannels = 2, .silenceFlags = 0, .buffers = .{ .channelBuffers32 = &out_ptrs } };
    var data: iface.ProcessData = .{
        .processMode = 0,
        .symbolicSampleSize = 0,
        .numSamples = 64,
        .numInputs = 1,
        .numOutputs = 1,
        .inputs = @ptrCast(&in_bus),
        .outputs = @ptrCast(&out_bus),
        .inputParameterChanges = null,
        .outputParameterChanges = null,
        .inputEvents = null,
        .outputEvents = null,
        .processContext = null,
    };
    try std.testing.expectEqual(t.kResultOk, proc.vtable.process(proc, &data));
    for (0..64) |i| try std.testing.expectEqual(in_l[i], out_l[i]);
}

test "output silence flags reflect rendered audio" {
    const silent = [_]f32{ 0, -0.0, 0 };
    const signal = [_]f32{ 0, 0.25, 0 };
    try std.testing.expectEqual(@as(u64, 3), Component.outputSilenceFlags(&silent, &silent, 2));
    try std.testing.expectEqual(@as(u64, 2), Component.outputSilenceFlags(&signal, &silent, 2));
    try std.testing.expectEqual(@as(u64, 0), Component.outputSilenceFlags(&signal, &signal, 2));
}

test "setupProcessing rejects non-finite and unreasonable sample rates" {
    const c = try Component.create(std.testing.allocator);
    defer _ = c.proc.vtable.base.release(@ptrCast(&c.proc));
    const proc = &c.proc;
    var setup: iface.ProcessSetup = .{ .processMode = 0, .symbolicSampleSize = 0, .maxSamplesPerBlock = 512, .sampleRate = 0 };
    for ([_]f64{ 0, 0.5, std.math.nan(f64), std.math.inf(f64), 768_001 }) |sample_rate| {
        setup.sampleRate = sample_rate;
        try std.testing.expectEqual(t.kInvalidArgument, proc.vtable.setupProcessing(proc, &setup));
    }
    setup.sampleRate = 48_000;
    try std.testing.expectEqual(t.kResultOk, proc.vtable.setupProcessing(proc, &setup));
    setup.maxSamplesPerBlock = 0;
    try std.testing.expectEqual(t.kInvalidArgument, proc.vtable.setupProcessing(proc, &setup));
}

test "parameter changes take effect at their sample offset" {
    const c = try Component.create(std.testing.allocator);
    defer _ = c.proc.vtable.base.release(@ptrCast(&c.proc));
    const proc = &c.proc;
    var setup: iface.ProcessSetup = .{ .processMode = 0, .symbolicSampleSize = 0, .maxSamplesPerBlock = 64, .sampleRate = 48_000 };
    try std.testing.expectEqual(t.kResultOk, proc.vtable.setupProcessing(proc, &setup));
    try std.testing.expect(c.state.setNormalized(params.id_depth, 0));
    // This test targets automation timing rather than startup behavior, so
    // mark the zeroed ring as fully primed to make the wet transition visible.
    if (c.engine) |*engine| engine.ring.valid_samples = engine.ring.capacity() - 1;

    const points = [_]TestParamPoint{.{ .offset = 32, .value = 1 }};
    var queue = TestParamQueue{
        .iface_value = .{ .vtable = &TestParamQueue.vtable },
        .id = params.id_depth,
        .points = &points,
    };
    var changes = TestParameterChanges{
        .iface_value = .{ .vtable = &TestParameterChanges.vtable },
        .queue = &queue.iface_value,
    };

    var input: [64]f32 = @splat(1);
    var output_l: [64]f32 = undefined;
    var output_r: [64]f32 = undefined;
    var in_ptrs = [2]?[*]f32{ &input, &input };
    var out_ptrs = [2]?[*]f32{ &output_l, &output_r };
    var in_bus: iface.AudioBusBuffers = .{ .numChannels = 2, .silenceFlags = 0, .buffers = .{ .channelBuffers32 = &in_ptrs } };
    var out_bus: iface.AudioBusBuffers = .{ .numChannels = 2, .silenceFlags = 0, .buffers = .{ .channelBuffers32 = &out_ptrs } };
    var ctx: iface.ProcessContext = std.mem.zeroes(iface.ProcessContext);
    ctx.state = iface.ProcessContextStates.kPlaying |
        iface.ProcessContextStates.kTempoValid |
        iface.ProcessContextStates.kProjectTimeMusicValid;
    ctx.projectTimeSamples = 0; // deliberately disagrees: musical position wins
    ctx.projectTimeMusic = 0.5;
    ctx.tempo = 120;
    var data: iface.ProcessData = .{
        .processMode = iface.ProcessModes.kRealtime,
        .symbolicSampleSize = iface.SymbolicSampleSizes.kSample32,
        .numSamples = 64,
        .numInputs = 1,
        .numOutputs = 1,
        .inputs = @ptrCast(&in_bus),
        .outputs = @ptrCast(&out_bus),
        .inputParameterChanges = &changes.iface_value,
        .outputParameterChanges = null,
        .inputEvents = null,
        .outputEvents = null,
        .processContext = &ctx,
    };

    try std.testing.expectEqual(t.kResultOk, proc.vtable.process(proc, &data));
    for (output_l[0..32]) |sample| try std.testing.expectEqual(@as(f32, 1), sample);
    try std.testing.expect(output_l[32] < 1);
    try std.testing.expectEqual(@as(f64, 1), c.state.getNormalized(params.id_depth));
}

test "factory creates component via class id" {
    const f = GetPluginFactory() orelse return error.NoFactory;
    try std.testing.expectEqual(@as(i32, 1), f.vtable.countClasses(f));
    var info: iface.PClassInfo = undefined;
    try std.testing.expectEqual(t.kResultOk, f.vtable.getClassInfo(f, 0, &info));
    try std.testing.expectEqualStrings("Audio Module Class", std.mem.sliceTo(&info.category, 0));
    try std.testing.expectEqualStrings("triolet", std.mem.sliceTo(&info.name, 0));
    var obj: ?*anyopaque = null;
    try std.testing.expectEqual(t.kResultOk, f.vtable.createInstance(f, @ptrCast(&info.cid), @ptrCast(&iface.IComponent.iid), &obj));
    const comp: *iface.IComponent = @ptrCast(@alignCast(obj.?));
    _ = comp.vtable.base.base.release(@ptrCast(comp));
}

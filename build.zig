const std = @import("std");

const Mods = struct {
    pitch_config: *std.Build.Module,
    params: *std.Build.Module,
    dsp: *std.Build.Module,
    abi: *std.Build.Module,
    plugin: *std.Build.Module,
};

fn makeModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Mods {
    const pitch_config_mod = b.createModule(.{
        .root_source_file = b.path("src/pitch_config.zig"),
        .target = target,
        .optimize = optimize,
    });
    const params_mod = b.createModule(.{
        .root_source_file = b.path("src/params/state.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pitch_config", .module = pitch_config_mod },
        },
    });
    const dsp_mod = b.createModule(.{
        .root_source_file = b.path("src/dsp/triplet.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "pitch_config", .module = pitch_config_mod },
        },
    });
    const abi_mod = b.createModule(.{
        .root_source_file = b.path("src/vst3abi/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const plugin_mod = b.createModule(.{
        .root_source_file = b.path("src/plugin.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "params", .module = params_mod },
            .{ .name = "dsp", .module = dsp_mod },
            .{ .name = "vst3abi", .module = abi_mod },
        },
    });
    return .{
        .pitch_config = pitch_config_mod,
        .params = params_mod,
        .dsp = dsp_mod,
        .abi = abi_mod,
        .plugin = plugin_mod,
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mods = makeModules(b, target, optimize);

    const lib = b.addLibrary(.{
        .name = "triolet",
        .linkage = .dynamic,
        .root_module = mods.plugin,
    });
    b.installArtifact(lib);

    const harness_mod = b.createModule(.{
        .root_source_file = b.path("test/harness.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true, // Zig's own ELF loader skips data relocations; need real dlopen
        .imports = &.{
            .{ .name = "vst3abi", .module = mods.abi },
        },
    });
    const harness = b.addExecutable(.{ .name = "harness", .root_module = harness_mod });
    const run_harness = b.addRunArtifact(harness);
    run_harness.addArtifactArg(lib);
    const integration = b.step("integration", "Run dlopen integration harness");
    integration.dependOn(&run_harness.step);

    const benchmark_mods = makeModules(b, target, .ReleaseFast);
    const benchmark_mod = b.createModule(.{
        .root_source_file = b.path("test/benchmark.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "dsp", .module = benchmark_mods.dsp },
        },
    });
    const benchmark_exe = b.addExecutable(.{ .name = "benchmark", .root_module = benchmark_mod });
    const benchmark = b.step("benchmark", "Benchmark worst-case realtime DSP throughput");
    benchmark.dependOn(&b.addRunArtifact(benchmark_exe).step);

    const test_step = b.step("test", "Run unit tests");
    for ([_]*std.Build.Module{ mods.pitch_config, mods.params, mods.dsp, mods.abi, mods.plugin }) |m| {
        const t = b.addTest(.{ .root_module = m });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // Per-arch macOS bundles; universal binary would need lipo.
    const package = b.step("package", "Cross-compile and stage .vst3 bundles");
    const PkgTarget = struct {
        query: std.Target.Query,
        install: []const u8,
        bundle_root: []const u8,
        plist: ?[]const u8,
    };
    const pkg_targets = [_]PkgTarget{
        .{
            .query = .{ .cpu_arch = .x86_64, .os_tag = .windows },
            .install = "vst3/windows-x86_64/triolet.vst3/Contents/x86_64-win/triolet.vst3",
            .bundle_root = "vst3/windows-x86_64/triolet.vst3",
            .plist = null,
        },
        .{
            .query = .{ .cpu_arch = .aarch64, .os_tag = .macos },
            .install = "vst3/macos-aarch64/triolet.vst3/Contents/MacOS/triolet",
            .bundle_root = "vst3/macos-aarch64/triolet.vst3",
            .plist = "vst3/macos-aarch64/triolet.vst3/Contents/Info.plist",
        },
        .{
            .query = .{ .cpu_arch = .x86_64, .os_tag = .macos },
            .install = "vst3/macos-x86_64/triolet.vst3/Contents/MacOS/triolet",
            .bundle_root = "vst3/macos-x86_64/triolet.vst3",
            .plist = "vst3/macos-x86_64/triolet.vst3/Contents/Info.plist",
        },
        .{
            .query = .{ .cpu_arch = .x86_64, .os_tag = .linux },
            .install = "vst3/linux-x86_64/triolet.vst3/Contents/x86_64-linux/triolet.so",
            .bundle_root = "vst3/linux-x86_64/triolet.vst3",
            .plist = null,
        },
    };
    for (pkg_targets) |pt| {
        const rt = b.resolveTargetQuery(pt.query);
        const cross_mods = makeModules(b, rt, .ReleaseFast);
        const cross_lib = b.addLibrary(.{
            .name = "triolet",
            .linkage = .dynamic,
            .root_module = cross_mods.plugin,
        });
        package.dependOn(&b.addInstallFile(cross_lib.getEmittedBin(), pt.install).step);
        package.dependOn(&b.addInstallFile(
            b.path("LICENSE"),
            b.pathJoin(&.{ pt.bundle_root, "Contents/Resources/LICENSE" }),
        ).step);
        package.dependOn(&b.addInstallFile(
            b.path("THIRD_PARTY_NOTICES.md"),
            b.pathJoin(&.{ pt.bundle_root, "Contents/Resources/THIRD_PARTY_NOTICES.md" }),
        ).step);
        if (pt.plist) |plist_path| {
            package.dependOn(&b.addInstallFile(b.path("resources/Info.plist"), plist_path).step);
        }
    }
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The C side's API, for Zig (src/pw/node.h includes no PipeWire headers).
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/pw/node.h"),
        .target = target,
        .optimize = optimize,
    });

    const mod = b.addModule("pwnode", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c.createModule() }},
    });
    // libpipewire through the dev shell's pkg-config
    mod.linkSystemLibrary("libpipewire-0.3", .{});
    for ([_][]const u8{ "src/pw/node.c", "src/pw/midi.c", "src/pw/video.c", "src/pw/links.c", "src/pw/volume.c", "src/pw/graph.c" }) |f|
        mod.addCSourceFile(.{ .file = b.path(f), .flags = &.{ "-std=gnu11", "-Wall" } });

    // pwnode-dsp (src/dsp): signal processing for nodes, a module of its own: it links
    // speexdsp (the echo canceller), which plain nodes don't need.
    const speex = b.addTranslateC(.{
        .root_source_file = b.path("src/dsp/speex.h"),
        .target = target,
        .optimize = optimize,
    });
    speex.linkSystemLibrary("speexdsp", .{});
    const dsp = b.addModule("pwnode-dsp", .{
        .root_source_file = b.path("src/dsp/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "speex", .module = speex.createModule() }},
    });
    dsp.linkSystemLibrary("speexdsp", .{});

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dsp })).step);

    // Live test: a node that copies its input to its output, while ports come and go.
    const loopback = b.addExecutable(.{
        .name = "loopback",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/loopback.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(loopback);
    const run = b.addRunArtifact(loopback);
    run.addPassthruArgs();
    b.step("loopback", "Run the loopback test node: -- [SECONDS]").dependOn(&run.step);

    // Live test: MIDI 2.0 ports, direct and through ALSA (MIDI 1.0).
    const midi = b.addExecutable(.{
        .name = "midi",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/midi.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(midi);

    // Live test: a video input, frames in order or newest.
    const video_ex = b.addExecutable(.{
        .name = "video",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/video.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(video_ex);
    const run_video = b.addRunArtifact(video_ex);
    run_video.addPassthruArgs();
    b.step("video", "Run the video test node: -- [SECONDS] [next|latest]").dependOn(&run_video.step);

    // Tool: print the JSON lines arriving on a MIDI input.
    const listen = b.addExecutable(.{
        .name = "pwnode-listen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/listen.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(listen);

    // Tool: send lines from stdin out of a MIDI output (notes, knobs, SysEx lines).
    const send = b.addExecutable(.{
        .name = "pwnode-send",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/send.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(send);

    // Tool: print the level of what is linked to an audio input.
    const level = b.addExecutable(.{
        .name = "pwnode-level",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/level.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(level);

    // Tool: the whole graph (pw.Graph): list, watch, link, unlink.
    const graph = b.addExecutable(.{
        .name = "pwnode-graph",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/graph.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pwnode", .module = mod }},
        }),
    });
    b.installArtifact(graph);
}

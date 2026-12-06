const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    // `rite spec` prints the spec, built in
    mod.addAnonymousImport("spec", .{ .root_source_file = b.path("SPEC.md") });
    // `rite --docs`: docs/*.md, SPEC.md and every error page, built into HTML by tools/docgen
    // (which runs each example through the real checker and interpreter) and embedded
    const core = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = b.graph.host });
    const docgen_mod = b.createModule(.{
        .root_source_file = b.path("tools/docgen/main.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "rite", .module = core }},
    });
    const docgen = b.addExecutable(.{ .name = "docgen", .root_module = docgen_mod });
    const gen = b.addRunArtifact(docgen);
    gen.addDirectoryArg(b.path("docs"));
    gen.addFileArg(b.path("SPEC.md"));
    const bundle = gen.addOutputFileArg("docs.bundle");
    // the build system doesn't see changes inside a directory argument, so always rerun docgen;
    // an unchanged bundle has the same content, so `rite` isn't rebuilt
    gen.has_side_effects = true;
    b.step("docs", "Build the docs bundle").dependOn(&b.addInstallFile(bundle, "docs.bundle").step);
    // built in compressed (tools/deflate.zig: 592 KB -> ~50 KB); inflated only by `rite --docs`
    const deflate_tool = b.addExecutable(.{ .name = "deflate", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/deflate.zig"),
        .target = b.graph.host,
    }) });
    const pack = b.addRunArtifact(deflate_tool);
    pack.addFileArg(bundle);
    mod.addAnonymousImport("docs_bundle", .{ .root_source_file = pack.addOutputFileArg("docs.bundle.deflate") });

    const exe = b.addExecutable(.{ .name = "rite", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run rite").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const deflate_tests = b.addTest(.{ .root_module = deflate_tool.root_module });
    test_step.dependOn(&b.addRunArtifact(deflate_tests).step);
    const docgen_tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("tools/docgen/md_test.zig"), .target = b.graph.host }) });
    test_step.dependOn(&b.addRunArtifact(docgen_tests).step);
    // the editor's crash guard: parse + analyze every prefix of every example (tools/prefix_test.zig)
    const prefix_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tools/prefix_test.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "rite", .module = core }},
    }) });
    // the regex differential fuzzer's checker (scripts/regex_fuzz.sh): `zig build regex-check`
    const regex_check = b.addExecutable(.{ .name = "regex-check", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/regex_check.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "rite", .module = core }},
    }) });
    b.step("regex-check", "Build the regex fuzzer's checker").dependOn(&b.addInstallArtifact(regex_check, .{}).step);
    // the regex engine on research/regex's log corpus (research/regex/bench_rite.sh)
    const regex_bench = b.addExecutable(.{ .name = "regex-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("tools/regex_bench.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "rite", .module = core }},
    }) });
    b.step("regex-bench", "Build the regex engine benchmark").dependOn(&b.addInstallArtifact(regex_bench, .{}).step);
    const prefix_run = b.addRunArtifact(prefix_tests);
    prefix_run.setCwd(b.path("."));
    // it reads tests/cases and docs, which the build system doesn't track
    prefix_run.has_side_effects = true;
    test_step.dependOn(&prefix_run.step);
}

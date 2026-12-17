const std = @import("std");
const LazyPath = std.Build.LazyPath;

pub fn testStep(b: *std.Build, kind: []const u8, nvim_bin: *std.Build.Step.Compile, config_dir: LazyPath, include_path: ?[]const LazyPath) !*std.Build.Step.Run {
    const test_step = b.addRunArtifact(nvim_bin);
    test_step.addArg("-l");
    test_step.addFileArg(b.path("./test/runner.lua"));
    if (include_path) |paths| {
        for (paths) |path| {
            test_step.addPrefixedDirectoryArg("-I", path);
        }
    }
    test_step.addPrefixedDirectoryArg("-P", b.graph.path(.install_prefix, ""));
    // The XDG dir is also the CWD (see test/runner.lua).
    const xdg_subdir = "Xtest_xdg";
    const xdg_dir = b.graph.path(.install_prefix, xdg_subdir);
    test_step.addPrefixedDirectoryArg("-X", xdg_dir);
    test_step.setCwd(xdg_dir);
    const empty_dir = b.addWriteFiles();
    _ = empty_dir.add(".touch", ""); // Installing an empty dir creates nothing.
    const mkdir = b.addInstallDirectory(.{ .source_dir = empty_dir.getDirectory(), .install_dir = .prefix, .install_subdir = xdg_subdir });
    test_step.step.dependOn(&mkdir.step);
    test_step.addArg("-v");
    test_step.addArg(b.fmt("--helper=./test/{s}/preload.lua", .{kind}));
    test_step.addPrefixedFileArg("--lpath=", config_dir.path(b, "?.lua")); // FULING: not a real file but works anyway?
    test_step.addArg(b.fmt("--default-path=./test/{s}", .{kind}));
    test_step.addPassthruArgs();

    const env = test_step.getEnvMap();
    try env.put("NVIM_TEST", "1");
    // Test runner should use the runtime from the build, not the system install (if any).
    const runtime = try b.root.join(b.graph.arena, "runtime");
    try env.put("VIMRUNTIME", try runtime.toString(b.graph.arena));

    return test_step;
}

pub fn test_steps(b: *std.Build, nvim_bin: *std.Build.Step.Compile, depend_on: *std.Build.Step, config_dir: LazyPath, unit_paths: ?[]const LazyPath) !void {
    const functional_tests = try testStep(b, "functional", nvim_bin, config_dir, null);
    functional_tests.step.dependOn(depend_on);

    const functionaltest_step = b.step("functionaltest", "run functional tests");
    functionaltest_step.dependOn(&functional_tests.step);

    const old_tests = b.addRunArtifact(nvim_bin);
    old_tests.addArg("-l");
    old_tests.addFileArg(b.path("./test/old/runner.lua"));
    old_tests.addDirectoryArg(b.graph.path(.install_prefix, ""));
    old_tests.addPassthruArgs();

    const oldtest_step = b.step("oldtest", "run old tests");
    oldtest_step.dependOn(&old_tests.step);
    oldtest_step.dependOn(depend_on);

    if (unit_paths) |paths| {
        const unit_tests = try testStep(b, "unit", nvim_bin, config_dir, paths);
        unit_tests.step.dependOn(depend_on);

        const unittest_step = b.step("unittest", "run unit tests");
        unittest_step.dependOn(&unit_tests.step);
    }
}

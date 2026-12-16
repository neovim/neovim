const std = @import("std");
const LazyPath = std.Build.LazyPath;

pub fn testStep(b: *std.Build, kind: []const u8, group: ?[]const u8, nvim_bin: *std.Build.Step.Compile, config_dir: LazyPath, include_path: ?[]const LazyPath) !*std.Build.Step.Run {
    const test_step = b.addRunArtifact(nvim_bin);
    test_step.addArg("-l");
    test_step.addFileArg(b.path("./test/runner.lua"));
    if (include_path) |paths| {
        for (paths) |path| {
            test_step.addPrefixedDirectoryArg("-I", path);
        }
    }
    test_step.addPrefixedDirectoryArg("-P", b.graph.path(.install_prefix, ""));
    // The XDG dir is also the CWD, and each group has its own (see test/runner.lua).
    const xdg_subdir = if (group) |g| b.fmt("Xtest_xdg_{s}", .{g}) else "Xtest_xdg";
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
    if (group) |g| {
        test_step.addArg(b.fmt("--default-path=./test/{s}/{s}", .{ kind, g }));
    } else {
        test_step.addArg(b.fmt("--default-path=./test/{s}", .{kind}));
    }
    test_step.addPassthruArgs();

    const env = test_step.getEnvMap();
    try env.put("NVIM_TEST", "1");
    // Test runner should use the runtime from the build, not the system install (if any).
    const runtime = try b.root.join(b.graph.arena, "runtime");
    try env.put("VIMRUNTIME", try runtime.toString(b.graph.arena));

    if (group) |g| {
        test_step.setName(b.fmt("functionaltest {s}", .{g}));
        try env.put("TEST_PARALLEL_GROUP", g);
        // Inherited stdio would serialize the groups (global lock). Stderr has the runner output.
        _ = test_step.captureStdOut(.{});
        _ = test_step.captureStdErr(.{});
        test_step.has_side_effects = true;
    }
    return test_step;
}

/// Gets the test groups: "test/functional/foo/bar_spec.lua" => "foo".
fn functional_test_groups(b: *std.Build) ![]const []const u8 {
    const io = b.graph.io;
    b.dependOnDirectoryContents(b.path("test/functional"));
    var dir = try b.root.openDir(io, "test/functional", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    var groups: std.ArrayList([]const u8) = .empty;
    entries: while (try walker.next(io)) |entry| {
        if (entry.kind != .file or entry.basename[0] == '.' or !std.mem.endsWith(u8, entry.basename, "_spec.lua")) {
            continue;
        }
        const end = std.mem.findScalar(u8, entry.path, std.fs.path.sep) orelse entry.path.len;
        const group = entry.path[0..end];
        for (groups.items) |g| {
            if (std.mem.eql(u8, g, group)) {
                continue :entries;
            }
        }
        try groups.append(b.allocator, b.dupe(group));
    }
    return groups.items;
}

pub fn test_steps(b: *std.Build, nvim_bin: *std.Build.Step.Compile, depend_on: *std.Build.Step, config_dir: LazyPath, unit_paths: ?[]const LazyPath) !void {
    const functional_tests = try testStep(b, "functional", null, nvim_bin, config_dir, null);
    functional_tests.step.dependOn(depend_on);

    const functionaltest_step = b.step("functionaltest", "run functional tests");
    functionaltest_step.dependOn(&functional_tests.step);

    // Test paths given after "--" replace the path of each group, use `functionaltest` for those.
    const parallel_step = b.step("functionaltest-parallel", "run functional tests in parallel groups");
    const cat = b.addWriteFiles().add("cat.lua", "io.write(io.open(_G.arg[1]):read('a'))");
    for (try functional_test_groups(b)) |group| {
        const group_tests = try testStep(b, "functional", group, nvim_bin, config_dir, null);
        group_tests.step.dependOn(depend_on);
        // `zig build` prints the stderr of failed steps only, print the output of passing groups too.
        const show = b.addRunArtifact(nvim_bin);
        show.setName(b.fmt("functionaltest {s} output", .{group}));
        show.addArg("-l");
        show.addFileArg(cat);
        show.addFileArg(group_tests.captureStdErr(.{}));
        parallel_step.dependOn(&show.step);
    }

    const old_tests = b.addRunArtifact(nvim_bin);
    old_tests.addArg("-l");
    old_tests.addFileArg(b.path("./test/old/runner.lua"));
    old_tests.addDirectoryArg(b.graph.path(.install_prefix, ""));
    old_tests.addPassthruArgs();

    const oldtest_step = b.step("oldtest", "run old tests");
    oldtest_step.dependOn(&old_tests.step);
    oldtest_step.dependOn(depend_on);

    if (unit_paths) |paths| {
        const unit_tests = try testStep(b, "unit", null, nvim_bin, config_dir, paths);
        unit_tests.step.dependOn(depend_on);

        const unittest_step = b.step("unittest", "run unit tests");
        unittest_step.dependOn(&unit_tests.step);
    }
}

const std = @import("std");
const LazyPath = std.Build.LazyPath;
const Compile = std.Build.Step.Compile;
const build_lua = @import("src/build_lua.zig");
const gen = @import("src/gen/gen_steps.zig");
const runtime = @import("runtime/gen_runtime.zig");
const tests = @import("test/run_tests.zig");
const lint = @import("src/lint.zig");

const version = struct {
    const major = 0;
    const minor = 14;
    const patch = 0;
    const prerelease = "-dev";

    const api_level = 15;
    const api_level_compat = 0;
    const api_prerelease = false;
};

pub const SystemIntegrationOptions = packed struct {
    lua: bool,
    tree_sitter: bool,
    unibilium: bool,
    utf8proc: bool,
    uv: bool,
    libghostty: bool,
};

// TODO(bfredl): this is for an upstream issue
pub fn lazyArtifact(d: *std.Build.Dependency, name: []const u8) ?*std.Build.Step.Compile {
    var found: ?*std.Build.Step.Compile = null;
    for (d.builder.install_tls.step.dependencies.items) |dep_step| {
        const inst = dep_step.cast(std.Build.Step.InstallArtifact) orelse continue;
        if (std.mem.eql(u8, inst.artifact.name, name)) {
            if (found != null) std.debug.panic("artifact name '{s}' is ambiguous", .{name});
            found = inst.artifact;
        }
    }
    return found;
}

fn addEmscriptenIncludes(emscripten_include: ?std.Build.LazyPath, artifact: *std.Build.Step.Compile) void {
    if (emscripten_include) |inc| {
        artifact.root_module.addSystemIncludePath(inc);
    }
}

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io = b.graph.io;

    const t = target.result;
    const os_tag = t.os.tag;
    const is_windows = (os_tag == .windows);
    const is_linux = (os_tag == .linux);
    const is_darwin = os_tag.isDarwin();
    const modern_unix = is_darwin or os_tag.isBSD() or is_linux;
    const is_wasm = t.cpu.arch == .wasm32;

    const h = b.graph.host.result;
    const host = b.option([]const u8, "host", "target for host ") orelse
        if (target.query.isNative() or h.cpu.arch == t.cpu.arch and h.os.tag == t.os.tag) "" else "native";
    const cross_compiling = host.len > 0;
    const target_host = if (cross_compiling) b.resolveTargetQuery(try std.Build.parseTargetQuery(.{ .arch_os_abi = host })) else target;

    const emscripten_sysroot = b.option([]const u8, "emscripten-sysroot", "path to emscripten sysroot");
    const emscripten_include = if (emscripten_sysroot) |s|
        std.Build.LazyPath{ .cwd_relative = b.pathJoin(&.{ s, "include" }) }
    else
        null;

    const system_install_path = b.option([]const u8, "install-path", "Install path (for packagers)");

    const emscripten_libc_path: ?std.Build.LazyPath = if (is_wasm) blk: {
        if (emscripten_sysroot) |s| {
            const libc_txt = b.fmt(
                "include_dir={s}/include\nsys_include_dir={s}/include\ncrt_dir={s}/lib/wasm32-emscripten\nmsvc_lib_dir=\nkernel32_lib_dir=\ngcc_dir=\ndarwin_sdk_dir=\n",
                .{ s, s, s },
            );
            const wf = b.addWriteFiles();
            break :blk wf.add("emscripten-libc.txt", libc_txt);
        }
        break :blk null;
    } else null;

    // without cross_compiling we like to reuse libluv etc at the same optimize level
    const optimize_host = if (cross_compiling) .safe else optimize;

    const use_unibilium = b.option(bool, "unibilium", "use unibilium") orelse true;

    // puc lua 5.1 is not Optimize.safe "safe"
    const optimize_lua = if (optimize == .debug or optimize == .safe) .small else optimize;

    const use_luajit = b.option(bool, "luajit", "use luajit") orelse !is_wasm;
    const lualib_name = if (use_luajit) "luajit" else "lua5.1";
    const host_use_luajit = if (cross_compiling) false else use_luajit;
    const E = enum { luajit, lua51 };

    const sys_opts = SystemIntegrationOptions{
        .lua = b.systemIntegrationOption("lua", .{}),
        .tree_sitter = b.systemIntegrationOption("tree-sitter", .{}),
        .unibilium = b.systemIntegrationOption("unibilium", .{}),
        .utf8proc = b.systemIntegrationOption("utf8proc", .{}),
        .uv = b.systemIntegrationOption("uv", .{}),
        .libghostty = b.systemIntegrationOption("libghostty", .{}),
    };
    const ci_build = b.option(bool, "ci-build", "CI build") orelse false;

    const ghostty = if (sys_opts.libghostty) null else b.lazyDependency("ghostty", .{
        .target = target,
        // Debug libghostty makes :terminal output ~100x slower.
        .optimize = if (optimize == .debug) .safe else optimize,
        .@"emit-lib-vt" = true,
        .@"emit-xcframework" = false,
    });
    // libghostty links libc only with `-Dsimd`, which doesn't build for WASM. Without libc, its
    // default allocator grows the WASM memory itself, which fails: Emscripten owns it.
    // TODO(justinmk): enable this (if still needed) after: https://github.com/ghostty-org/ghostty/discussions/15613
    // if (ghostty != null and emscripten_libc_path != null) {
    //     const vt = ghostty.?.artifact("ghostty-vt-static");
    //     vt.root_module.link_libc = true;
    //     vt.setLibCFile(emscripten_libc_path.?);
    // }

    const ziglua = b.dependency("zlua", .{
        .target = target,
        .optimize = optimize_lua,
        .lang = if (use_luajit) E.luajit else E.lua51,
        .shared = false,
    });
    const ziglua_host = if (cross_compiling) b.dependency("zlua", .{
        .target = target_host,
        .optimize = .small,
        .lang = if (host_use_luajit) E.luajit else E.lua51,
        .shared = false,
    }) else ziglua;
    var lua: ?*Compile = null;
    var libuv: ?*Compile = null;
    var libluv: ?*Compile = null;
    var libluv_host: ?*Compile = null;
    if (!sys_opts.lua) {
        // this is currently not necessary, as ziglua currently doesn't use lazy dependencies
        // to circumvent ziglua.artifact() failing in a bad way.
        lua = lazyArtifact(ziglua, "lua") orelse return;
        addEmscriptenIncludes(emscripten_include, lua.?);

        if (cross_compiling) {
            _ = lazyArtifact(ziglua_host, "lua") orelse return;
        }
    }
    if (!sys_opts.uv) {
        // NOTE: libuv on Windows depends on Windows SDK when compiled with .Debug mode
        // https://github.com/neovim/neovim/issues/36889
        const optimize_uv = if (optimize == .debug and target.result.os.tag == .windows) .safe else optimize;
        if (b.lazyDependency("libuv", .{ .target = target, .optimize = optimize_uv })) |dep| {
            libuv = dep.artifact("uv");

            if (emscripten_libc_path) |lp| libuv.?.setLibCFile(lp);
            addEmscriptenIncludes(emscripten_include, libuv.?);

            libluv = try build_lua.build_libluv(b, target, optimize, lua, libuv.?, use_luajit);

            if (libluv) |luv| addEmscriptenIncludes(emscripten_include, luv);

            libluv_host = if (cross_compiling) libluv_host: {
                const libuv_dep_host = b.lazyDependency("libuv", .{
                    .target = target_host,
                    .optimize = optimize_host,
                });
                const libuv_host = libuv_dep_host.?.artifact("uv");
                break :libluv_host try build_lua.build_libluv(
                    b,
                    target_host,
                    optimize_host,
                    ziglua_host.artifact("lua"),
                    libuv_host,
                    host_use_luajit,
                );
            } else libluv;
        }
    }

    const iconv = if (is_windows) b.lazyDependency("libiconv", .{
        .target = target,
        .optimize = optimize,
    }) else null;

    const utf8proc = if (sys_opts.utf8proc) null else b.lazyDependency("utf8proc", .{
        .target = target,
        .optimize = optimize,
    });

    const unibilium = if (use_unibilium and !sys_opts.unibilium) b.lazyDependency("unibilium", .{
        .target = target,
        .optimize = optimize,
    }) else null;

    // TODO(bfredl): fix upstream bugs with UBSAN
    const optimize_ts = .fast;
    const treesitter = if (sys_opts.tree_sitter) null else b.lazyDependency("treesitter", .{
        .target = target,
        .optimize = optimize_ts,
    });

    if (utf8proc) |dep|
        addEmscriptenIncludes(emscripten_include, dep.artifact("utf8proc"));

    if (unibilium) |dep|
        addEmscriptenIncludes(emscripten_include, dep.artifact("unibilium"));

    if (treesitter) |dep|
        addEmscriptenIncludes(emscripten_include, dep.artifact("tree-sitter"));

    const nlua0 = try build_lua.build_nlua0(
        b,
        target_host,
        optimize_host,
        host_use_luajit,
        ziglua_host,
        libluv_host,
        sys_opts,
    );

    const subdirs = [_][]const u8{
        "", // src/nvim itself
        "os/",
        "api/",
        "api/private/",
        "msgpack_rpc/",
        "tui/",
        "tui/termkey/",
        "event/",
        "eval/",
        "lib/",
        "lua/",
        "viml/",
        "viml/parser/",
    };

    // source names _relative_ src/nvim/, not including other src/ subdircs
    var nvim_sources = try std.ArrayList(gen.SourceItem).initCapacity(b.allocator, 100);
    var nvim_headers = try std.ArrayList([]u8).initCapacity(b.allocator, 100);

    // both source headers and the {module}.h.generated.h files
    var api_headers = try std.ArrayList(std.Build.LazyPath).initCapacity(b.allocator, 10);

    // TODO(bfredl): these should just become subdirs..
    const windows_only = [_][]const u8{
        "pty_proc_win.c",
        "pty_proc_win.h",
        "pty_conpty_win.c",
        "pty_conpty_win.h",
        "os_win_console.c",
        "win_defs.h",
    };
    const unix_only = [_][]const u8{ "unix_defs.h", "pty_proc_unix.c", "pty_proc_unix.h" };
    const exclude_list = if (is_windows) &unix_only else &windows_only;

    const src_dir = b.root;
    for (subdirs) |s| {
        const dir_name = b.fmt("src/nvim/{s}", .{s});
        b.dependOnDirectoryContents(b.path(dir_name));

        var dir = try src_dir.openDir(io, dir_name, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterateAssumeFirstIteration();
        const api_export = std.mem.eql(u8, s, "api/");
        const os_check = std.mem.eql(u8, s, "os/");
        entries: while (try it.next(io)) |entry| {
            if (entry.name.len < 3) continue;
            if (entry.name[0] < 'a' or entry.name[0] > 'z') continue;
            if (os_check) {
                for (exclude_list) |name| {
                    if (std.mem.eql(u8, name, entry.name)) {
                        continue :entries;
                    }
                }
            }
            if (std.mem.eql(u8, ".c", entry.name[entry.name.len - 2 ..])) {
                try nvim_sources.append(b.allocator, .{
                    .name = b.fmt("{s}{s}", .{ s, entry.name }),
                    .api_export = api_export,
                });
            }
            if (std.mem.eql(u8, ".h", entry.name[entry.name.len - 2 ..])) {
                try nvim_headers.append(b.allocator, b.fmt("{s}{s}", .{ s, entry.name }));
                if (api_export and !std.mem.eql(u8, "ui_events.in.h", entry.name)) {
                    try api_headers.append(b.allocator, b.path(b.fmt("src/nvim/{s}{s}", .{ s, entry.name })));
                }
            }
        }
    }

    const support_unittests = use_luajit;

    const gen_config = b.addWriteFiles();

    const version_lua = gen_config.add("nvim_version.lua", lua_version_info(b));

    // Note: these represent the actually resolved target and host platforms, which are often
    // more verbose than what needs to be passed in (often -Dhost=native is auto-decteted)
    // TODO(bfredl): we could include stuff like specific cpu features and os version but eh
    var config_str = b.fmt("zig build -Doptimize={s} -Dtarget={s}", .{ @tagName(optimize), try t.linuxTriple(b.graph.arena) });
    if (cross_compiling) {
        config_str = b.fmt("{s} -Dhost={s}", .{ config_str, try target_host.result.linuxTriple(b.graph.arena) });
    }

    const versiondef_step = b.addConfigHeader(.{
        .style = .{ .cmake = b.path("cmake.config/versiondef.h.in") },
    }, .{
        .NVIM_VERSION_MAJOR = version.major,
        .NVIM_VERSION_MINOR = version.minor,
        .NVIM_VERSION_PATCH = version.patch,
        .NVIM_VERSION_PRERELEASE = version.prerelease,
        .NVIM_VERSION_MEDIUM = "",
        .VERSION_STRING = "TODO", // TODO(bfredl): not sure what to put here. summary already in "config_str"
        .CONFIG = config_str,
    });
    _ = gen_config.addCopyFile(versiondef_step.getOutputFile(), "auto/versiondef.h"); // run_preprocessor() workaronnd

    const ptrwidth = t.ptrBitWidth() / 8;
    const sysconfig_step = b.addConfigHeader(.{
        .style = .{ .cmake = b.path("cmake.config/config.h.in") },
    }, .{
        .SIZEOF_INT = t.cTypeByteSize(.int),
        .SIZEOF_INTMAX_T = t.cTypeByteSize(.longlong), // TODO
        .SIZEOF_LONG = t.cTypeByteSize(.long),
        .SIZEOF_SIZE_T = ptrwidth,
        .SIZEOF_VOID_PTR = ptrwidth,

        .PROJECT_NAME = "nvim",

        .HAVE__NSGETENVIRON = is_darwin,
        .HAVE_FD_CLOEXEC = modern_unix,
        .HAVE_FSEEKO = modern_unix,
        .HAVE_LANGINFO_H = modern_unix,
        .HAVE_NL_LANGINFO_CODESET = modern_unix,
        .HAVE_NL_MSG_CAT_CNTR = t.isGnuLibC(),
        .HAVE_PWD_FUNCS = modern_unix,
        .HAVE_READLINK = modern_unix,
        .HAVE_STRNLEN = modern_unix,
        .HAVE_STRCASECMP = modern_unix,
        .HAVE_STRINGS_H = modern_unix,
        .HAVE_STRNCASECMP = modern_unix,
        .HAVE_STRPTIME = modern_unix,
        .HAVE_XATTR = is_linux,
        .HAVE_SYS_SDT_H = false,
        .HAVE_SYS_UTSNAME_H = modern_unix or is_wasm,
        .HAVE_SYS_WAIT_H = false, // unused
        .HAVE_TERMIOS_H = modern_unix,
        .HAVE_WORKING_LIBINTL = t.isGnuLibC(),
        .UNIX = modern_unix,
        .CASE_INSENSITIVE_FILENAME = is_darwin or is_windows,
        .HAVE_SYS_UIO_H = modern_unix,
        .HAVE_READV = modern_unix,
        .HAVE_DIRFD_AND_FLOCK = modern_unix,
        .HAVE_FORKPTY = modern_unix and !is_darwin, // also on Darwin but we lack the headers :(
        .HAVE_BE64TOH = modern_unix and !is_darwin,
        .ORDER_BIG_ENDIAN = t.cpu.arch.endian() == .big,
        .ENDIAN_INCLUDE_FILE = "endian.h",
        .HAVE_EXECINFO_BACKTRACE = modern_unix and !t.isMuslLibC(),
        .HAVE_BUILTIN_ADD_OVERFLOW = true,
        .HAVE_WIMPLICIT_FALLTHROUGH_FLAG = true,
        .HAVE_BITSCANFORWARD64 = null,
    });

    _ = gen_config.addCopyFile(sysconfig_step.getOutputFile(), "auto/config.h"); // run_preprocessor() workaround

    const vim_dir, const lib_dir = if (system_install_path) |path| confinstall: {
        const good_path = try replace_backslashes(b, path);
        break :confinstall .{ b.fmt("{s}/share/nvim", .{good_path}), b.fmt("{s}/lib/nvim", .{good_path}) };
    } else .{ "", "" };

    _ = gen_config.add("auto/pathdef.h", b.fmt(
        \\char *default_vim_dir = "{s}";
        \\char *default_vimruntime_dir = "";
        \\char *default_lib_dir = "{s}";
    , .{ vim_dir, lib_dir }));

    const opt_version_string = b.option(
        []const u8,
        "version-string",
        "Override Neovim version string. Default is to find out with git.",
    );
    const version_medium = if (opt_version_string) |version_string| version_string else v: {
        var code: u8 = undefined;
        const version_string = b.fmt("v{d}.{d}.{d}", .{
            version.major,
            version.minor,
            version.patch,
        });
        const git_describe_untrimmed = b.runAllowFail(&[_][]const u8{
            "git",
            "-C", try b.root.toString(b.graph.arena), // affects the --git-dir argument
            "--git-dir", ".git", // affected by the -C argument
            "describe", "--dirty", "--match", "v*.*.*", //
        }, &code, .ignore) catch {
            break :v version_string;
        };
        const git_describe = std.mem.trim(u8, git_describe_untrimmed, " \n\r");

        const num_parts = std.mem.count(u8, git_describe, "-") + 1;
        if (num_parts < 3) {
            break :v version_string; // achtung: unrecognized format
        }

        var it = std.mem.splitScalar(u8, git_describe, '-');
        const tagged_ancestor = it.first();
        _ = tagged_ancestor;
        const commit_height = it.next().?;
        const commit_id = it.next().?;
        const maybe_dirty = it.next();

        // Check that the commit hash is prefixed with a 'g' (a Git convention).
        if (commit_id.len < 1 or commit_id[0] != 'g') {
            std.debug.print("Unexpected `git describe` output: {s}\n", .{git_describe});
            break :v version_string;
        }

        const dirty_tag = if (maybe_dirty) |dirty| b.fmt("-{s}", .{dirty}) else "";

        break :v b.fmt("{s}-dev-{s}+{s}{s}", .{ version_string, commit_height, commit_id, dirty_tag });
    };

    const versiondef_git = gen_config.add("auto/versiondef_git.h", b.fmt(
        \\#define NVIM_VERSION_MEDIUM "{s}"
        \\#define NVIM_VERSION_BUILD "zig"
        \\
    , .{version_medium}));

    // TODO(zig): using getEmittedIncludeTree() is ugly af. we want unittests
    // to reuse the std.build.Module include_path thing
    var unittest_include_path: std.ArrayList(LazyPath) = try .initCapacity(b.allocator, 2);
    try unittest_include_path.append(b.allocator, b.path("src/"));
    try unittest_include_path.append(b.allocator, gen_config.getDirectory());
    if (sys_opts.lua) {
        try appendSystemIncludePath(b, &unittest_include_path, lualib_name);
    } else if (lua) |compile| {
        try unittest_include_path.append(b.allocator, compile.getEmittedIncludeTree());
    }
    if (sys_opts.uv) {
        try appendSystemIncludePath(b, &unittest_include_path, "libuv");
        try appendSystemIncludePath(b, &unittest_include_path, "libluv");
    } else {
        if (libuv) |compile| try unittest_include_path.append(b.allocator, compile.getEmittedIncludeTree());
        if (libluv) |compile| try unittest_include_path.append(b.allocator, compile.getEmittedIncludeTree());
    }
    if (sys_opts.utf8proc) {
        try appendSystemIncludePath(b, &unittest_include_path, "libutf8proc");
    } else if (utf8proc) |dep| {
        try unittest_include_path.append(b.allocator, dep.artifact("utf8proc").getEmittedIncludeTree());
    }
    if (use_unibilium) {
        if (sys_opts.unibilium) {
            try appendSystemIncludePath(b, &unittest_include_path, "unibilium");
        } else if (unibilium) |dep| {
            try unittest_include_path.append(b.allocator, dep.artifact("unibilium").getEmittedIncludeTree());
        }
    }
    if (sys_opts.tree_sitter) {
        try appendSystemIncludePath(b, &unittest_include_path, "tree-sitter");
    } else if (treesitter) |dep| {
        try unittest_include_path.append(b.allocator, dep.artifact("tree-sitter").getEmittedIncludeTree());
    }
    if (iconv) |dep| {
        try unittest_include_path.append(b.allocator, dep.artifact("iconv").getEmittedIncludeTree());
    }
    if (sys_opts.libghostty) {
        try appendSystemIncludePath(b, &unittest_include_path, "libghostty-vt");
    } else if (ghostty) |dep| {
        try unittest_include_path.append(b.allocator, dep.artifact("ghostty-vt-static").getEmittedIncludeTree());
    }

    const gen_headers, const funcs_data = try gen.nvim_gen_sources(
        b,
        nlua0,
        &nvim_sources,
        &nvim_headers,
        &api_headers,
        versiondef_git,
        version_lua,
        !cross_compiling,
    );

    const test_config_step = b.addWriteFiles();
    _ = test_config_step.add("test/cmakeconfig/paths.lua", try test_config(b));

    const test_gen_step = b.step("gen_headers", "debug: output generated headers");
    const config_install = b.addInstallDirectory(.{
        .source_dir = gen_config.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "config/",
    });
    test_gen_step.dependOn(&config_install.step);
    test_gen_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = gen_headers.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "headers/",
    }).step);

    var nvim_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const nvim_exe = if (is_wasm) b.addLibrary(.{
        .linkage = .static,
        .name = "nvim",
        .root_module = nvim_mod,
    }) else b.addExecutable(.{ .name = "nvim", .root_module = nvim_mod });
    nvim_exe.rdynamic = true; // -E
    nvim_exe.link_gc_sections = false; // prevent linker from gc:ing exported symbols #40622
    if (emscripten_libc_path) |lp| nvim_exe.setLibCFile(lp);
    if (is_wasm) nvim_exe.entry = .disabled;
    if (is_wasm) nvim_exe.linker_allow_shlib_undefined = true;

    if (sys_opts.lua) {
        nvim_exe.root_module.linkSystemLibrary(lualib_name, .{});
    } else if (lua) |compile| {
        nvim_mod.linkLibrary(compile);
    }
    if (sys_opts.uv) {
        nvim_mod.linkSystemLibrary("libuv", .{});
        nvim_mod.linkSystemLibrary("libluv", .{});
    } else {
        if (libuv) |compile| nvim_mod.linkLibrary(compile);
        if (libluv) |compile| nvim_mod.linkLibrary(compile);
    }
    if (iconv) |dep| {
        nvim_mod.linkLibrary(dep.artifact("iconv"));
    } else if (is_darwin) {
        nvim_mod.linkSystemLibrary("iconv", .{});
    }
    if (sys_opts.utf8proc) {
        nvim_mod.linkSystemLibrary("utf8proc", .{});
    } else if (utf8proc) |dep| {
        nvim_mod.linkLibrary(dep.artifact("utf8proc"));
    }
    if (use_unibilium) {
        if (sys_opts.unibilium) {
            nvim_mod.linkSystemLibrary("unibilium", .{});
        } else if (unibilium) |dep| {
            nvim_mod.linkLibrary(dep.artifact("unibilium"));
        }
    }
    if (sys_opts.tree_sitter) {
        nvim_mod.linkSystemLibrary("tree-sitter", .{});
    } else if (treesitter) |dep| {
        nvim_mod.linkLibrary(dep.artifact("tree-sitter"));
    }
    if (is_windows) {
        nvim_mod.linkSystemLibrary("netapi32", .{});
    }
    if (sys_opts.libghostty) {
        nvim_mod.linkSystemLibrary("libghostty-vt", .{});
    } else if (ghostty) |dep| {
        nvim_mod.linkLibrary(dep.artifact("ghostty-vt-static"));
        nvim_mod.addIncludePath(dep.artifact("ghostty-vt-static").getEmittedIncludeTree());
    }
    nvim_mod.addIncludePath(b.path("src"));
    nvim_mod.addIncludePath(gen_config.getDirectory());
    nvim_mod.addIncludePath(gen_headers.getDirectory());
    try build_lua.add_lua_modules(nvim_mod, use_luajit, false);

    var unit_test_sources = try std.ArrayList([]u8).initCapacity(b.allocator, 10);
    if (support_unittests) {
        var unit_test_fixtures = try src_dir.openDir(io, "test/unit/fixtures/", .{ .iterate = true });
        defer unit_test_fixtures.close(io);
        var it = unit_test_fixtures.iterateAssumeFirstIteration();
        while (try it.next(io)) |entry| {
            if (entry.name.len < 3) continue;
            if (std.mem.eql(u8, ".c", entry.name[entry.name.len - 2 ..])) {
                try unit_test_sources.append(b.allocator, b.fmt("test/unit/fixtures/{s}", .{entry.name}));
            }
        }
    }

    var filtered_sources = try std.ArrayList([]u8).initCapacity(b.allocator, nvim_sources.items.len);
    for (nvim_sources.items) |s| {
        try filtered_sources.append(b.allocator, b.fmt("src/nvim/{s}", .{s.name}));
    }
    const src_paths = try b.allocator.alloc([]u8, filtered_sources.items.len + unit_test_sources.items.len);
    @memcpy(src_paths[0..filtered_sources.items.len], filtered_sources.items);
    @memcpy(src_paths[filtered_sources.items.len..], unit_test_sources.items);

    const flags = [_][]const u8{
        "-std=gnu99",
        "-DZIG_BUILD",
        "-D_GNU_SOURCE",
        "-DGHOSTTY_STATIC",
        if (support_unittests) "-DUNIT_TESTING" else "",
        if (use_luajit) "" else "-DNVIM_VENDOR_BIT",
        if (is_windows) "-DMSWIN" else "",
        if (is_windows) "-DWIN32_LEAN_AND_MEAN" else "",
        if (is_windows) "-DUTF8PROC_STATIC" else "",
        if (use_unibilium) "-DHAVE_UNIBILIUM" else "",
        if (is_wasm) "-flto" else "",
        if (is_wasm) "-DMAKE_LIB" else "",
    };
    nvim_mod.addCSourceFiles(.{ .files = src_paths, .flags = &flags });

    nvim_mod.addCSourceFiles(.{ .files = &.{
        "src/xdiff/xdiffi.c",
        "src/xdiff/xemit.c",
        "src/xdiff/xhistogram.c",
        "src/xdiff/xpatience.c",
        "src/xdiff/xprepare.c",
        "src/xdiff/xutils.c",
        "src/cjson/lua_cjson.c",
        "src/cjson/fpconv.c",
        "src/cjson/strbuf.c",
    }, .flags = &flags });

    if (is_wasm) {
        nvim_mod.addCSourceFiles(.{ .files = &.{
            "src/wasm/wasm_stubs.c",
            "src/static_ts_registry.c",
        }, .flags = &flags });
    }

    if (is_windows) {
        nvim_mod.addWin32ResourceFile(.{ .file = b.path("src/nvim/os/nvim.rc") });
    }

    const nvim_exe_step = b.step("nvim_bin", "only the binary (not a fully working install!)");
    const nvim_exe_install = b.addInstallArtifact(nvim_exe, .{ .dest_dir = if (is_wasm) .{ .override = .{ .custom = "wasm" } } else .default });
    const gen_runtime = try runtime.nvim_gen_runtime(b, nlua0, funcs_data);

    if (is_wasm) {
        const s = emscripten_sysroot orelse @panic("-Demscripten-sysroot required for wasm target");
        const emcc = b.addSystemCommand(&.{"emcc"});
        emcc.step.dependOn(&nvim_exe.step);

        emcc.addArg("-Wl,--whole-archive");
        emcc.addFileArg(nvim_exe.getEmittedBin());
        if (lua) |l| emcc.addFileArg(l.getEmittedBin());
        if (libuv) |uv| emcc.addFileArg(uv.getEmittedBin());
        if (libluv) |luv| emcc.addFileArg(luv.getEmittedBin());
        if (utf8proc) |dep| emcc.addFileArg(dep.artifact("utf8proc").getEmittedBin());
        if (unibilium) |dep| emcc.addFileArg(dep.artifact("unibilium").getEmittedBin());
        if (treesitter) |dep| emcc.addFileArg(dep.artifact("tree-sitter").getEmittedBin());
        if (ghostty) |dep| emcc.addFileArg(dep.artifact("ghostty-vt-static").getEmittedBin());
        emcc.addArg("-Wl,--no-whole-archive");

        const merged_subdir = "wasm-runtime-merged";
        const install_static_runtime = b.addInstallDirectory(.{
            .source_dir = b.path("runtime"),
            .install_dir = .prefix,
            .install_subdir = merged_subdir,
        });
        const install_gen_runtime = b.addInstallDirectory(.{
            .source_dir = gen_runtime.getDirectory(),
            .install_dir = .prefix,
            .install_subdir = merged_subdir,
        });

        emcc.step.dependOn(&install_static_runtime.step);
        emcc.step.dependOn(&install_gen_runtime.step);

        emcc.addArgs(&.{
            b.fmt("--sysroot={s}", .{s}),
            "-lidbfs.js",
            "--profiling-funcs",
            "-sEXPORTED_FUNCTIONS=_nvim_main,_malloc,_free",
            "-Wno-undefined",
            "-sEXPORTED_RUNTIME_METHODS=stringToUTF8,lengthBytesUTF8,setValue,getValue,UTF8ToString,ENV,FS,HEAPU8,IDBFS,ccall,cwrap",
            "-sSTACK_SIZE=8388608",
            "-sINITIAL_MEMORY=268435456",
            "-sFORCE_FILESYSTEM=1",
            "-sNODERAWFS=0",
            "-sERROR_ON_UNDEFINED_SYMBOLS=1",
            "-sEXIT_RUNTIME=0",
            "-sINVOKE_RUN=0",
            "-sMODULARIZE=1",
            "-sEXPORT_NAME=createNvim",
            "--no-entry",
            "-fexceptions",
            "-flto",
            "-sSTACK_OVERFLOW_CHECK=2",
            "-sASSERTIONS=1",
            "-pthread",
            "-sSHARED_MEMORY=1",
        });

        emcc.addDirectoryArg2(b.graph.path(.install_prefix, merged_subdir), .{ .prefix = "--preload-file=", .suffix = "@/runtime" });

        emcc.addArg("-o");
        const nvim_js = emcc.addOutputFileArg("nvim.js");
        nvim_exe_step.dependOn(&b.addInstallFileWithDir(nvim_js, .bin, "nvim.js").step);
        nvim_exe_step.dependOn(&b.addInstallFileWithDir(nvim_js.dirname().path(b, "nvim.wasm"), .bin, "nvim.wasm").step);
        nvim_exe_step.dependOn(&b.addInstallFileWithDir(nvim_js.dirname().path(b, "nvim.data"), .bin, "nvim.data").step);
    } else {
        nvim_exe_step.dependOn(&nvim_exe_install.step);
    }

    const test_deps = b.step("test_deps", "test prerequisites");
    if (!is_wasm) test_deps.dependOn(&nvim_exe_install.step); // running tests doesn't require copying the static runtime, only the generated stuff
    const test_runtime_install = b.addInstallDirectory(.{
        .source_dir = gen_runtime.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "runtime/",
    });
    test_deps.dependOn(&test_runtime_install.step);

    const nvim_dev = b.step("nvim_dev", "build the editor for development");
    b.default_step = nvim_dev;

    if (!is_wasm) nvim_dev.dependOn(&nvim_exe_install.step);
    nvim_dev.dependOn(&test_runtime_install.step);

    // run from dev environment
    const run_cmd = b.addRunArtifact(nvim_exe);
    run_cmd.setEnvironmentVariable("VIMRUNTIME", try (try b.root.join(b.graph.arena, "runtime")).toString(b.graph.arena));
    run_cmd.step.dependOn(nvim_dev);

    // a little hacky. something like "nvim --rtp {foo}" would be useful..
    run_cmd.addArg("--cmd");
    run_cmd.addDecoratedDirectoryArg(
        "let &rtp = &rtp.','.fnamemodify('",
        b.graph.path(.install_prefix, "runtime"),
        "', ':p')",
    );

    run_cmd.addPassthruArgs();
    const run_step = b.step("run_dev", "run the editor (for development)");
    run_step.dependOn(&run_cmd.step);

    // installation
    const install = b.getInstallStep();
    if (!is_wasm) install.dependOn(&nvim_exe_install.step);
    b.installDirectory(.{
        .source_dir = b.path("runtime/"),
        .install_dir = .prefix,
        .install_subdir = "share/nvim/runtime/",
    });
    b.installDirectory(.{
        .source_dir = gen_runtime.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "share/nvim/runtime/",
    });

    test_deps.dependOn(test_fixture(b, "shell-test", false, false, null, target, optimize, &flags));
    test_deps.dependOn(test_fixture(b, "tty-test", true, sys_opts.uv, libuv, target, optimize, &flags));
    test_deps.dependOn(test_fixture(b, "pwsh-test", false, false, null, target, optimize, &flags));
    test_deps.dependOn(test_fixture(b, "printargs-test", false, false, null, target, optimize, &flags));
    test_deps.dependOn(test_fixture(b, "printenv-test", false, false, null, target, optimize, &flags));
    test_deps.dependOn(test_fixture(b, "streams-test", true, sys_opts.uv, libuv, target, optimize, &flags));

    // tee: vendored in src/tee/
    const tee_exe = b.addExecutable(.{
        .name = "tee",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    tee_exe.root_module.addCSourceFile(.{ .file = b.path("src/tee/tee.c") });
    test_deps.dependOn(&b.addInstallArtifact(tee_exe, .{}).step);

    // xxd - hex dump utility (vendored from Vim)
    const xxd_exe = b.addExecutable(.{
        .name = "xxd",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    xxd_exe.root_module.addCSourceFile(.{ .file = b.path("src/xxd/xxd.c") });
    test_deps.dependOn(&b.addInstallArtifact(xxd_exe, .{}).step);

    const parser_deps = b.step("parsers", "build tree-sitter parsers");
    test_runtime_install.step.dependOn(parser_deps);
    install.dependOn(parser_deps);

    const parser_c = b.dependency("treesitter_c", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "c", parser_c.path("."), false, target, optimize_ts));

    const parser_diff = b.dependency("treesitter_diff", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "diff", parser_diff.path("."), false, target, optimize_ts));

    const parser_markdown = b.dependency("treesitter_markdown", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "markdown", parser_markdown.path("tree-sitter-markdown/"), true, target, optimize_ts));
    parser_deps.dependOn(add_ts_parser(b, "markdown_inline", parser_markdown.path("tree-sitter-markdown-inline/"), true, target, optimize_ts));

    const parser_vim = b.dependency("treesitter_vim", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "vim", parser_vim.path("."), true, target, optimize_ts));

    const parser_vimdoc = b.dependency("treesitter_vimdoc", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "vimdoc", parser_vimdoc.path("."), false, target, optimize_ts));

    const parser_lua = b.dependency("treesitter_lua", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "lua", parser_lua.path("."), true, target, optimize_ts));

    const parser_query = b.dependency("treesitter_query", .{ .target = target, .optimize = optimize_ts });
    parser_deps.dependOn(add_ts_parser(b, "query", parser_query.path("."), false, target, optimize_ts));

    if (is_wasm) {
        const WasmTsParser = struct {
            name: []const u8,
            dir: LazyPath,
            has_scanner: bool,
        };
        const wasm_ts_parsers = [_]WasmTsParser{
            .{ .name = "lua", .dir = parser_lua.path("."), .has_scanner = true },
            .{ .name = "c", .dir = parser_c.path("."), .has_scanner = false },
            .{ .name = "diff", .dir = parser_diff.path("."), .has_scanner = false },
            .{ .name = "markdown", .dir = parser_markdown.path("tree-sitter-markdown/"), .has_scanner = true },
            .{ .name = "markdown_inline", .dir = parser_markdown.path("tree-sitter-markdown-inline/"), .has_scanner = true },
            .{ .name = "vim", .dir = parser_vim.path("."), .has_scanner = true },
            .{ .name = "vimdoc", .dir = parser_vimdoc.path("."), .has_scanner = false },
            .{ .name = "query", .dir = parser_query.path("."), .has_scanner = false },
        };

        for (wasm_ts_parsers) |p| {
            nvim_mod.addCSourceFile(.{
                .file = p.dir.path(b, "src/parser.c"),
                .flags = &flags,
            });
            if (p.has_scanner) {
                nvim_mod.addCSourceFile(.{
                    .file = p.dir.path(b, "src/scanner.c"),
                    .flags = &flags,
                });
            }
            nvim_mod.addIncludePath(p.dir.path(b, "src"));
        }
    }
    var unit_headers: ?[]const LazyPath = null;
    if (support_unittests) {
        try unittest_include_path.append(b.allocator, gen_headers.getDirectory());
        unit_headers = unittest_include_path.items;
    }
    try tests.test_steps(
        b,
        nvim_exe,
        test_deps,
        test_config_step.getDirectory(),
        unit_headers,
    );

    try lint.addSteps(
        b,
        target,
        nvim_exe_install,
        nvim_sources.items,
        nvim_headers.items,
        ci_build,
        unittest_include_path.items,
        &flags,
    );
}

pub fn test_fixture(
    b: *std.Build,
    name: []const u8,
    use_libuv: bool,
    use_system_libuv: bool,
    libuv: ?*std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    flags: []const []const u8,
) *std.Build.Step {
    var root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const fixture = b.addExecutable(.{ .name = name, .root_module = root_module });
    const source = if (std.mem.eql(u8, name, "pwsh-test")) "shell-test" else name;
    if (std.mem.eql(u8, name, "printenv-test")) {
        fixture.mingw_unicode_entry_point = true; // uses UNICODE on WINDOWS :scream:
    }

    root_module.addCSourceFile(.{
        .file = b.path(b.fmt("./test/functional/fixtures/{s}.c", .{source})),
        .flags = flags,
    });
    if (use_libuv) {
        if (use_system_libuv) {
            root_module.linkSystemLibrary("libuv", .{});
        } else if (libuv) |uv| {
            root_module.linkLibrary(uv);
        }
    }
    return &b.addInstallArtifact(fixture, .{}).step;
}

pub fn add_ts_parser(
    b: *std.Build,
    name: []const u8,
    parser_dir: LazyPath,
    scanner: bool,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step {
    var root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const parser = b.addLibrary(.{
        .name = name,
        .linkage = .dynamic,
        .root_module = root_module,
    });
    root_module.addCSourceFile(.{ .file = parser_dir.path(b, "src/parser.c") });
    if (scanner) root_module.addCSourceFile(.{ .file = parser_dir.path(b, "src/scanner.c") });
    root_module.addIncludePath(parser_dir.path(b, "src"));

    return &b.addInstallArtifact(parser, .{ .dest_sub_path = b.fmt("nvim/parser/{s}.so", .{name}) }).step;
}

pub fn lua_version_info(b: *std.Build) []u8 {
    const v = version;
    return b.fmt(
        \\return {{
        \\  {{"major", {}}},
        \\  {{"minor", {}}},
        \\  {{"patch", {}}},
        \\  {{"prerelease", {}}},
        \\  {{"api_level", {}}},
        \\  {{"api_compatible", {}}},
        \\  {{"api_prerelease", {}}},
        \\}}
    , .{
        v.major,
        v.minor,
        v.patch,
        v.prerelease.len > 0,
        v.api_level,
        v.api_level_compat,
        v.api_prerelease,
    });
}

/// Replace all backslashes in `input` with with forward slashes when the target is Windows.
/// Returned memory is stored in `b.graph.arena`.
fn replace_backslashes(b: *std.Build, input: []const u8) ![]const u8 {
    return if (b.graph.host.result.os.tag == .windows)
        std.mem.replaceOwned(u8, b.graph.arena, input, "\\", "/")
    else
        input;
}

pub fn test_config(b: *std.Build) ![]u8 {
    const src_path = try b.root.toString(b.graph.arena);

    // we don't use test/cmakeconfig/paths.lua.in because it contains cmake specific logic
    return b.fmt(
        \\local M = {{}}
        \\
        \\M.apple_sysroot = ""
        \\M.translations_enabled = "$ENABLE_TRANSLATIONS" == "ON"
        \\M.is_asan = "$ENABLE_ASAN_UBSAN" == "ON"
        \\M.is_zig_build = true
        \\M.test_build_dir = _G.nvim_build_dir -- command line arg
        \\M.test_source_path = "{[src_path]s}"
        \\M.test_lua_prg = ""
        \\M.test_luajit_prg = ""
        \\ -- include path passed on the cmdline, see test/runner.lua
        \\M.include_paths = _G.c_include_path or {{}}
        \\
        \\return M
    , .{ .src_path = try replace_backslashes(b, src_path) });
}

fn appendSystemIncludePath(
    b: *std.Build,
    path: *std.ArrayList(LazyPath),
    system_name: []const u8,
) !void {
    var code: u8 = 0;
    const stdout = try b.runAllowFail(
        &[_][]const u8{ "pkg-config", system_name, "--cflags-only-I", "--keep-system-cflags" },
        &code,
        .ignore,
    );
    if (code != 0) return error.PkgConfigFailed;
    var arg_it = std.mem.tokenizeAny(u8, stdout, " \r\n\t");
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-I")) {
            // -I /foo/bar
            const dir = arg_it.next() orelse return error.PkgConfigInvalidOutput;
            try path.append(b.allocator, .{ .cwd_relative = dir });
        } else if (std.mem.startsWith(u8, arg, "-I")) {
            // -I/foo/bar
            const dir = arg[("-I".len)..];
            try path.append(b.allocator, .{ .cwd_relative = dir });
        }
    }
}

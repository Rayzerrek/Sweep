const std = @import("std");

fn addWindowsIncludePaths(b: *std.Build, module: *std.Build.Module) void {
    for ([_][]const u8{
        "src/windows/platform",
        "src/windows/window",
        "src/windows/dialogs",
        "src/windows/renderer",
        "src/windows/pty",
    }) |path| {
        module.addIncludePath(b.path(path));
    }
}

fn addLua(b: *std.Build, module: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) void {
    const source = b.path("vendor/lua-5.4.8/src");
    const translate = b.addTranslateC(.{
        .root_source_file = source.path(b, "lua.h"),
        .target = target,
        .optimize = optimize,
    });
    module.addImport("lua", translate.createModule());
    module.addIncludePath(source);
    module.addCSourceFiles(.{
        .root = source,
        .files = &.{
            "lapi.c",    "lcode.c",  "lctype.c",  "ldebug.c", "ldo.c",     "ldump.c",
            "lfunc.c",   "lgc.c",    "llex.c",    "lmem.c",   "lobject.c", "lopcodes.c",
            "lparser.c", "lstate.c", "lstring.c", "ltable.c", "ltm.c",     "lundump.c",
            "lvm.c",     "lzio.c",   "lauxlib.c",
        },
        .flags = &.{"-std=c99"},
    });
    module.addCSourceFile(.{ .file = b.path("src/config/lua_guard.c"), .flags = &.{"-std=c99"} });
    if (target.result.os.tag == .linux) module.linkSystemLibrary("m", .{ .use_pkg_config = .no });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{
            .cpu_arch = .x86_64,
            .os_tag = .windows,
            .abi = .gnu,
        },
    });
    const optimize = b.standardOptimizeOption(.{
        .preferred_optimize_mode = .safe,
    });
    const version = b.option([]const u8, "version", "Application version embedded in the installer") orelse "0.3-preview1";

    // Pure Zig core tests (runs on host without Win32/D3D12 dependencies).
    const core_test_module = b.createModule(.{
        .root_source_file = b.path("src/zig/core_tests.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const core_tests = b.addTest(.{
        .name = "sweep-core-tests",
        .root_module = core_test_module,
    });
    const run_core_tests = b.addRunArtifact(core_tests);
    const installer_test_module = b.createModule(.{
        .root_source_file = b.path("src/installer/setup_logic.zig"),
        .target = b.graph.host,
        .optimize = .safe,
    });
    const installer_tests = b.addTest(.{
        .name = "sweep-installer-tests",
        .root_module = installer_test_module,
    });
    const run_installer_tests = b.addRunArtifact(installer_tests);
    const test_core_step = b.step("test-core", "Run pure Zig editor and workspace unit tests");
    test_core_step.dependOn(&run_core_tests.step);
    test_core_step.dependOn(&run_installer_tests.step);

    const config_test_module = b.createModule(.{
        .root_source_file = b.path("src/zig/config_tests.zig"),
        .target = b.graph.host,
        .optimize = .safe,
        .link_libc = true,
    });
    addLua(b, config_test_module, b.graph.host, .safe);
    const config_tests = b.addTest(.{
        .name = "sweep-config-tests",
        .root_module = config_test_module,
    });
    const run_config_tests = b.addRunArtifact(config_tests);
    b.step("test-config", "Run Lua configuration unit tests").dependOn(&run_config_tests.step);

    // Translate C headers for libghostty-vt and the Sweep platform C ABI.
    const ghostty_translate = b.addTranslateC(.{
        .root_source_file = b.path("vendor/include/ghostty/vt.h"),
        .target = target,
        .optimize = optimize,
    });
    ghostty_translate.addIncludePath(b.path("vendor/include"));

    const platform_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/windows/platform/sweep_platform.h"),
        .target = target,
        .optimize = optimize,
    });
    platform_translate.addIncludePath(b.path("src/windows/platform"));

    const app_module = b.createModule(.{
        .root_source_file = b.path("src/zig/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    app_module.addImport("ghostty_vt", ghostty_translate.createModule());
    app_module.addImport("sweep_platform", platform_translate.createModule());
    addLua(b, app_module, target, optimize);
    addWindowsIncludePaths(b, app_module);
    app_module.addIncludePath(b.path("vendor/include"));

    const cpp_flags = &.{
        "-std=c++23",
        "-fno-exceptions",
        "-fno-rtti",
        "-DUNICODE",
        "-D_UNICODE",
        "-Wall",
        "-Wextra",
        "-Werror",
    };

    for ([_][]const u8{
        "src/windows/platform/windows_system.cpp",
        "src/windows/platform/windows_workspace_watch.cpp",
        "src/windows/platform/windows_lsp.cpp",
        "src/windows/platform/windows_formatter.cpp",
        "src/windows/pty/windows_conpty.cpp",
        "src/windows/pty/windows_pty.cpp",
        "src/windows/renderer/font_manager.cpp",
        "src/windows/renderer/glyph_renderer.cpp",
        "src/windows/renderer/windows_renderer.cpp",
        "src/windows/dialogs/windows_dialog.cpp",
        "src/windows/dialogs/dialog_controls.cpp",
        "src/windows/dialogs/dialog_paint.cpp",
        "src/windows/window/windows_window.cpp",
    }) |cpp_file| {
        app_module.addCSourceFile(.{
            .file = b.path(cpp_file),
            .flags = cpp_flags,
        });
    }

    for ([_][]const u8{
        "user32",
        "kernel32",
        "gdi32",
        "d2d1",
        "dwrite",
        "dwmapi",
        "ole32",
        "windowscodecs",
        "uuid",
        "advapi32",
        "shell32",
        "comctl32",
        "uxtheme",
    }) |lib| {
        app_module.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }

    const exe = b.addExecutable(.{
        .name = "sweep",
        .root_module = app_module,
    });
    exe.subsystem = .windows;
    exe.root_module.addWin32ResourceFile(.{ .file = b.path("assets/sweep.rc") });
    b.installArtifact(exe);

    const install_ghostty = b.addInstallBinFile(b.path("vendor/libghostty/ghostty-vt.dll"), "ghostty-vt.dll");
    const install_conpty = b.addInstallBinFile(b.path("vendor/conpty/conpty.dll"), "conpty.dll");
    const install_openconsole = b.addInstallBinFile(b.path("vendor/conpty/OpenConsole.exe"), "OpenConsole.exe");
    b.getInstallStep().dependOn(&install_ghostty.step);
    b.getInstallStep().dependOn(&install_conpty.step);
    b.getInstallStep().dependOn(&install_openconsole.step);

    const run_cmd = b.addSystemCommand(&.{"zig-out/bin/sweep.exe"});
    run_cmd.step.dependOn(b.getInstallStep());
    b.step("run", "Run the Sweep code editor").dependOn(&run_cmd.step);

    // Standalone onboarding & setup installer (sweep-setup.exe).
    const pack_module = b.createModule(.{
        .root_source_file = b.path("tools/pack_payload.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    });
    const pack_tool = b.addExecutable(.{
        .name = "pack-payload",
        .root_module = pack_module,
    });
    const run_pack = b.addRunArtifact(pack_tool);
    const payload_bin = run_pack.addOutputFileArg("sweep_payload.bin");
    run_pack.addArg(version);
    run_pack.addPrefixedFileArg("sweep.exe=", exe.getEmittedBin());
    run_pack.addPrefixedFileArg("ghostty-vt.dll=", b.path("vendor/libghostty/ghostty-vt.dll"));
    run_pack.addPrefixedFileArg("conpty.dll=", b.path("vendor/conpty/conpty.dll"));
    run_pack.addPrefixedFileArg("OpenConsole.exe=", b.path("vendor/conpty/OpenConsole.exe"));
    run_pack.addPrefixedFileArg("THIRD-PARTY-NOTICES.md=", b.path("../THIRD-PARTY-NOTICES.md"));

    const setup_module = b.createModule(.{
        .root_source_file = b.path("src/installer/setup_main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    setup_module.addAnonymousImport("payload", .{ .root_source_file = payload_bin });
    setup_module.addIncludePath(b.path("src/installer"));
    setup_module.addIncludePath(b.path("src/windows/platform"));
    setup_module.addCSourceFile(.{ .file = b.path("src/installer/setup_win32.cpp"), .flags = cpp_flags });
    setup_module.addCSourceFile(.{ .file = b.path("src/installer/setup_ui.cpp"), .flags = cpp_flags });
    setup_module.addWin32ResourceFile(.{ .file = b.path("assets/setup.rc") });
    for ([_][]const u8{
        "user32",
        "kernel32",
        "gdi32",
        "d2d1",
        "dwrite",
        "dwmapi",
        "ole32",
        "shell32",
        "advapi32",
        "comctl32",
        "uuid",
    }) |lib| {
        setup_module.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }

    const setup_exe = b.addExecutable(.{
        .name = "sweep-setup",
        .root_module = setup_module,
    });
    setup_exe.subsystem = .windows;
    const install_setup = b.addInstallArtifact(setup_exe, .{});
    b.step("installer", "Build standalone Sweep onboarding installer").dependOn(&install_setup.step);

    const run_installer = b.addSystemCommand(&.{"zig-out/bin/sweep-setup.exe"});
    run_installer.step.dependOn(&install_setup.step);
    b.step("run-installer", "Run the Sweep onboarding installer").dependOn(&run_installer.step);

    // Full test suite (includes core tests).
    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_installer_tests.step);
    test_step.dependOn(&run_config_tests.step);

    if (b.graph.host.result.os.tag == .windows) {
        const windows_test_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .abi = .gnu }),
            .optimize = .ReleaseSafe,
            .link_libc = true,
        });
        windows_test_module.addCSourceFiles(.{
            .root = b.path("src/windows/platform"),
            .files = &.{ "windows_system.cpp", "windows_system_tests.cpp" },
            .flags = cpp_flags,
        });
        for ([_][]const u8{ "user32", "kernel32", "ole32", "uuid", "advapi32", "shell32" }) |lib| {
            windows_test_module.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        }
        const windows_tests = b.addExecutable(.{ .name = "sweep-windows-system-tests", .root_module = windows_test_module });
        const run_windows_tests = b.addRunArtifact(windows_tests);
        b.step("test-windows", "Run Windows system integration tests").dependOn(&run_windows_tests.step);
        test_step.dependOn(&run_windows_tests.step);

        const bench_module = b.createModule(.{
            .root_source_file = b.path("src/zig/perf_bench.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseFast,
        });
        const bench_exe = b.addExecutable(.{
            .name = "sweep-perf-bench",
            .root_module = bench_module,
        });
        const run_bench = b.addRunArtifact(bench_exe);
        b.step("bench", "Run Zig core performance benchmarks").dependOn(&run_bench.step);

        const rbench_module = b.createModule(.{
            .target = b.resolveTargetQuery(.{ .abi = .gnu }),
            .optimize = .ReleaseFast,
            .link_libc = true,
        });
        addWindowsIncludePaths(b, rbench_module);
        rbench_module.addCSourceFiles(.{
            .root = b.path("src/windows/renderer"),
            .files = &.{ "font_manager.cpp", "glyph_renderer.cpp", "renderer_bench.cpp" },
            .flags = cpp_flags,
        });
        for ([_][]const u8{ "user32", "kernel32", "gdi32", "d2d1", "dwrite", "ole32", "windowscodecs", "uuid" }) |lib| {
            rbench_module.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
        }
        const rbench_exe = b.addExecutable(.{
            .name = "sweep-renderer-bench",
            .root_module = rbench_module,
        });
        const run_rbench = b.addRunArtifact(rbench_exe);
        b.step("bench-renderer", "Run Windows renderer performance benchmarks").dependOn(&run_rbench.step);
    }
}

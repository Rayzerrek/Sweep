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
    const source = b.dependency("lua", .{}).path("lua-5.4.8/src");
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
    b.step("test-core", "Run pure Zig editor and workspace unit tests").dependOn(&run_core_tests.step);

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
        "d3d12",
        "dxgi",
        "dcomp",
        "dwmapi",
        "ole32",
        "windowscodecs",
        "uuid",
        "advapi32",
        "bcrypt",
        "userenv",
        "shell32",
        "comctl32",
        "gdiplus",
        "uxtheme",
    }) |lib| {
        app_module.linkSystemLibrary(lib, .{ .use_pkg_config = .no });
    }

    const exe = b.addExecutable(.{
        .name = "sweep",
        .root_module = app_module,
    });
    exe.subsystem = .windows;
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

    // Full test suite (includes core tests).
    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_config_tests.step);
}

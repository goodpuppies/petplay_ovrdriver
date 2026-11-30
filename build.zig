const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // SteamVR loads the shim, which loads the driver beside it and swaps in rebuilds of it
    // (src/shim.zig, HOT-RELOAD.md).
    const shim = b.addLibrary(.{ .name = "driver_petplay", .linkage = .dynamic, .root_module = b.createModule(.{ .root_source_file = b.path("src/shim.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    const install = b.addInstallFile(shim.getEmittedBin(), "petplay/bin/linux64/driver_petplay.so");
    b.getInstallStep().dependOn(&install.step);
    const driver = b.addLibrary(.{ .name = "driver_petplay_impl", .linkage = .dynamic, .root_module = b.createModule(.{ .root_source_file = b.path("src/driver.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    driver.root_module.addIncludePath(b.path("vendor/vulkan"));
    const install_impl = b.addInstallFile(driver.getEmittedBin(), "petplay/bin/linux64/driver_petplay_impl.so");
    b.getInstallStep().dependOn(&install_impl.step);
    b.installFile("driver.vrdrivermanifest", "petplay/driver.vrdrivermanifest");
    b.installFile("resources/settings/default.vrsettings", "petplay/resources/settings/default.vrsettings");
    b.installFile("resources/input/synthetic_controller_profile.json", "petplay/resources/input/synthetic_controller_profile.json");
    b.installFile("resources/input/touch_emulation_profile.json", "petplay/resources/input/touch_emulation_profile.json");
    b.installDirectory(.{ .source_dir = b.path("resources/rendermodels"), .install_dir = .prefix, .install_subdir = "petplay/resources/rendermodels" });
    const capture = b.addLibrary(.{ .name = "petplay_capture", .linkage = .dynamic, .root_module = b.createModule(.{ .root_source_file = b.path("src/capture_layer.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    capture.root_module.addIncludePath(b.path("vendor/vulkan"));
    const capture_install = b.addInstallArtifact(capture, .{});
    const capture_step = b.step("capture-layer", "Build optional request-driven Vulkan readback diagnostic");
    capture_step.dependOn(&capture_install.step);
    const capture_test = b.addTest(.{ .use_llvm = true, .use_lld = true, .root_module = b.createModule(.{ .root_source_file = b.path("src/capture_layer.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    capture_test.root_module.addIncludePath(b.path("vendor/vulkan"));
    capture_step.dependOn(&b.addRunArtifact(capture_test).step);
    const actor = b.addExecutable(.{ .name = "petplay_ovrdriver_actor", .use_llvm = true, .use_lld = true, .root_module = b.createModule(.{ .root_source_file = b.path("src/actor_host.zig"), .target = target, .optimize = optimize }) });
    actor.root_module.addIncludePath(b.path("vendor/vulkan"));
    actor.root_module.link_libc = true;
    b.installArtifact(actor);
    const testlib = b.addLibrary(.{ .name = "petplay_abi_test", .linkage = .dynamic, .root_module = b.createModule(.{ .root_source_file = b.path("src/test_root.zig"), .target = target, .optimize = optimize, .link_libc = true }) });
    testlib.root_module.addIncludePath(b.path("vendor/vulkan"));
    const consumer = b.addExecutable(.{ .name = "abi_consumer", .use_lld = true, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true }) });
    consumer.root_module.addIncludePath(b.path("vendor/openvr"));
    consumer.root_module.addCSourceFiles(.{ .files = &.{"tests/abi_consumer.cpp"}, .flags = &.{ "-std=c++20", "-fno-rtti", "-UNDEBUG" } });
    b.installArtifact(consumer);
    b.installArtifact(testlib);
    const run = b.addRunArtifact(consumer);
    run.addFileArg(testlib.getEmittedBin());
    const test_step = b.step("test", "Validate pure Zig ABI with official-header C++ consumer (no SteamVR)");
    test_step.dependOn(&run.step);
    const reload_test = b.addExecutable(.{ .name = "hot_reload_test", .use_lld = true, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .link_libcpp = true }) });
    reload_test.root_module.addIncludePath(b.path("vendor/openvr"));
    reload_test.root_module.addCSourceFiles(.{ .files = &.{"tests/hot_reload_test.cpp"}, .flags = &.{ "-std=c++20", "-UNDEBUG" } });
    const run_reload = b.addRunArtifact(reload_test);
    run_reload.addFileArg(shim.getEmittedBin());
    run_reload.addFileArg(driver.getEmittedBin());
    test_step.dependOn(&run_reload.step);
    const protocol_test = b.addTest(.{ .use_llvm = true, .use_lld = true, .root_module = b.createModule(.{
        .root_source_file = b.path("src/actor_test.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    protocol_test.root_module.addIncludePath(b.path("vendor/vulkan"));
    protocol_test.root_module.link_libc = true;
    const motion_tests = b.addTest(.{ .use_llvm = true, .use_lld = true, .root_module = b.createModule(.{ .root_source_file = b.path("src/motion.zig"), .target = target, .optimize = optimize }) });
    test_step.dependOn(&b.addRunArtifact(motion_tests).step);
    const run_protocol = b.addRunArtifact(protocol_test);
    test_step.dependOn(&run_protocol.step);
    const transport_test = b.addSystemCommand(&.{ "python3", b.pathFromRoot("tests/transport_test.py") });
    transport_test.addFileArg(actor.getEmittedBin());
    test_step.dependOn(&transport_test.step);
}

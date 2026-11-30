//! `driver_petplay.so`, the library SteamVR loads. It stays the same while the driver itself,
//! `driver_petplay_impl.so` beside it, is rebuilt and swapped in with SteamVR running
//! (HOT-RELOAD.md).
//!
//! SteamVR only ever holds this library's objects: the provider, each device and the display
//! components are stand-ins that forward every call to the current build's own object. The build
//! sees SteamVR through stand-ins too: the host recognises a device it registers again by serial,
//! and the input interface hands back an existing component instead of creating it twice. So a
//! new build starts through its ordinary init, and the shim replays each device's activation.
//! Runtime state (held poses, inputs, eyes, the control socket and its session) travels in the
//! handover (handover.zig). Swapping is an atomic pointer store: a call already running finishes
//! on the build it started on, which is never unloaded.
//!
//! In vrcompositor (the compositor plugin) the shim only loads the build once and steps aside.
const std = @import("std");
const linux = std.os.linux;
const abi = @import("abi.zig");
const api = @import("impl_api.zig");

const Dl_info = extern struct { fname: ?[*:0]const u8, fbase: ?*anyopaque, sname: ?[*:0]const u8, saddr: ?*anyopaque };
extern "c" fn dladdr(address: *const anyopaque, info: *Dl_info) c_int;
extern "c" fn dlopen(path: [*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: *anyopaque, name: [*:0]const u8) ?*anyopaque;
extern "c" fn dlerror() ?[*:0]const u8;
const RTLD_NOW = 2;

// --- The current build --------------------------------------------------------------------

var impl: ?*const api.ImplApi = null;
var impl_path: [512:0]u8 = @splat(0);
var log: ?*abi.DriverLog = null;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    const line = std.fmt.bufPrintZ(&buffer, "PetPlay driver: " ++ fmt, args) catch return;
    if (log) |l| l.vtable.log(l, line) else std.debug.print("{s}\n", .{line});
}

/// `driver_petplay_impl.so` in this library's own directory.
fn findImpl() bool {
    var info: Dl_info = undefined;
    if (dladdr(@ptrCast(&HmdDriverFactory), &info) == 0) return false;
    const self_path = std.mem.span(info.fname orelse return false);
    const dir = std.fs.path.dirname(self_path) orelse return false;
    _ = std.fmt.bufPrintZ(&impl_path, "{s}/driver_petplay_impl.so", .{dir}) catch return false;
    return true;
}

fn open(path: [*:0]const u8) ?*const api.ImplApi {
    const handle = dlopen(path, RTLD_NOW) orelse {
        say("cannot load {s}: {s}", .{ path, dlerror() orelse "?" });
        return null;
    };
    const entry: *const fn () callconv(.c) *const api.ImplApi = @ptrCast(dlsym(handle, "petplay_impl_api") orelse {
        say("{s} has no petplay_impl_api", .{path});
        return null;
    });
    const loaded = entry();
    if (loaded.contract != api.contract) {
        say("{s} speaks contract {d}, the shim {d}: restart SteamVR to load it", .{ path, loaded.contract, api.contract });
        return null;
    }
    return loaded;
}

/// The first build, from its own path. A rebuilt file at the same path would come back as the
/// already loaded library, so reloads go through a private copy instead (`loadCopy`).
fn ensureImpl() ?*const api.ImplApi {
    if (impl) |i| return i;
    if (!findImpl()) return null;
    impl = open(&impl_path);
    return impl;
}

/// A fresh copy of the build file in a memfd, so dlopen sees a new library.
fn loadCopy() ?*const api.ImplApi {
    const source_rc = linux.openat(linux.AT.FDCWD, &impl_path, .{ .CLOEXEC = true }, 0);
    if (linux.errno(source_rc) != .SUCCESS) return null;
    const source: i32 = @intCast(source_rc);
    defer _ = linux.close(source);
    const copy_rc = linux.memfd_create("driver_petplay_impl", 0);
    if (linux.errno(copy_rc) != .SUCCESS) return null;
    const copy: i32 = @intCast(copy_rc);
    // Kept open: dlopen of /proc/self/fd/N needs it, and the mapping outlives it anyway.
    var buffer: [64 * 1024]u8 = undefined;
    while (true) {
        const n = linux.read(source, &buffer, buffer.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS) return null;
        if (n == 0) break;
        var written: usize = 0;
        while (written < n) {
            const w = linux.write(copy, buffer[written..n].ptr, n - written);
            if (linux.errno(w) != .SUCCESS) return null;
            written += w;
        }
    }
    var path: [64:0]u8 = @splat(0);
    _ = std.fmt.bufPrintZ(&path, "/proc/self/fd/{d}", .{copy}) catch return null;
    return open(&path);
}

// --- Generic forwarding stand-ins -----------------------------------------------------------

/// A stand-in for an interface object (`Obj` with a vtable of `Methods`): SteamVR holds this,
/// each call goes to `target`, the current build's own object.
fn Stand(comptime Obj: type, comptime Methods: type) type {
    return extern struct {
        const Self = @This();
        vtable: *const Methods = &table.methods,
        target: ?*Obj = null,

        pub fn current(self: *Self) ?*Obj {
            return @atomicLoad(?*Obj, &self.target, .acquire);
        }
        pub fn point(self: *Self, target: ?*Obj) void {
            @atomicStore(?*Obj, &self.target, target, .release);
        }
        pub fn obj(self: *Self) *Obj {
            return @ptrCast(self);
        }
        const table: abi.Table(Methods) = blk: {
            var methods: Methods = undefined;
            for (@typeInfo(Methods).@"struct".fields) |field| @field(methods, field.name) = forward(field.name);
            break :blk .{ .methods = methods };
        };
        fn forward(comptime name: []const u8) @FieldType(Methods, name) {
            const info = @typeInfo(@typeInfo(@FieldType(Methods, name)).pointer.child).@"fn";
            const R = info.return_type.?;
            const P = info.params;
            const Call = struct {
                fn to(o: *Obj) *Obj {
                    const self: *Self = @ptrCast(@alignCast(o));
                    return self.current().?;
                }
                fn run(t: *Obj, args: anytype) R {
                    return @call(.auto, @field(t.vtable, name), .{t} ++ args);
                }
            };
            return switch (P.len) {
                1 => &struct {
                    fn f(o: P[0].type.?) callconv(.c) R {
                        return Call.run(Call.to(o), .{});
                    }
                }.f,
                2 => &struct {
                    fn f(o: P[0].type.?, a: P[1].type.?) callconv(.c) R {
                        return Call.run(Call.to(o), .{a});
                    }
                }.f,
                3 => &struct {
                    fn f(o: P[0].type.?, a: P[1].type.?, b: P[2].type.?) callconv(.c) R {
                        return Call.run(Call.to(o), .{ a, b });
                    }
                }.f,
                4 => &struct {
                    fn f(o: P[0].type.?, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?) callconv(.c) R {
                        return Call.run(Call.to(o), .{ a, b, c });
                    }
                }.f,
                5 => &struct {
                    fn f(o: P[0].type.?, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?, d: P[4].type.?) callconv(.c) R {
                        return Call.run(Call.to(o), .{ a, b, c, d });
                    }
                }.f,
                6 => &struct {
                    fn f(o: P[0].type.?, a: P[1].type.?, b: P[2].type.?, c: P[3].type.?, d: P[4].type.?, e: P[5].type.?) callconv(.c) R {
                        return Call.run(Call.to(o), .{ a, b, c, d, e });
                    }
                }.f,
                else => @compileError("add an arity for " ++ name),
            };
        }
    };
}

const Display = Stand(abi.Display, abi.DisplayMethods);
const VirtualDisplay = Stand(abi.VirtualDisplay, abi.VirtualDisplayMethods);

// --- Devices --------------------------------------------------------------------------------

/// A device SteamVR knows by serial, with the components it was handed.
const Device = struct {
    stand: Stand(abi.Device, DeviceMethods) = .{},
    serial: [64:0]u8 = @splat(0),
    /// SteamVR's index once it activated the device; the shim replays it on a new build.
    index: ?u32 = null,
    display: Display = .{},
    virtual_display: VirtualDisplay = .{},
    /// Which component names SteamVR asked for and got (display, virtual display).
    gave_display: bool = false,
    gave_virtual_display: bool = false,
    /// The next build's object while a reload is in progress.
    pending: ?*abi.Device = null,
};
/// Device methods with activation and component lookup intercepted; the rest forward.
const DeviceMethods = abi.DeviceMethods;
var devices: [16]Device = @splat(.{});
var device_count: usize = 0;
var devices_mutex: std.Io.Mutex = .init;
/// While a reload runs, a build registering a known serial binds `pending` instead.
var rebinding = false;

fn deviceOf(o: *abi.Device) *Device {
    const stand: *Stand(abi.Device, DeviceMethods) = @ptrCast(@alignCast(o));
    return @fieldParentPtr("stand", stand);
}
const device_table: abi.Table(DeviceMethods) = .{ .methods = .{
    .activate = deviceActivate,
    .deactivate = Stand(abi.Device, DeviceMethods).table.methods.deactivate,
    .enterStandby = Stand(abi.Device, DeviceMethods).table.methods.enterStandby,
    .getComponent = deviceComponent,
    .debugRequest = Stand(abi.Device, DeviceMethods).table.methods.debugRequest,
    .getPose = Stand(abi.Device, DeviceMethods).table.methods.getPose,
} };
fn deviceActivate(o: *abi.Device, index: u32) callconv(.c) i32 {
    const d = deviceOf(o);
    const t = d.stand.current() orelse return abi.driver_failed;
    const result = t.vtable.activate(t, index);
    if (result == 0) d.index = index;
    return result;
}
fn deviceComponent(o: *abi.Device, name: [*:0]const u8) callconv(.c) ?*anyopaque {
    const d = deviceOf(o);
    const t = d.stand.current() orelse return null;
    const found = t.vtable.getComponent(t, name) orelse return null;
    const which = std.mem.span(name);
    if (std.mem.eql(u8, which, abi.display_version) or std.mem.eql(u8, which, abi.display_legacy_version)) {
        d.display.point(@ptrCast(@alignCast(found)));
        d.gave_display = true;
        return @ptrCast(&d.display);
    }
    if (std.mem.eql(u8, which, abi.virtual_display_version)) {
        d.virtual_display.point(@ptrCast(@alignCast(found)));
        d.gave_virtual_display = true;
        return @ptrCast(&d.virtual_display);
    }
    // Driver-direct and the camera hand out their own objects: a build using them refuses to
    // hand over, so they never need to move.
    return found;
}

// --- Host, input and context stand-ins ------------------------------------------------------

/// IVRServerDriverHost_006 in full, for forwarding.
const HostMethods = extern struct {
    trackedDeviceAdded: *const fn (*Host, [*:0]const u8, i32, *abi.Device) callconv(.c) bool,
    trackedDevicePoseUpdated: *const fn (*Host, u32, *const abi.Pose, u32) callconv(.c) void,
    vsyncEvent: *const fn (*Host, f64) callconv(.c) void,
    vendorSpecificEvent: *const fn (*Host, u32, i32, *const anyopaque, f64) callconv(.c) void,
    isExiting: *const fn (*Host) callconv(.c) bool,
    pollNextEvent: *const fn (*Host, *anyopaque, u32) callconv(.c) bool,
    getRawTrackedDevicePoses: *const fn (*Host, f32, *anyopaque, u32) callconv(.c) void,
    requestRestart: *const fn (*Host, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8, ?[*:0]const u8) callconv(.c) void,
    getFrameTimings: *const fn (*Host, *anyopaque, u32) callconv(.c) u32,
    setDisplayEyeToHead: *const fn (*Host, u32, *const abi.Matrix34, *const abi.Matrix34) callconv(.c) void,
    setDisplayProjectionRaw: *const fn (*Host, u32, *const abi.Rect2, *const abi.Rect2) callconv(.c) void,
    setRecommendedRenderTargetSize: *const fn (*Host, u32, u32, u32) callconv(.c) void,
};
const Host = extern struct { vtable: *const HostMethods };
const HostStand = Stand(Host, HostMethods);
var host: HostStand = .{ .vtable = &host_table.methods };
const host_table: abi.Table(HostMethods) = blk: {
    var methods = HostStand.table.methods;
    methods.trackedDeviceAdded = hostDeviceAdded;
    break :blk .{ .methods = methods };
};
/// Registers each serial with SteamVR once. A build registering a known serial again (a
/// reload) gets its object bound to the existing stand-in.
fn hostDeviceAdded(_: *Host, serial: [*:0]const u8, class: i32, device: *abi.Device) callconv(.c) bool {
    std.Io.Threaded.mutexLock(&devices_mutex);
    const name = std.mem.span(serial);
    for (devices[0..device_count]) |*d| {
        if (!std.mem.eql(u8, std.mem.sliceTo(&d.serial, 0), name)) continue;
        defer std.Io.Threaded.mutexUnlock(&devices_mutex);
        if (rebinding) d.pending = device else d.stand.point(device);
        return true;
    }
    if (device_count == devices.len or name.len >= 64) {
        std.Io.Threaded.mutexUnlock(&devices_mutex);
        return false;
    }
    const d = &devices[device_count];
    d.* = .{};
    d.stand.vtable = &device_table.methods;
    @memcpy(d.serial[0..name.len], name);
    d.stand.point(device);
    device_count += 1;
    std.Io.Threaded.mutexUnlock(&devices_mutex);
    const real = host.current().?;
    return real.vtable.trackedDeviceAdded(real, serial, class, d.stand.obj());
}

/// IVRDriverInput_004 in full. Creating a component that already exists (a reload's replayed
/// activation) returns the existing handle; SteamVR keeps one component per path.
const InputMethods = extern struct {
    createBoolean: *const fn (*Input, u64, [*:0]const u8, *u64) callconv(.c) i32,
    updateBoolean: *const fn (*Input, u64, bool, f64) callconv(.c) i32,
    createScalar: *const fn (*Input, u64, [*:0]const u8, *u64, i32, i32) callconv(.c) i32,
    updateScalar: *const fn (*Input, u64, f32, f64) callconv(.c) i32,
    createHaptic: *const fn (*Input, u64, [*:0]const u8, *u64) callconv(.c) i32,
    createSkeleton: *const fn (*Input, u64, [*:0]const u8, [*:0]const u8, [*:0]const u8, i32, ?*const anyopaque, u32, *u64) callconv(.c) i32,
    updateSkeleton: *const fn (*Input, u64, i32, ?*const anyopaque, u32) callconv(.c) i32,
    createPose: *const fn (*Input, u64, [*:0]const u8, *u64) callconv(.c) i32,
    updatePose: *const fn (*Input, u64, ?*const anyopaque, f64) callconv(.c) i32,
    createEyeTracking: *const fn (*Input, u64, [*:0]const u8, *u64) callconv(.c) i32,
    updateEyeTracking: *const fn (*Input, u64, ?*const anyopaque, f64) callconv(.c) i32,
};
const Input = extern struct { vtable: *const InputMethods };
var real_input: ?*Input = null;
var input: Input = .{ .vtable = &input_table.methods };
const input_table: abi.Table(InputMethods) = .{ .methods = .{
    .createBoolean = struct {
        fn f(_: *Input, container: u64, name: [*:0]const u8, out: *u64) callconv(.c) i32 {
            return created(container, name, out) orelse remember(container, name, out, real_input.?.vtable.createBoolean(real_input.?, container, name, out));
        }
    }.f,
    .updateBoolean = struct {
        fn f(_: *Input, c: u64, v: bool, t: f64) callconv(.c) i32 {
            return real_input.?.vtable.updateBoolean(real_input.?, c, v, t);
        }
    }.f,
    .createScalar = struct {
        fn f(_: *Input, container: u64, name: [*:0]const u8, out: *u64, kind: i32, units: i32) callconv(.c) i32 {
            return created(container, name, out) orelse remember(container, name, out, real_input.?.vtable.createScalar(real_input.?, container, name, out, kind, units));
        }
    }.f,
    .updateScalar = struct {
        fn f(_: *Input, c: u64, v: f32, t: f64) callconv(.c) i32 {
            return real_input.?.vtable.updateScalar(real_input.?, c, v, t);
        }
    }.f,
    .createHaptic = struct {
        fn f(_: *Input, container: u64, name: [*:0]const u8, out: *u64) callconv(.c) i32 {
            return created(container, name, out) orelse remember(container, name, out, real_input.?.vtable.createHaptic(real_input.?, container, name, out));
        }
    }.f,
    .createSkeleton = struct {
        fn f(_: *Input, container: u64, name: [*:0]const u8, skeleton: [*:0]const u8, base: [*:0]const u8, level: i32, limits: ?*const anyopaque, count: u32, out: *u64) callconv(.c) i32 {
            return created(container, name, out) orelse remember(container, name, out, real_input.?.vtable.createSkeleton(real_input.?, container, name, skeleton, base, level, limits, count, out));
        }
    }.f,
    .updateSkeleton = struct {
        fn f(_: *Input, c: u64, range: i32, transforms: ?*const anyopaque, count: u32) callconv(.c) i32 {
            return real_input.?.vtable.updateSkeleton(real_input.?, c, range, transforms, count);
        }
    }.f,
    .createPose = struct {
        fn f(_: *Input, container: u64, name: [*:0]const u8, out: *u64) callconv(.c) i32 {
            return created(container, name, out) orelse remember(container, name, out, real_input.?.vtable.createPose(real_input.?, container, name, out));
        }
    }.f,
    .updatePose = struct {
        fn f(_: *Input, c: u64, offset: ?*const anyopaque, t: f64) callconv(.c) i32 {
            return real_input.?.vtable.updatePose(real_input.?, c, offset, t);
        }
    }.f,
    .createEyeTracking = struct {
        fn f(_: *Input, container: u64, name: [*:0]const u8, out: *u64) callconv(.c) i32 {
            return created(container, name, out) orelse remember(container, name, out, real_input.?.vtable.createEyeTracking(real_input.?, container, name, out));
        }
    }.f,
    .updateEyeTracking = struct {
        fn f(_: *Input, c: u64, data: ?*const anyopaque, t: f64) callconv(.c) i32 {
            return real_input.?.vtable.updateEyeTracking(real_input.?, c, data, t);
        }
    }.f,
} };
const Component = struct { container: u64, name: [64:0]u8, handle: u64 };
var components: [256]Component = undefined;
var component_count: usize = 0;
var components_mutex: std.Io.Mutex = .init;
fn created(container: u64, name: [*:0]const u8, out: *u64) ?i32 {
    std.Io.Threaded.mutexLock(&components_mutex);
    defer std.Io.Threaded.mutexUnlock(&components_mutex);
    for (components[0..component_count]) |c| {
        if (c.container == container and std.mem.eql(u8, std.mem.sliceTo(&c.name, 0), std.mem.span(name))) {
            out.* = c.handle;
            return 0;
        }
    }
    return null;
}
fn remember(container: u64, name: [*:0]const u8, out: *u64, result: i32) i32 {
    if (result != 0) return result;
    const n = std.mem.span(name);
    std.Io.Threaded.mutexLock(&components_mutex);
    defer std.Io.Threaded.mutexUnlock(&components_mutex);
    if (component_count < components.len and n.len < 64) {
        components[component_count] = .{ .container = container, .name = @splat(0), .handle = out.* };
        @memcpy(components[component_count].name[0..n.len], n);
        component_count += 1;
    }
    return result;
}

/// What the build gets as its context: the host and input stand-ins, everything else real.
var real_context: ?*abi.Context = null;
const ContextMethods = @typeInfo(@FieldType(abi.Context, "vtable")).pointer.child;
var context: abi.Context = .{ .vtable = &context_table.methods };
const context_table: abi.Table(ContextMethods) = .{ .methods = .{
    .getGenericInterface = struct {
        fn f(_: *abi.Context, name: [*:0]const u8, err: ?*i32) callconv(.c) ?*anyopaque {
            const which = std.mem.span(name);
            if (std.mem.eql(u8, which, abi.host_version)) {
                if (host.current() == null) {
                    const real = real_context.?.vtable.getGenericInterface(real_context.?, name, err) orelse return null;
                    host.point(@ptrCast(@alignCast(real)));
                }
                if (err) |e| e.* = 0;
                return @ptrCast(&host);
            }
            if (std.mem.eql(u8, which, abi.input_version)) {
                if (real_input == null) {
                    const real = real_context.?.vtable.getGenericInterface(real_context.?, name, err) orelse return null;
                    real_input = @ptrCast(@alignCast(real));
                }
                if (err) |e| e.* = 0;
                return @ptrCast(&input);
            }
            return real_context.?.vtable.getGenericInterface(real_context.?, name, err);
        }
    }.f,
    .getDriverHandle = struct {
        fn f(_: *abi.Context) callconv(.c) u64 {
            return real_context.?.vtable.getDriverHandle(real_context.?);
        }
    }.f,
} };

// --- Provider -------------------------------------------------------------------------------

const ProviderStand = Stand(abi.Provider, abi.ProviderMethods);
var provider: ProviderStand = .{ .vtable = &provider_table.methods };
const provider_table: abi.Table(abi.ProviderMethods) = blk: {
    var methods = ProviderStand.table.methods;
    methods.init = providerInit;
    methods.cleanup = providerCleanup;
    break :blk .{ .methods = methods };
};
fn providerInit(_: *abi.Provider, ctx: ?*abi.Context) callconv(.c) i32 {
    const real = ctx orelse return abi.driver_failed;
    real_context = real;
    var err: i32 = 0;
    if (real.vtable.getGenericInterface(real, abi.log_version, &err)) |raw| {
        if (err == 0) log = @ptrCast(@alignCast(raw));
    }
    const t = provider.current() orelse return abi.driver_failed;
    const result = t.vtable.init(t, &context);
    if (result == 0 and hotReloadEnabled(real)) startWatcher();
    return result;
}
fn providerCleanup(_: *abi.Provider) callconv(.c) void {
    stopWatcher();
    if (provider.current()) |t| t.vtable.cleanup(t);
}
fn hotReloadEnabled(ctx: *abi.Context) bool {
    var err: i32 = 0;
    const raw = ctx.vtable.getGenericInterface(ctx, abi.settings_version, &err) orelse return false;
    if (err != 0) return false;
    const settings: *abi.Settings = @ptrCast(@alignCast(raw));
    const on = settings.vtable.getBool(settings, "driver_petplay", "hotReload", &err);
    return err == 0 and on;
}

export fn HmdDriverFactory(name: ?[*:0]const u8, code: ?*i32) callconv(.c) ?*anyopaque {
    const build = ensureImpl() orelse {
        if (code) |c| c.* = abi.interface_not_found;
        return null;
    };
    const object = build.factory(name, code) orelse return null;
    if (name) |n| if (std.mem.eql(u8, std.mem.span(n), abi.provider_version)) {
        provider.point(@ptrCast(@alignCast(object)));
        return @ptrCast(&provider);
    };
    // The compositor plugin (vrcompositor): no reloads there, the build serves it directly.
    return object;
}

// --- Reload ---------------------------------------------------------------------------------

var watcher: ?std.Thread = null;
var watching = std.atomic.Value(bool).init(false);
pub var reloads = std.atomic.Value(u32).init(0);

const Stamp = struct { ino: u64 = 0, size: u64 = 0, mtime: i64 = 0, mtime_ns: u32 = 0 };
fn stamp() ?Stamp {
    var s: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, &impl_path, 0, .{ .INO = true, .SIZE = true, .MTIME = true }, &s)) != .SUCCESS) return null;
    return .{ .ino = s.ino, .size = s.size, .mtime = s.mtime.sec, .mtime_ns = s.mtime.nsec };
}
fn sleepMs(ms: u64) void {
    const t: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
    _ = linux.nanosleep(&t, null);
}
fn startWatcher() void {
    if (watcher != null) return;
    watching.store(true, .release);
    watcher = std.Thread.spawn(.{}, watch, .{}) catch null;
    if (watcher != null) say("hot reload on: watching {s}", .{std.mem.sliceTo(&impl_path, 0)});
}
fn stopWatcher() void {
    watching.store(false, .release);
    if (watcher) |t| t.join();
    watcher = null;
}
/// Polls the build file; a new one that has stopped changing is swapped in.
fn watch() void {
    var known = stamp() orelse Stamp{};
    while (watching.load(.acquire)) {
        sleepMs(250);
        const now = stamp() orelse continue;
        if (std.meta.eql(now, known)) continue;
        sleepMs(250);
        const settled = stamp() orelse continue;
        if (!std.meta.eql(settled, now)) continue;
        known = settled;
        reload();
    }
}

fn reload() void {
    const old = impl.?;
    const next = loadCopy() orelse return say("reload skipped: the new build didn't load", .{});
    if (next.handover_layout != old.handover_layout) {
        return say("reload refused: the handover layout changed ({d} → {d}); restart SteamVR", .{ old.handover_layout, next.handover_layout });
    }
    const buffer = std.heap.page_allocator.alloc(u8, old.handover_size) catch return;
    defer std.heap.page_allocator.free(buffer);
    @memset(buffer, 0);
    if (!old.suspend_to(buffer.ptr, buffer.len)) {
        return say("reload refused by the running build (driver-direct or camera in use); restart SteamVR", .{});
    }
    if (start(next, buffer)) {
        impl = next;
        const n = reloads.fetchAdd(1, .monotonic) + 1;
        say("hot reload {d}: new build running", .{n});
        return;
    }
    // The new build didn't come up: put the old one back from the same handover.
    say("reload failed: the new build didn't start; resuming the previous one", .{});
    if (!start(old, buffer)) say("the previous build didn't resume either; restart SteamVR", .{});
}

/// Brings `build` up from `handover`: its ordinary init through the stand-ins, then each device
/// SteamVR had activated is activated again on it, then the stand-ins point at it.
fn start(build: *const api.ImplApi, handover: []u8) bool {
    if (!build.prepare_resume(handover.ptr, handover.len)) return false;
    defer build.finish_resume();
    var code: i32 = 0;
    const object = build.factory(abi.provider_version, &code) orelse return false;
    const next: *abi.Provider = @ptrCast(@alignCast(object));
    std.Io.Threaded.mutexLock(&devices_mutex);
    rebinding = true;
    for (devices[0..device_count]) |*d| d.pending = null;
    std.Io.Threaded.mutexUnlock(&devices_mutex);
    defer {
        std.Io.Threaded.mutexLock(&devices_mutex);
        rebinding = false;
        std.Io.Threaded.mutexUnlock(&devices_mutex);
    }
    if (next.vtable.init(next, &context) != 0) return false;
    for (devices[0..device_count]) |*d| {
        const pending = d.pending orelse continue;
        if (d.index) |index| _ = pending.vtable.activate(pending, index);
        if (d.gave_display) d.display.point(@ptrCast(@alignCast(pending.vtable.getComponent(pending, abi.display_version))));
        if (d.gave_virtual_display) d.virtual_display.point(@ptrCast(@alignCast(pending.vtable.getComponent(pending, abi.virtual_display_version))));
        d.stand.point(pending);
    }
    provider.point(next);
    return true;
}

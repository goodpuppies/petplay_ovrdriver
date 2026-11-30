//! What a driver implementation hands its successor on a hot reload (shim.zig, HOT-RELOAD.md).
//!
//! Only runtime state travels: everything a fresh start rebuilds by itself (settings, device
//! registration, properties, input components, threads) is rebuilt by the new build's normal
//! init and the activations the shim replays. Append-only: a newer build reads the prefix an
//! older one wrote (`size`) and keeps the defaults for fields it added. Reshaping or removing a
//! field means bumping `layout`, and a reload across that bump is refused (restart SteamVR).
const actor = @import("actor.zig");

pub const layout: u32 = 1;

pub const Pose = extern struct {
    valid: bool = false,
    position: [3]f64 = @splat(0),
    /// w, x, y, z.
    rotation: [4]f64 = .{ 1, 0, 0, 0 },
    velocity: [3]f64 = @splat(0),
    angular_velocity: [3]f64 = @splat(0),
    sequence: u64 = 0,
    held_ns: u64 = 0,
    client_us: u64 = 0,
};
pub const Input = extern struct {
    trigger: f32 = 0,
    grip: f32 = 0,
    joystick: [2]f32 = .{ 0, 0 },
    joystick_click: bool = false,
    a: bool = false,
    b: bool = false,
    system: bool = false,
};
pub const Hand = extern struct { held: Pose = .{}, inputs: Input = .{}, hidden: bool = false };
/// A shared pose-ring mapping (pose_ring.zig), kept as is so the media worker's view of it
/// doesn't reset.
pub const Ring = extern struct { bytes: ?[*]align(4096) u8 = null, len: usize = 0 };

pub const Handover = extern struct {
    layout: u32 = layout,
    size: u32 = @sizeOf(Handover),
    // Control socket (ipc.zig): the listener, the connected client mid-session and any
    // partial packet, and the actor identity the client is talking to.
    ipc_listener: i32 = -1,
    ipc_lock: i32 = -1,
    ipc_directory: i32 = -1,
    ipc_client: i32 = -1,
    ipc_line_len: u32 = 0,
    ipc_line: [actor.max_packet]u8 = undefined,
    actor_id: [192]u8 = undefined,
    actor_id_len: u32 = 0,
    // Headset (hmd.zig): the held head pose and the live eyes (SETDISPLAYEYES).
    hmd_held: Pose = .{},
    eyes_valid: bool = false,
    fov_tangents: [4]f32 = .{ 1, 1, 1, 1 },
    ipd_meters: f32 = 0.064,
    render_width: u32 = 0,
    render_height: u32 = 0,
    hmd_ring: Ring = .{},
    // Controllers (controllers.zig).
    hands: [2]Hand = .{ .{}, .{} },
    hand_ring: Ring = .{},
    // Appended: each hidden hand's tip follows VRChat's pointer (`setModel`).
    hand_vrchat_aim: [2]bool = .{ false, false },
};

/// Set by the shim before a resumed build's provider init; null on a normal start.
pub var resuming: ?*const Handover = null;

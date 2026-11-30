//! The contract between the shim (shim.zig, the `driver_petplay.so` SteamVR loads) and a build
//! of the driver itself (`driver_petplay_impl.so`), which exports `petplay_impl_api`. Bump
//! `contract` when this shape changes: the shim refuses a build it doesn't understand.
pub const contract: u32 = 1;
pub const ImplApi = extern struct {
    contract: u32 = contract,
    /// `handover.layout`: the shim reloads only between builds with the same one.
    handover_layout: u32,
    handover_size: usize,
    /// The usual `HmdDriverFactory`.
    factory: *const fn (?[*:0]const u8, ?*i32) callconv(.c) ?*anyopaque,
    /// Stops this build's threads and writes its runtime state into a buffer of
    /// `handover_size`; false, with nothing stopped, when it can't hand over.
    suspend_to: *const fn (*anyopaque, usize) callconv(.c) bool,
    /// Before the next build's provider init: the previous build's handover.
    prepare_resume: *const fn (*const anyopaque, usize) callconv(.c) bool,
    /// After the shim has replayed the device activations.
    finish_resume: *const fn () callconv(.c) void,
};

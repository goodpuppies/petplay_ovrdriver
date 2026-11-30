//! Externally owned native actor, Linux private Unix socket. No subprocess spawning.
const std = @import("std");
const linux = std.os.linux;
const native = @import("actor.zig");
const state = @import("state.zig");
const handover = @import("handover.zig");
const Cred = extern struct { pid: i32, uid: u32, gid: u32 };
pub const Server = struct {
    directory: [96:0]u8 = @splat(0),
    directory_len: usize = 0,
    directory_fd: i32 = -1,
    lock_fd: i32 = -1,
    listener: i32 = -1,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Set with `stopping` by `pauseTo`: the client stays open and a reply being written is
    /// finished, so the next build carries on the same session (hot reload, shim.zig).
    pausing: std.atomic.Value(bool) = .init(false),
    actor: native.Actor = .{ .process_owner = "steamvr", .allow_init = false },
    /// The connected client, and the part of its next packet read so far.
    client: i32 = -1,
    line: [native.max_packet]u8 = undefined,
    length: usize = 0,
    pub fn setDirectory(self: *Server, path: []const u8) bool {
        if (self.thread != null or path.len == 0 or path.len >= self.directory.len or path.len + "/control.sock".len >= 108 or path[0] != '/') return false;
        @memcpy(self.directory[0..path.len], path);
        self.directory[path.len] = 0;
        self.directory_len = path.len;
        return true;
    }
    pub fn start(self: *Server) !void {
        if (self.thread != null) return error.AlreadyRunning;
        if (self.directory_len == 0) {
            const path = try std.fmt.bufPrint(&self.directory, "/run/user/{d}/petplay_ovrdriver", .{linux.geteuid()});
            self.directory_len = path.len;
            self.directory[path.len] = 0;
        }
        const mkdir = linux.mkdir(&self.directory, 0o700);
        if (linux.errno(mkdir) != .SUCCESS and linux.errno(mkdir) != .EXIST) return error.DirectoryUnavailable;
        const dir = try fd(linux.openat(linux.AT.FDCWD, &self.directory, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0));
        errdefer _ = linux.close(dir);
        const directory_stat = try stat(dir, "", linux.AT.EMPTY_PATH);
        if (directory_stat.uid != linux.geteuid() or directory_stat.mode & 0o777 != 0o700) return error.InsecureDirectory;
        const lock = try fd(linux.openat(dir, "owner.lock", .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600));
        errdefer _ = linux.close(lock);
        const lock_stat = try stat(lock, "", linux.AT.EMPTY_PATH);
        if (lock_stat.uid != linux.geteuid() or lock_stat.mode & linux.S.IFMT != linux.S.IFREG or lock_stat.mode & 0o777 != 0o600) return error.InsecureLock;
        if (linux.errno(linux.flock(lock, 2 | 4)) != .SUCCESS) return error.AlreadyRunning; // LOCK_EX|LOCK_NB
        var old: linux.Statx = undefined;
        const old_result = linux.statx(dir, "control.sock", linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .UID = true }, &old);
        if (linux.errno(old_result) == .SUCCESS) {
            if (old.mode & linux.S.IFMT != linux.S.IFSOCK or old.uid != linux.geteuid()) return error.UnexpectedSocketEntry;
            if (linux.errno(linux.unlinkat(dir, "control.sock", 0)) != .SUCCESS) return error.UnlinkFailed;
        } else if (linux.errno(old_result) != .NOENT) return error.StatFailed;
        var address: linux.sockaddr.un = .{ .path = @splat(0) };
        const path = try std.fmt.bufPrint(address.path[0 .. address.path.len - 1], "{s}/control.sock", .{self.directory[0..self.directory_len]});
        const listener = try fd(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0));
        errdefer _ = linux.close(listener);
        if (linux.errno(linux.bind(listener, @ptrCast(&address), @intCast(2 + path.len + 1))) != .SUCCESS) return error.BindFailed;
        errdefer _ = linux.unlinkat(dir, "control.sock", 0);
        if (linux.errno(linux.fchmodat(dir, "control.sock", 0o600)) != .SUCCESS) return error.ChmodFailed;
        if (linux.errno(linux.listen(listener, 1)) != .SUCCESS) return error.ListenFailed;
        self.actor = .{ .process_owner = "steamvr", .allow_init = false };
        try self.actor.establishIdentity();
        self.directory_fd = dir;
        self.lock_fd = lock;
        self.listener = listener;
        self.stopping.store(false, .release);
        errdefer {
            self.directory_fd = -1;
            self.lock_fd = -1;
            self.listener = -1;
        }
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        state.ipc_listening.store(true, .release);
    }
    /// Hot reload: stops serving between packets and hands over the listener, the connected
    /// client and its partial packet, and the actor identity, all still open.
    pub fn pauseTo(self: *Server, out: *handover.Handover) void {
        self.pausing.store(true, .release);
        self.stopping.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        out.ipc_listener = self.listener;
        out.ipc_lock = self.lock_fd;
        out.ipc_directory = self.directory_fd;
        out.ipc_client = self.client;
        out.ipc_line_len = @intCast(self.length);
        @memcpy(out.ipc_line[0..self.length], self.line[0..self.length]);
        @memcpy(out.actor_id[0..self.actor.id_len], self.actor.id[0..self.actor.id_len]);
        out.actor_id_len = @intCast(self.actor.id_len);
        self.listener = -1;
        self.lock_fd = -1;
        self.directory_fd = -1;
        self.client = -1;
    }
    /// The other half of `pauseTo`, instead of `start`: same socket, same identity, and a
    /// connected client is served on without a second hello.
    pub fn adopt(self: *Server, saved: *const handover.Handover) !void {
        if (self.thread != null) return error.AlreadyRunning;
        if (saved.ipc_listener < 0) return error.NothingToAdopt;
        self.listener = saved.ipc_listener;
        self.lock_fd = saved.ipc_lock;
        self.directory_fd = saved.ipc_directory;
        self.client = saved.ipc_client;
        self.length = saved.ipc_line_len;
        @memcpy(self.line[0..self.length], saved.ipc_line[0..self.length]);
        self.actor = .{ .process_owner = "steamvr", .allow_init = false };
        @memcpy(self.actor.id[0..saved.actor_id_len], saved.actor_id[0..saved.actor_id_len]);
        self.actor.id_len = saved.actor_id_len;
        self.stopping.store(false, .release);
        self.pausing.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        state.ipc_listening.store(true, .release);
    }
    pub fn stop(self: *Server) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        if (self.client >= 0) _ = linux.close(self.client);
        self.client = -1;
        state.ipc_listening.store(false, .release);
        if (self.listener >= 0) _ = linux.close(self.listener);
        if (self.directory_fd >= 0) _ = linux.unlinkat(self.directory_fd, "control.sock", 0);
        if (self.lock_fd >= 0) _ = linux.close(self.lock_fd);
        if (self.directory_fd >= 0) _ = linux.close(self.directory_fd);
        self.listener = -1;
        self.lock_fd = -1;
        self.directory_fd = -1;
    }
    fn run(self: *Server) void {
        // An adopted session (hot reload) is already past its hello.
        if (self.client >= 0) self.session(false);
        while (!self.stopping.load(.acquire)) {
            if (!self.wait(self.listener, linux.POLL.IN)) continue;
            const client = fd(linux.accept4(self.listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC)) catch continue;
            var cred: Cred = undefined;
            var size: u32 = @sizeOf(Cred);
            if (linux.errno(linux.getsockopt(client, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&cred).ptr, &size)) != .SUCCESS or size != @sizeOf(Cred) or cred.uid != linux.geteuid()) {
                _ = linux.close(client);
                continue;
            }
            _ = state.ipc_sessions.fetchAdd(1, .monotonic);
            self.client = client;
            self.length = 0;
            self.session(true);
        }
    }
    /// Serves `self.client` until it leaves, or until a pause hands it to the next build.
    fn session(self: *Server, hello: bool) void {
        state.ipc_connected.store(true, .release);
        self.serve(self.client, hello) catch {};
        if (self.pausing.load(.acquire)) return;
        state.ipc_connected.store(false, .release);
        _ = linux.close(self.client);
        self.client = -1;
        self.length = 0;
        self.actor.close_requested = false;
    }
    fn serve(self: *Server, client: i32, hello: bool) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        if (hello) {
            const ready = try native.encode(arena.allocator(), .{ .kind = "ready", .actorId = self.actor.id[0..self.actor.id_len], .protocol = 1, .ownership = "external" });
            try self.send(client, ready);
        }
        var bytes: [4096]u8 = undefined;
        while (!self.stopping.load(.acquire) and !self.actor.close_requested) {
            if (!self.wait(client, linux.POLL.IN)) continue;
            const n = linux.recvfrom(client, &bytes, bytes.len, 0, null, null);
            if (linux.errno(n) == .AGAIN or linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS or n == 0) return;
            // Every complete packet read is answered before a pause: only a partial one waits.
            for (bytes[0..n]) |byte| {
                if (byte != '\n') {
                    if (self.length == self.line.len) return error.PacketTooLarge;
                    self.line[self.length] = byte;
                    self.length += 1;
                    continue;
                }
                var request_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                defer request_arena.deinit();
                const response = self.actor.dispatch(request_arena.allocator(), self.line[0..self.length]) catch {
                    try self.send(client, "{\"kind\":\"messageerror\",\"message\":\"Invalid native actor packet\"}");
                    self.length = 0;
                    continue;
                };
                if (response) |out| try self.send(client, out);
                self.length = 0;
                if (self.actor.close_requested) break;
            }
        }
    }
    fn wait(self: *Server, socket: i32, events: i16) bool {
        // While pausing, a reply being written still waits for room to finish.
        if (self.stopping.load(.acquire) and !(self.pausing.load(.acquire) and events == linux.POLL.OUT)) return false;
        var poll = [_]linux.pollfd{.{ .fd = socket, .events = events, .revents = 0 }};
        const result = linux.poll(&poll, 1, 50);
        return linux.errno(result) == .SUCCESS and result > 0;
    }
    fn send(self: *Server, client: i32, data: []const u8) !void {
        const deadline = monotonicMs() + 1000;
        for ([_][]const u8{ data, "\n" }) |part| {
            var offset: usize = 0;
            while (offset < part.len) {
                if (self.stopping.load(.acquire) and !self.pausing.load(.acquire)) return error.Stopped;
                if (monotonicMs() >= deadline) return error.WriteTimeout;
                const n = linux.sendto(client, part[offset..].ptr, part.len - offset, linux.MSG.NOSIGNAL, null, 0);
                if (linux.errno(n) == .INTR) continue;
                if (linux.errno(n) == .AGAIN) {
                    _ = self.wait(client, linux.POLL.OUT);
                    continue;
                }
                if (linux.errno(n) != .SUCCESS or n == 0) return error.WriteFailed;
                offset += n;
            }
        }
    }
};
fn fd(result: usize) !i32 {
    if (linux.errno(result) != .SUCCESS) return error.SystemCallFailed;
    return @intCast(result);
}
fn stat(dir: i32, path: [*:0]const u8, flags: u32) !linux.Statx {
    var result: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir, path, flags, .{ .MODE = true, .TYPE = true, .UID = true }, &result)) != .SUCCESS) return error.StatFailed;
    if (!result.mask.MODE or !result.mask.TYPE or !result.mask.UID) return error.MissingStatFields;
    return result;
}
fn monotonicMs() i64 {
    var value: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &value)) != .SUCCESS) return 0;
    return value.sec * 1000 + @divTrunc(value.nsec, 1000000);
}

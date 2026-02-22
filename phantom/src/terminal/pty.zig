// PTY Management — fork, exec, read/write, resize.
//
// Creates and manages pseudo-terminal pairs for running child processes
// (shells, commands) under the terminal emulator.

const std = @import("std");
const posix = std.posix;

pub const PtyError = error{
    OpenPtyFailed,
    ForkFailed,
    ExecFailed,
    WriteFailed,
    ReadFailed,
    ResizeFailed,
    NotRunning,
};

pub const PtySize = struct {
    cols: u16 = 80,
    rows: u16 = 24,
    xpixel: u16 = 0,
    ypixel: u16 = 0,
};

pub const Pty = struct {
    master_fd: ?posix.fd_t,
    slave_fd: ?posix.fd_t,
    child_pid: ?posix.pid_t,
    size: PtySize,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Pty {
        return .{
            .master_fd = null,
            .slave_fd = null,
            .child_pid = null,
            .size = .{},
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Pty) void {
        self.close();
    }

    /// Open a PTY pair
    pub fn open(self: *Pty, size: PtySize) !void {
        self.size = size;

        // Use posix_openpt + grantpt + unlockpt
        const master = posix.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0) catch {
            return PtyError.OpenPtyFailed;
        };
        self.master_fd = master;

        // grantpt and unlockpt
        if (grantpt(master) != 0) return PtyError.OpenPtyFailed;
        if (unlockpt(master) != 0) return PtyError.OpenPtyFailed;

        // Get slave name and open it
        const slave_name = ptsname(master) orelse return PtyError.OpenPtyFailed;
        const slave = posix.open(slave_name, .{ .ACCMODE = .RDWR, .NOCTTY = true }, 0) catch {
            return PtyError.OpenPtyFailed;
        };
        self.slave_fd = slave;

        // Set initial size
        try self.resize(size);
    }

    /// Fork a child process connected to the PTY
    pub fn spawn(self: *Pty, argv: []const []const u8) !void {
        const master = self.master_fd orelse return PtyError.NotRunning;
        const slave = self.slave_fd orelse return PtyError.NotRunning;

        const pid = std.posix.fork() catch return PtyError.ForkFailed;

        if (pid == 0) {
            // Child process
            posix.close(master);

            // Create new session
            _ = posix.setsid() catch {};

            // Set controlling terminal
            _ = std.c.ioctl(slave, std.os.linux.T.IOCSCTTY, @as(c_ulong, 0));

            // Redirect stdio to slave
            posix.dup2(slave, 0) catch {};
            posix.dup2(slave, 1) catch {};
            posix.dup2(slave, 2) catch {};
            if (slave > 2) posix.close(slave);

            // Exec
            const argv_z = @as([*:null]const ?[*:0]const u8, @ptrCast(argv.ptr));
            _ = std.posix.execvpeZ(argv_z[0].?, argv_z, std.c.environ) catch {};
            std.posix.exit(1);
        } else {
            // Parent process
            self.child_pid = pid;
            posix.close(slave);
            self.slave_fd = null;
        }
    }

    /// Read from the PTY master (non-blocking capable)
    pub fn readMaster(self: *Pty, buf: []u8) !usize {
        const fd = self.master_fd orelse return PtyError.NotRunning;
        return posix.read(fd, buf) catch return PtyError.ReadFailed;
    }

    /// Write to the PTY master
    pub fn writeMaster(self: *Pty, data: []const u8) !void {
        const fd = self.master_fd orelse return PtyError.NotRunning;
        _ = posix.write(fd, data) catch return PtyError.WriteFailed;
    }

    /// Resize the PTY
    pub fn resize(self: *Pty, size: PtySize) !void {
        const fd = self.master_fd orelse return PtyError.NotRunning;
        self.size = size;

        const ws = std.posix.winsize{
            .ws_col = size.cols,
            .ws_row = size.rows,
            .ws_xpixel = size.xpixel,
            .ws_ypixel = size.ypixel,
        };
        const TIOCSWINSZ = 0x5414;
        const result = std.c.ioctl(fd, TIOCSWINSZ, @intFromPtr(&ws));
        if (result != 0) return PtyError.ResizeFailed;
    }

    /// Close the PTY and clean up
    pub fn close(self: *Pty) void {
        if (self.master_fd) |fd| {
            posix.close(fd);
            self.master_fd = null;
        }
        if (self.slave_fd) |fd| {
            posix.close(fd);
            self.slave_fd = null;
        }
        // Wait for child process
        if (self.child_pid) |pid| {
            _ = posix.waitpid(pid, 0);
            self.child_pid = null;
        }
    }

    /// Check if the child process is still running
    pub fn isRunning(self: *const Pty) bool {
        return self.child_pid != null and self.master_fd != null;
    }
};

// C library bindings for PTY operations
extern "c" fn grantpt(fd: posix.fd_t) c_int;
extern "c" fn unlockpt(fd: posix.fd_t) c_int;
extern "c" fn ptsname(fd: posix.fd_t) ?[*:0]const u8;

// ─── Tests ──────────────────────────────────────────────────────────────

test "Pty init" {
    const allocator = std.testing.allocator;
    var pty = Pty.init(allocator);
    defer pty.deinit();

    try std.testing.expect(pty.master_fd == null);
    try std.testing.expect(pty.slave_fd == null);
    try std.testing.expect(pty.child_pid == null);
    try std.testing.expect(!pty.isRunning());
}

test "PtySize defaults" {
    const size = PtySize{};
    try std.testing.expectEqual(@as(u16, 80), size.cols);
    try std.testing.expectEqual(@as(u16, 24), size.rows);
}

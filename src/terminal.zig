//! Terminal: raw mode, key reading, and window size.
//!
//! Nothing here uses the heap. `RawMode` stores the previous terminal state
//! on the stack, and `Input` has a fixed buffer used by its reader. Key
//! sequences are bounded, so there is no reason to allocate.

const std = @import("std");

const Io = std.Io;

pub const RawMode = struct {
    fd: std.posix.fd_t,
    saved: std.posix.termios,

    pub fn enter(fd: std.posix.fd_t) !RawMode {
        const saved = try std.posix.tcgetattr(fd);
        var raw = saved;

        // Without ICANON reads return byte by byte; without ECHO input is not
        // repeated; without ISIG Ctrl-C arrives as byte 0x03.
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;

        // VMIN=0 + VTIME=1: each read waits at most 100 ms, enough to tell a
        // lone ESC from ESC[A without threads or timers.
        raw.cc[@intFromEnum(std.posix.V.MIN)] = 0;
        raw.cc[@intFromEnum(std.posix.V.TIME)] = 1;

        errdefer std.posix.tcsetattr(fd, .NOW, saved) catch {};
        try std.posix.tcsetattr(fd, .NOW, raw);
        return .{ .fd = fd, .saved = saved };
    }

    pub fn exit(self: *RawMode) void {
        std.posix.tcsetattr(self.fd, .NOW, self.saved) catch {};
    }
};

pub const Key = union(enum) {
    none,
    quit,
    up,
    down,
    left,
    right,
    enter,
    backspace,
    delete_key,
    home,
    end,
    page_up,
    page_down,
    escape,
    char: u8,
};

pub const Input = struct {
    // `Io.File.Reader` points at `buffer` and recovers this struct via
    // `@fieldParentPtr`. Do not copy the value after `init`: declare
    // `var input` and call `input.init(...)` in place.
    file_reader: Io.File.Reader,
    buffer: [64]u8 = undefined,

    pub fn init(self: *Input, file: Io.File, io: Io) void {
        self.file_reader = file.readerStreaming(io, &self.buffer);
    }

    fn fillOnce(self: *Input) !bool {
        const reader = &self.file_reader.interface;
        if (reader.bufferedLen() > 0) return true;
        reader.fillMore() catch |err| switch (err) {
            error.EndOfStream => return false,
            else => return err,
        };
        return reader.bufferedLen() > 0;
    }

    pub fn nextKey(self: *Input) Io.Reader.Error!Key {
        while (true) {
            if (!try self.fillOnce()) return .none;
            const reader = &self.file_reader.interface;
            const first = try reader.takeByte();

            if (first != 0x1b) return classify(first);

            // ESC can be a key on its own or the start of a sequence; wait
            // at most one 100 ms tick for the next byte.
            if (!try self.fillOnce()) return .escape;
            var second = try reader.takeByte();
            if (second == 'O') second = '[';
            if (second != '[') return classify(second);

            var param: u16 = 0;
            while (true) {
                if (!try self.fillOnce()) return .escape;
                const b = try reader.takeByte();
                if (b >= '0' and b <= '9') {
                    param = @min(param * 10 + (b - '0'), 999);
                    continue;
                }
                if (b == ';') continue; // skip Ctrl/Alt modifiers

                return switch (b) {
                    'A' => .up,
                    'B' => .down,
                    'C' => .right,
                    'D' => .left,
                    'H' => .home,
                    'F' => .end,
                    '~' => switch (param) {
                        1, 7 => .home,
                        2 => .none,
                        3 => .delete_key,
                        4, 8 => .end,
                        5 => .page_up,
                        6 => .page_down,
                        else => .escape,
                    },
                    else => .escape,
                };
            }
        }
    }
};

fn classify(byte: u8) Key {
    return switch (byte) {
        0x03 => .quit, // Ctrl-C
        'q', 'Q' => .quit,
        '\r', '\n' => .enter,
        0x7f, 0x08 => .backspace,
        0x09 => .none,
        else => .{ .char = byte },
    };
}

pub const Size = struct {
    rows: usize = 24,
    cols: usize = 80,
};

pub fn size(fd: std.posix.fd_t) Size {
    var ws: std.posix.winsize = undefined;
    const rc = std.os.linux.ioctl(fd, std.posix.T.IOCGWINSZ, @intFromPtr(&ws));
    if (rc != 0 or ws.row == 0 or ws.col == 0) return .{};
    return .{ .rows = @intCast(ws.row), .cols = @intCast(ws.col) };
}

test "classify: q e Ctrl-C encerram, Enter navega" {
    try std.testing.expect(isQuit('q'));
    try std.testing.expect(isQuit('Q'));
    try std.testing.expect(isQuit(0x03));
    switch (classify('\r')) {
        .enter => {},
        else => return error.TestUnexpectedResult,
    }
}

fn isQuit(byte: u8) bool {
    return switch (classify(byte)) {
        .quit => true,
        else => false,
    };
}

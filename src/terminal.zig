//! Terminal: modo raw, leitura de teclas e tamanho da janela.
//!
//! Lição de memória: nada aqui usa heap. `RawMode` guarda só o estado antigo
//! do terminal na stack, e `Input` tem um buffer fixo que o próprio leitor
//! usa. Isso é possível porque o tamanho máximo de uma sequência de tecla é
//! conhecido (poucos bytes) — não há motivo para alocar.

const std = @import("std");

const Io = std.Io;

pub const RawMode = struct {
    fd: std.posix.fd_t,
    saved: std.posix.termios,

    pub fn enter(fd: std.posix.fd_t) !RawMode {
        const saved = try std.posix.tcgetattr(fd);
        var raw = saved;

        // Sem ICANON o read devolve byte a byte; sem ECHO o terminal não
        // repete o que digitamos; sem ISIG o Ctrl-C chega como byte 0x03.
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;

        // VMIN=0 + VTIME=1: cada read espera no máximo 100 ms. Isso permite
        // distinguir ESC sozinho de ESC[A (seta) sem threads nem timers.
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
    // Importante: o `Io.File.Reader` guarda ponteiro para `buffer` e a
    // vtable faz @fieldParentPtr de volta para ele. Portanto este struct
    // NÃO pode ser copiado depois de `init` — o chamador deve mantê-lo fixo
    // (declarar `var input` e chamar `input.init(...)`).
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

            // ESC pode ser uma tecla sozinha ou o começo de uma sequência.
            // Esperamos no máximo um tick de 100 ms pelo próximo byte.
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
                if (b == ';') continue; // modificadores (Ctrl/Alt) ignorados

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

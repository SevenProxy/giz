//! Estado da aplicação e navegação.
//!
//! Lição de memória: existem três lifetimes diferentes aqui.
//!  1. `path_buf` — array fixo na stack do App, nunca aloca; path atual.
//!  2. `listing_arena` — dona dos nomes/metadados da listagem atual. No
//!     `reload` fazemos `reset(.retain_capacity)`: memória antiga é reaproveitada.
//!  3. `status_buf`/`preview_buf` — buffers fixos, sem alocação por tecla.

const std = @import("std");

const Io = std.Io;
const fs = @import("filesystem.zig");
const terminal = @import("terminal.zig");

pub const App = struct {
    listing_arena: std.heap.ArenaAllocator,
    entries: []const fs.Entry = &.{},

    path_buf: [Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,

    selected: usize = 0,
    top: usize = 0,
    visible: usize = 20,

    preview_buf: [1024]u8 = undefined,
    preview_len: usize = 0,

    status_buf: [192]u8 = undefined,
    status_len: usize = 0,

    pub fn init(backing: std.mem.Allocator, initial_path: []const u8, io: Io) !App {
        var self: App = .{ .listing_arena = std.heap.ArenaAllocator.init(backing) };
        errdefer self.listing_arena.deinit();

        try self.setPath(initial_path);
        self.setStatus("↑↓ navega · Enter abre · Backspace sobe · q sai", .{});
        try self.reload(io);
        return self;
    }

    pub fn deinit(self: *App) void {
        self.listing_arena.deinit();
    }

    pub fn cwd(self: *const App) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    pub fn status(self: *const App) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn preview(self: *const App) []const u8 {
        return self.preview_buf[0..self.preview_len];
    }

    pub fn setVisible(self: *App, rows: usize) void {
        self.visible = @max(1, rows);
        self.clampTop(self.visible);
    }

    fn setPath(self: *App, new_path: []const u8) !void {
        if (new_path.len > self.path_buf.len) return error.NameTooLong;
        @memcpy(self.path_buf[0..new_path.len], new_path);
        self.path_len = new_path.len;
    }

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        if (std.fmt.bufPrint(&self.status_buf, fmt, args)) |written| {
            self.status_len = written.len;
        } else |_| {
            const n = @min(fmt.len, self.status_buf.len);
            @memcpy(self.status_buf[0..n], fmt[0..n]);
            self.status_len = n;
        }
    }

    /// Toda a memória da listagem anterior é liberada de uma vez. O
    /// `retain_capacity` evita new syscalls de mmap quando o diretório tem
    /// tamanho parecido com o anterior.
    fn reload(self: *App, io: Io) !void {
        _ = self.listing_arena.reset(.retain_capacity);
        self.entries = fs.list(self.listing_arena.allocator(), io, self.cwd()) catch |err| {
            self.entries = &.{};
            self.selected = 0;
            self.top = 0;
            self.preview_len = 0;
            self.setStatus("erro ao listar: {s}", .{@errorName(err)});
            return;
        };

        if (self.selected >= self.entries.len) self.selected = if (self.entries.len == 0) 0 else self.entries.len - 1;
        self.clampTop(self.visible);
        self.loadPreview(io);
    }

    fn clampTop(self: *App, visible: usize) void {
        if (visible == 0 or self.entries.len == 0) return;
        if (self.selected < self.top) self.top = self.selected;
        if (self.selected >= self.top + visible) self.top = self.selected + 1 - visible;
    }

    fn loadPreview(self: *App, io: Io) void {
        self.preview_len = 0;
        if (self.entries.len == 0) return;
        const entry = self.entries[self.selected];
        if (entry.kind == .directory) {
            self.setStatus("{s}/", .{entry.name});
            return;
        }

        var dir = Io.Dir.openDirAbsolute(io, self.cwd(), .{}) catch return;
        defer dir.close(io);
        var file = dir.openFile(io, entry.name, .{}) catch return;
        defer file.close(io);

        // O File.Reader também aponta para o próprio buffer: mantemos o struct
        // fixo na stack e só usamos a `interface` por referência.
        var read_buf: [1024]u8 = undefined;
        var reader = file.reader(io, &read_buf);
        var bufs = [1][]u8{self.preview_buf[0..]};
        self.preview_len = reader.interface.readVec(&bufs) catch 0;

        // Sanitiza in-place: bytes de controle viram '.', sem segundo buffer.
        for (self.preview_buf[0..self.preview_len]) |*b| {
            if (b.* == '\n' or b.* == '\t') continue;
            if (b.* < 0x20 or b.* == 0x7f) b.* = '.';
        }

        var size_buf: [32]u8 = undefined;
        self.setStatus("{s} · {s}", .{ entry.name, fs.formatSize(&size_buf, entry.size) });
    }

    pub fn move(self: *App, delta: i64, visible: usize) void {
        if (self.entries.len == 0) return;
        const current: i64 = @intCast(self.selected);
        const last: i64 = @intCast(self.entries.len - 1);
        const wanted = std.math.clamp(current + delta, @as(i64, 0), last);
        if (wanted == current) return;
        self.selected = @intCast(wanted);
        self.clampTop(visible);
    }

    pub fn select(self: *App, io: Io, delta: i64, visible: usize) void {
        self.move(delta, visible);
        self.loadPreview(io);
    }

    pub fn enter(self: *App, io: Io) void {
        if (self.entries.len == 0) return;
        const entry = self.entries[self.selected];
        if (entry.kind != .directory) {
            self.setStatus("{s} é um arquivo", .{entry.name});
            return;
        }

        // Nunca concatenar escrevendo no mesmo buffer que estamos lendo.
        // O path novo é montado em um buffer temporário e só depois copiado.
        var next_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const base = self.cwd();
        const sep = if (base.len > 0 and base[base.len - 1] == Io.Dir.path.sep) "" else Io.Dir.path.sep_str;
        const next = std.fmt.bufPrint(&next_buf, "{s}{s}{s}", .{ base, sep, entry.name }) catch {
            self.setStatus("path muito longo", .{});
            return;
        };

        self.setPath(next) catch {
            self.setStatus("path muito longo", .{});
            return;
        };
        self.selected = 0;
        self.top = 0;
        self.reload(io) catch |err| self.setStatus("erro: {s}", .{@errorName(err)});
    }

    pub fn goUp(self: *App, io: Io) void {
        const parent = Io.Dir.path.dirname(self.cwd()) orelse return;
        var next_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        @memcpy(next_buf[0..parent.len], parent);

        self.setPath(next_buf[0..parent.len]) catch return;
        self.selected = 0;
        self.top = 0;
        self.reload(io) catch |err| self.setStatus("erro: {s}", .{@errorName(err)});
    }

    pub fn handleKey(self: *App, key: terminal.Key, io: Io) bool {
        switch (key) {
            .quit => return false,
            .up => self.select(io, -1, self.visible),
            .down => self.select(io, 1, self.visible),
            .page_up => self.select(io, -@as(i64, @intCast(self.visible)), self.visible),
            .page_down => self.select(io, @as(i64, @intCast(self.visible)), self.visible),
            .home => {
                self.selected = 0;
                self.clampTop(self.visible);
                self.loadPreview(io);
            },
            .end => {
                if (self.entries.len > 0) self.selected = self.entries.len - 1;
                self.clampTop(self.visible);
                self.loadPreview(io);
            },
            .enter => self.enter(io),
            .backspace => self.goUp(io),
            else => {},
        }
        return true;
    }
};

test "App: entra em diretório, volta e carrega preview sem vazar" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true, .access_sub_paths = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "conteudo de teste" });
    try tmp.dir.createDir(io, "pasta", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "pasta/dentro.txt", .data = "dentro" });

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);
    const base_path = path_buf[0..path_len];

    var app = try App.init(std.testing.allocator, base_path, io);
    defer app.deinit();

    // "pasta" vem primeiro (diretórios antes de arquivos).
    try std.testing.expectEqualStrings("pasta", app.entries[0].name);
    app.enter(io);
    try std.testing.expectEqualStrings("dentro.txt", app.entries[0].name);
    try std.testing.expectEqual(@as(usize, 6), app.preview().len);
    try std.testing.expectEqualStrings("dentro", app.preview());

    app.goUp(io);
    try std.testing.expectEqualStrings(base_path, app.cwd());
    try std.testing.expectEqual(@as(usize, 2), app.entries.len);
}

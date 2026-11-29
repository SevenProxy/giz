//! giz — a terminal file explorer written in Zig.
//!
//! Memory owners:
//!  - `init.arena`: lives until the process exits (command-line arguments).
//!  - `init.gpa`: backing allocator for the listing arena, released by
//!    `defer app.deinit()`.
//!  - fixed stack buffers: path, status, preview, and I/O.

const std = @import("std");

const Io = std.Io;

const app_mod = @import("app.zig");
const terminal = @import("terminal.zig");
const ui = @import("ui.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const start = if (args.len > 1) args[1] else ".";

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = Io.Dir.cwd().realPathFile(io, start, &path_buf) catch |err| {
        std.debug.print("não consigo resolver '{s}': {s}\n", .{ start, @errorName(err) });
        return;
    };

    const stdin_file = Io.File.stdin();
    if (!try stdin_file.isTty(io)) {
        std.debug.print("giz precisa de um terminal interativo\n", .{});
        return error.NotATty;
    }

    var out_buf: [8192]u8 = undefined;
    var out = Io.File.stdout().writer(io, &out_buf);
    const w = &out.interface;

    var raw = try terminal.RawMode.enter(stdin_file.handle);
    defer raw.exit();

    try w.writeAll("\x1b[?1049h\x1b[2J"); // alternate screen
    defer {
        w.writeAll("\x1b[?25h\x1b[?1049l") catch {};
        out.flush() catch {};
    }

    // `Input` owns the buffer its reader points at; never copy this struct.
    var input: terminal.Input = undefined;
    input.init(stdin_file, io);

    var app = try app_mod.App.init(init.gpa, path_buf[0..path_len], io);
    defer app.deinit();

    while (true) {
        const sz = terminal.size(stdin_file.handle);
        app.setVisible(ui.visibleRows(sz.rows));

        ui.render(w, &app, sz.rows, sz.cols) catch |err| {
            std.debug.print("erro ao renderizar: {s}\n", .{@errorName(err)});
            break;
        };
        out.flush() catch |err| {
            std.debug.print("erro ao escrever: {s}\n", .{@errorName(err)});
            break;
        };

        const key = input.nextKey() catch |err| {
            std.debug.print("erro ao ler teclado: {s}\n", .{@errorName(err)});
            break;
        };
        if (!app.handleKey(key, io)) break;
    }
}

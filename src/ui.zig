//! Renderização TUI.
//!
//! Lição de memória: nenhuma linha é construída com `allocPrint`. Usamos
//! `bufPrint` em buffers locais e escrevemos direto no `Io.Writer` bufferizado.
//! Assim, cada frame custa zero alocações — só some bytes no buffer de saída.

const std = @import("std");

const App = @import("app.zig").App;
const fs = @import("filesystem.zig");

const Io = std.Io;

const clear_line = "\x1b[K";
const inverse = "\x1b[7m";
const reset = "\x1b[0m";
const dim = "\x1b[2m";

pub fn visibleRows(rows: usize) usize {
    return @max(1, rows -| 7);
}

fn goto(w: *Io.Writer, row: usize, col: usize) !void {
    try w.print("\x1b[{d};{d}H", .{ row, col });
}

fn clear(w: *Io.Writer, row: usize) !void {
    try goto(w, row, 1);
    try w.writeAll(clear_line);
}

/// Corta por pontos de código UTF-8, nunca no meio de um codepoint.
fn writeClipped(w: *Io.Writer, text: []const u8, max_bytes: usize) !void {
    var i: usize = 0;
    var used: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + n, text.len);
        if (used + (end - i) > max_bytes) break;
        try w.writeAll(text[i..end]);
        used += end - i;
        i = end;
    }
}

fn icon(kind: Io.File.Kind) []const u8 {
    return switch (kind) {
        .directory => "📁",
        .sym_link => "l",
        .file => "📄",
        else => "?",
    };
}

pub fn render(w: *Io.Writer, app: *const App, rows: usize, cols: usize) !void {
    const list_rows = visibleRows(rows);
    const separator_row = list_rows + 2;
    const preview_start = separator_row + 1;

    try w.writeAll("\x1b[?25l"); // esconde cursor

    // Cabeçalho
    try clear(w, 1);
    try goto(w, 1, 1);
    try w.writeAll(inverse ++ " giz ");
    try writeClipped(w, app.cwd(), cols -| 6);
    try w.writeAll(reset);

    // Listagem
    const first = app.top;
    const last = @min(app.entries.len, first + list_rows);
    var row: usize = 2;
    var index = first;
    while (index < last and row <= list_rows + 1) {
        const entry = app.entries[index];
        try clear(w, row);
        try goto(w, row, 1);
        if (index == app.selected) try w.writeAll(inverse);

        var prefix_buf: [16]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "{d} [{s}] ", .{ index + 1, icon(entry.kind) }) catch "[?] ";
        try w.writeAll(prefix);

        var size_buf: [32]u8 = undefined;
        const size_text = fs.formatSize(&size_buf, entry.size);
        const reserved = prefix.len + size_text.len + 2;
        try writeClipped(w, entry.name, cols -| reserved);
        try goto(w, row, cols -| (size_text.len -| 1));
        try w.writeAll(size_text);
        if (index == app.selected) try w.writeAll(reset);
        index += 1;
        row += 1;
    }

    // Linhas vazias abaixo da listagem (evita restos de frames anteriores).
    while (row <= list_rows + 1) : (row += 1) try clear(w, row);

    try clear(w, separator_row);
    try w.writeAll(dim ++ "──── preview " ++ reset);

    // Preview: uma linha do arquivo por linha disponível.
    var lines = std.mem.splitScalar(u8, app.preview(), '\n');
    var p_row = preview_start;
    while (p_row < rows) : (p_row += 1) {
        try clear(w, p_row);
        if (lines.next()) |line| {
            try goto(w, p_row, 1);
            try writeClipped(w, line, cols);
        }
    }

    // Barra de status na última linha.
    try clear(w, rows);
    try goto(w, rows, 1);
    try w.writeAll(inverse);
    try writeClipped(w, app.status(), cols);
    try w.writeAll(reset);
}

test "writeClipped respeita o limite sem quebrar UTF-8" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeClipped(&w, "aé_b", 2); // 'é' tem 2 bytes; não cabe após 'a'
    try std.testing.expectEqualStrings("a", buf[0..w.end]);

    var w2 = std.Io.Writer.fixed(&buf);
    try writeClipped(&w2, "aé_b", 3);
    try std.testing.expectEqualStrings("aé", buf[0..w2.end]);
}

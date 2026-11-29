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
const normal = "\x1b[22m";
const dim = "\x1b[2m";
const bold = "\x1b[1m";
const fg_default = "\x1b[39m";
const cyan = "\x1b[36m";
const blue = "\x1b[34m";
const magenta = "\x1b[35m";
const selected_bg = "\x1b[48;5;238m";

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

const Style = struct {
    glyph: []const u8,
    color: []const u8,
};

fn kindStyle(kind: Io.File.Kind) Style {
    return switch (kind) {
        .directory => .{ .glyph = "📁", .color = blue },
        .sym_link => .{ .glyph = "🔗", .color = magenta },
        .file => .{ .glyph = "📄", .color = "" },
        else => .{ .glyph = "?", .color = dim },
    };
}

fn writeRule(w: *Io.Writer, row: usize, label: []const u8, cols: usize) !void {
    try clear(w, row);
    try goto(w, row, 1);
    try w.writeAll(dim ++ " ── ");
    try writeClipped(w, label, cols -| 5);
    var used: usize = @min(5 + label.len, cols);
    if (used < cols) {
        try w.writeAll(" ");
        used += 1;
    }
    while (used < cols) : (used += 1) try w.writeAll("─");
    try w.writeAll(reset);
}

pub fn formatPosition(buf: []u8, selected: usize, total: usize) []const u8 {
    if (total == 0) return "0/0";
    return std.fmt.bufPrint(buf, "{d}/{d}", .{ selected + 1, total }) catch "?/?";
}

pub fn render(w: *Io.Writer, app: *const App, rows: usize, cols: usize) !void {
    const list_rows = visibleRows(rows);
    const separator_row = list_rows + 2;
    const preview_start = separator_row + 1;

    try w.writeAll("\x1b[?25l"); // esconde cursor

    // Cabeçalho
    try clear(w, 1);
    try goto(w, 1, 1);
    try w.writeAll(bold ++ inverse ++ " giz " ++ reset ++ " ");
    try w.writeAll(cyan);
    try writeClipped(w, app.cwd(), cols -| 16);
    try w.writeAll(reset);

    var count_buf: [32]u8 = undefined;
    const count = std.fmt.bufPrint(&count_buf, "{d} itens", .{app.entries.len}) catch "";
    try goto(w, 1, cols -| (count.len -| 1));
    try w.writeAll(dim);
    try w.writeAll(count);
    try w.writeAll(reset);

    // Listagem
    const first = app.top;
    const last = @min(app.entries.len, first + list_rows);
    var row: usize = 2;
    var index = first;
    while (index < last and row <= list_rows + 1) {
        const entry = app.entries[index];
        const selected = index == app.selected;
        try clear(w, row);
        try goto(w, row, 1);
        if (selected) try w.writeAll(selected_bg);
        try w.writeAll(if (selected) "▸ " else "  ");

        var idx_buf: [16]u8 = undefined;
        const idx = std.fmt.bufPrint(&idx_buf, "{d} ", .{index + 1}) catch "? ";
        try w.writeAll(dim);
        try w.writeAll(idx);
        try w.writeAll(normal);

        const style = kindStyle(entry.kind);
        if (style.color.len > 0) try w.writeAll(style.color);
        try w.writeAll(style.glyph);
        if (style.color.len > 0) try w.writeAll(fg_default);
        try w.writeAll(" ");

        var size_buf: [32]u8 = undefined;
        const size_text = fs.formatSize(&size_buf, entry.size);
        const reserved = 2 + idx.len + style.glyph.len + 1 + size_text.len + 3;
        try writeClipped(w, entry.name, cols -| reserved);
        try goto(w, row, cols -| (size_text.len -| 1));
        try w.writeAll(dim);
        try w.writeAll(size_text);
        try w.writeAll(normal);
        if (selected) try w.writeAll(reset);
        index += 1;
        row += 1;
    }

    if (app.entries.len == 0) {
        const empty_msg = "diretório vazio";
        const col = if (cols > empty_msg.len) (cols - empty_msg.len) / 2 + 1 else 1;
        try goto(w, 2, col);
        try w.writeAll(dim ++ empty_msg ++ reset);
    }

    // Linhas vazias abaixo da listagem (evita restos de frames anteriores).
    while (row <= list_rows + 1) : (row += 1) try clear(w, row);

    try writeRule(w, separator_row, "preview", cols);

    // Preview: uma linha do arquivo por linha disponível.
    var lines = std.mem.splitScalar(u8, app.preview(), '\n');
    var p_row = preview_start;
    while (p_row < rows) : (p_row += 1) {
        try clear(w, p_row);
        if (lines.next()) |line| {
            try goto(w, p_row, 1);
            try w.writeAll(dim ++ "│ " ++ normal);
            try writeClipped(w, line, cols -| 2);
        }
    }

    // Barra de status na última linha.
    var pos_buf: [32]u8 = undefined;
    const pos = formatPosition(&pos_buf, app.selected, app.entries.len);
    try clear(w, rows);
    try goto(w, rows, 1);
    try w.writeAll(inverse);
    try writeClipped(w, app.status(), cols -| (pos.len + 2));
    try goto(w, rows, cols -| (pos.len -| 1));
    try w.writeAll(pos);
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

test "formatPosition mostra a seleção e o total" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("0/0", formatPosition(&buf, 0, 0));
    try std.testing.expectEqualStrings("3/12", formatPosition(&buf, 2, 12));
}

test "writeRule cabe na largura disponível" {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try writeRule(&w, 1, "preview", 20);
    try std.testing.expect(w.end < buf.len);
}

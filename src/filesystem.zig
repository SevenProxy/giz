//! Filesystem reads.
//!
//! A listing is one batch of data with a single owner: every name and its
//! metadata live in the same arena and die together on `deinit`/`reset`.

const std = @import("std");

const Io = std.Io;

pub const Entry = struct {
    /// Owned by the arena passed to `list`; never keep it without the arena.
    name: []const u8,
    kind: Io.File.Kind,
    size: u64,
    mtime_ns: i96,
};

pub fn lessThan(_: void, a: Entry, b: Entry) bool {
    const a_dir = a.kind == .directory;
    const b_dir = b.kind == .directory;
    if (a_dir != b_dir) return a_dir; // directories first
    return std.mem.lessThan(u8, a.name, b.name);
}

/// Lists `dir_path`, with `arena` owning every returned allocation.
///
/// The slice stays valid until the arena is reset or freed. Returning only
/// `.items` drops the capacity bookkeeping on purpose: individual frees are
/// no-ops with an arena.
pub fn list(arena: std.mem.Allocator, io: Io, dir_path: []const u8) ![]Entry {
    var dir = try Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var items: std.ArrayList(Entry) = .empty;
    errdefer items.deinit(arena);

    var it = dir.iterate();
    while (try it.next(io)) |raw| {
        if (std.mem.eql(u8, raw.name, ".") or std.mem.eql(u8, raw.name, "..")) continue;

        // `raw.name` borrows the iterator's internal buffer and is invalidated
        // by the next `next`. Copying it into the arena makes it stable.
        const name = try arena.dupe(u8, raw.name);

        var size: u64 = 0;
        var mtime_ns: i96 = 0;
        // A file may disappear between `next` and `stat`; missing metadata
        // becomes zero rather than crashing the app.
        if (dir.statFile(io, name, .{ .follow_symlinks = false })) |st| {
            size = st.size;
            mtime_ns = st.mtime.toNanoseconds();
        } else |_| {}

        try items.append(arena, .{
            .name = name,
            .kind = raw.kind,
            .size = size,
            .mtime_ns = mtime_ns,
        });
    }

    // Sort in place: O(1) extra memory, no allocator.
    std.mem.sort(Entry, items.items, {}, lessThan);
    return items.items;
}

/// Formats a size into the caller's buffer: zero allocation per frame.
pub fn formatSize(buf: []u8, size: u64) []const u8 {
    const units = [_][]const u8{ "B", "K", "M", "G", "T" };
    var value: f64 = @floatFromInt(size);
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    if (unit == 0) {
        return std.fmt.bufPrint(buf, "{d} {s}", .{ size, units[unit] }) catch "?";
    }
    return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ value, units[unit] }) catch "?";
}

test "list: ordena diretórios primeiro e nomes em seguida" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true, .access_sub_paths = true });
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "oi" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "abc" });
    try tmp.dir.createDir(io, "z_dir", .default_dir);

    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(io, &path_buf);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const entries = try list(arena.allocator(), io, path_buf[0..path_len]);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("z_dir", entries[0].name);
    try std.testing.expectEqual(Io.File.Kind.directory, entries[0].kind);
    try std.testing.expectEqualStrings("a.txt", entries[1].name);
    try std.testing.expectEqualStrings("b.txt", entries[2].name);
    try std.testing.expectEqual(@as(u64, 3), entries[1].size);

    // Reset with retained capacity: the second listing reuses the arena
    // instead of allocating new blocks.
    _ = arena.reset(.retain_capacity);
    const again = try list(arena.allocator(), io, path_buf[0..path_len]);
    try std.testing.expectEqual(@as(usize, 3), again.len);
    try std.testing.expectEqualStrings("a.txt", again[1].name);
}

test "formatSize escreve no buffer do chamador" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 B", formatSize(&buf, 512));
    try std.testing.expectEqualStrings("1.5 K", formatSize(&buf, 1536));
}

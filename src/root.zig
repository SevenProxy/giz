//! `giz` library: modules re-exported for tests and consumers.

pub const filesystem = @import("filesystem.zig");
pub const terminal = @import("terminal.zig");
pub const app = @import("app.zig");
pub const ui = @import("ui.zig");

test {
    // Importing inside a `test` block pulls in those files' tests.
    _ = filesystem;
    _ = terminal;
    _ = app;
    _ = ui;
}

test "módulos carregam" {
    try @import("std").testing.expect(ui.visibleRows(24) == 17);
}

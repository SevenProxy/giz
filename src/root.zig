//! Biblioteca `giz`: módulos reexportados para os testes e consumidores.

pub const filesystem = @import("filesystem.zig");
pub const terminal = @import("terminal.zig");
pub const app = @import("app.zig");
pub const ui = @import("ui.zig");

test {
    // Importar dentro de um bloco `test` inclui os testes desses arquivos.
    _ = filesystem;
    _ = terminal;
    _ = app;
    _ = ui;
}

test "módulos carregam" {
    try @import("std").testing.expect(ui.visibleRows(24) == 17);
}

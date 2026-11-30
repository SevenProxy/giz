# giz

A minimalist yazi-style terminal file explorer written in Zig 0.16, built as a
lab for **allocation and lifetimes**.

## Usage

```sh
zig build
./zig-out/bin/giz          # open the current directory
./zig-out/bin/giz /tmp     # open a specific path
zig build run -- /tmp      # build and run
zig build test             # run tests (with leak detection)
```

Keys: `↑↓` move, `Enter` opens a directory, `Backspace` goes up, `PgUp/PgDn`
jump pages, `q` or `Ctrl-C` quits. The lower panel shows the first bytes of the
selected file.

## Layout

| File | Role |
| --- | --- |
| `src/filesystem.zig` | listing, metadata, sorting, size formatting |
| `src/app.zig` | navigation state and memory owners |
| `src/terminal.zig` | raw mode, key parser, window size |
| `src/ui.zig` | screen rendering, no per-frame allocation |
| `src/main.zig` | wires the modules together and drives the loop |

## Memory management: the core idea

In Rust the compiler makes you prove who owns each value. Zig has no borrow
checker and no GC: **whoever allocates, frees**. The upside is that ownership is
explicit and predictable; the cost is that you have to design the owners
yourself.

The rule that guided this project: *put things that die together in the same
allocator*.

| Resource | Owner | Lifetime |
| --- | --- | --- |
| CLI arguments | `init.arena` | until the process exits |
| listing names/metadata | `listing_arena` | until the next `reload` |
| current path | `path_buf` (fixed array) | while `App` exists |
| status and preview | fixed buffers | while `App` exists |
| keyboard read buffer | `Input.buffer` | while `Input` exists |
| screen write buffer | `out_buf` in `main` | while the loop runs |

### Why an arena for the listing

`filesystem.list` takes an `Allocator` and puts **everything** in it: each
copied `name` (`arena.dupe`) and each `ArrayList` entry. This works because the
whole directory is one batch with a single lifetime: when you navigate away,
the entire old batch dies at once.

Two details matter:

1. `Dir.Iterator.next()` returns an `Entry.name` that **borrows** the iterator's
   internal buffer and is invalidated by the next `next()`. It is the same
   problem as a `&str` in Rust pointing at a reused buffer. Copying it into the
   arena is what turns that loan into stable data.
2. `App.reload` calls `arena.reset(.retain_capacity)`. It frees everything at
   once but keeps the large block allocated for the next listing — analogous to
   `Vec::clear()` keeping its `capacity`, but for many objects at the same time.

Notice that `list` returns only `.items` (a slice) and drops the `ArrayList`.
With a normal allocator that would leak the capacity; with an arena it is
intentional: individual frees are no-ops, the arena is the only owner.

### Why fixed buffers everywhere else

Paths, status, preview, and interface lines have known maximum sizes.
`std.fmt.bufPrint` writes into those buffers and returns a slice of them: zero
allocations per frame, zero fragmentation, zero `free` calls. `ui.render` never
calls `allocPrint`.

### Structs that point at themselves

`std.Io.File.Reader` and `std.Io.File.Writer` store a pointer to their own
buffer, and the vtable uses `@fieldParentPtr` to recover the struct. The
consequence: **do not copy these structs after initialization**. That is why
`Input.init` is a method taking `*Input` and the caller writes
`var input: Input = undefined; input.init(...)`. The same applies to
`var out = file.writer(...)` in `main`.

### Errors and cleanup

Zig has no `Drop`. Cleanup is written next to acquisition with `defer`/
`errdefer`: `defer dir.close(io)`, `defer app.deinit()`, `defer raw.exit()`.
`try` propagates errors and the `defer`s run in reverse order. Tests use
`std.testing.allocator`, which fails if any allocated byte is not released.

### Compared to what you already know from Rust

- `[]const u8` in Zig is just `(pointer, length)` — it carries no lifetime.
  You must ensure the owner outlives the slice (which is what `dupe` solves).
- `ArenaAllocator` ≈ an arena crate/`bumpalo`: cheap allocation, bulk release,
  no individual frees.
- An explicit `Allocator` ≈ replacing Rust's global allocator with a parameter
  on every function that allocates.
- `error` sets are like `Result<T, E>` with `E` fixed in the signature;
  `catch` is `match`/`unwrap_or_else`.

### Exercises

1. Replace `listing_arena` with `init.gpa` without freeing the entries and run
   `zig build test`: the testing allocator reports the leak.
2. Remove `arena.dupe` in `filesystem.list` and navigate: names get corrupted
   because the iterator buffer is reused.
3. Replace `.retain_capacity` with `.free_all` in `reload` and observe the
   syscall cost of repeated navigation.
4. Replace a `bufPrint` in `ui` with `allocPrint` without freeing it: the frame
   test shows the allocation difference.

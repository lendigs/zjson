# zjson

Zero-dependency JSON library for Zig `0.17.1` with explicit memory ownership, comptime reflection, streaming, and heap-free diagnostics.

[![CI](https://github.com/lendigs/zjson/actions/workflows/ci.yml/badge.svg)](https://github.com/lendigs/zjson/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig 0.17.1](https://img.shields.io/badge/zig-0.17.1-orange.svg)](https://ziglang.org/download/)

## Install

```sh
zig fetch --save=zjson https://github.com/lendigs/zjson/archive/refs/tags/v0.1.0.tar.gz
```

`build.zig`:

```zig
const zjson = b.dependency("zjson", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zjson", zjson.module("zjson"));
```

A `"json"` alias pointing to the exact same module instance is also exported (`zjson.Value == json.Value`).

## Quick Start

```zig
const std = @import("std");
const json = @import("zjson");

const User = struct { name: []const u8, age: u8, email: ?[]const u8 = null };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    const user = try json.parse(User, gpa, "{\"name\":\"Max\",\"age\":18}");
    defer user.deinit();

    const text = try json.stringify(gpa, user.value);
    defer gpa.free(text);

    std.debug.print("{s}\n", .{text});
}
```

## Common APIs

- **Typed parse/serialize**: `parse`, `parseWith`, `parseFromReader`, `stringify`, `stringifyPretty`, `stringifyWith`, `writeToWriter`, `fmt`.
- **Extraction/validation (0 allocs for scalars)**: `isValid`, `validate`, `matches`, `validateAs`, `extract`, `extractScalar`.
- **Partial update**: `update`, `updateScalar`, `Parsed.update`.
- **Dynamic DOM**: `parseValue`, `parseValueFromReader`, `fromValue`, `toValue`, `Document`, `Value`.
- **Streaming & NDJSON**: `iterate`, `ArrayIterator`, `StreamParser`, `lines`, `LinesIterator`, `writeLine`, `appendLine`.
- **Pointer/Patch/Merge**: `diff`, `applyPatch` (RFC 6902), `mergePatch` (RFC 7396), `getPointer` (RFC 6901), `format`, `minify`, `merge`, `clone`, `eql`.
- **File I/O (`std.Io`)**: `load`, `loadValue`, `save`, `savePretty`, `loadOrDefault`, `loadOrCreate`, `getFile`, `setFile`, `removeFileValue`.
- **Diagnostics**: pass `.diagnostics = &diag` in `ParseOptions` for line, column, byte offset, and path without heap allocation.

Full `///` documentation is embedded in `src/` for IDE hover support. Runnable examples are in `examples/` (`zig build examples`).

## Memory Ownership

- `parse`, `parseValue`, `load`, `extract`, `update` copy strings into an inline `ArenaAllocator` by default (`.copy_strings`); release with a single `defer x.deinit();`.
- `.allocation = .borrow_strings` borrows unescaped strings directly from the input slice (keep input alive until `deinit()`).
- `iterate().next()` and `lines().next()` reuse an internal arena valid until the next call; use `nextOwned(allocator)` or `detach(allocator, elem)` to keep an element.
- `stringify`, `stringifyPretty`, `format`, and `minify` return caller-owned slices freed with `allocator.free`.

## Benchmarks (`ReleaseFast`, `~10 KB`, median of 5x200 runs)

| Benchmark | Median | Throughput | Allocs | Peak Alloc |
| --- | ---: | ---: | ---: | ---: |
| `zjson.parse (copy)` | 31.78 us | 315.8 MB/s | 8 | 54348 B |
| `std.json.parseFromSlice (copy)` | 48.15 us | 208.4 MB/s | 9 | 54525 B |
| `zjson.parse (zero-copy)` | 26.64 us | 376.7 MB/s | 5 | 21256 B |
| `std.json.parseFromSlice (borrow)` | 40.48 us | 247.9 MB/s | 7 | 34581 B |
| `zjson.parseValue (copy)` | 51.00 us | 196.8 MB/s | 8 | 110700 B |
| `std.json.parseFromSlice(Value,copy)` | 82.00 us | 122.4 MB/s | 9 | 108533 B |
| `zjson.stringify` | 20.92 us | 479.8 MB/s | 7 | 16703 B |
| `std.json.Stringify.valueAlloc` | 21.72 us | 462.2 MB/s | 7 | 16703 B |
| `zjson.isValid` | 15.39 us | 652.3 MB/s | 0 | 0 B |
| `std.json.validate` | 16.82 us | 596.8 MB/s | 1 | 129 B |
| `zjson.extractScalar(early,prefix)*` | 187.4 ns | 5.34 M op/s | 0 | 0 B |

`Peak Alloc` measures live bytes requested through `CountingAllocator`, not process RSS. On heavy escaped Unicode (`unicode+esc[2k]`), `std.json` is faster (`346.8` vs `248.2 MB/s`). Details: [`benchmarks/README.md`](benchmarks/README.md).

## Limitations

- Non-allocating path/pointer APIs (`getPath`, `removePath`, `extractScalar`, `getPointer`) decode escaped keys into a 256-byte stack buffer. Allocating APIs fall back to the allocator.
- `validateAs` rejects custom `jsonParse`/`jsonParseFromValue` at compile time; use `validateAsAlloc`.
- Managed `ArrayList`/`StringHashMap` are supported for serialization only; deserialization expects unmanaged types.
- `Diagnostics.path()` stores up to 512 bytes inline.
- `JSONTestSuite` (`318` files, pinned via `./scripts/fetch-jsontestsuite.sh`): `y_*` `95/95`, `n_*` `188/188`, `i_*` `11 accepted / 24 rejected`.

## Commands

```sh
zig fmt --check src tests examples benchmarks build.zig build.zig.zon
zig build
zig build test --summary all
./scripts/fetch-jsontestsuite.sh && zig build test -Drequire-jsontestsuite=true --summary all
zig build examples
zig build bench
```

## License

MIT — see [LICENSE](LICENSE).

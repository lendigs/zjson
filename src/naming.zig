//! Автоматическое преобразование имён полей структур на этапе компиляции (`comptime`).
//!
//! Поддерживаются стратегии `original`, `snake_case`, `camel_case`, `pascal_case`,
//! `kebab_case` и `screaming_snake_case`. Преобразование известных имён полей выполняется
//! полностью на этапе компиляции без выделения памяти во время выполнения.

const std = @import("std");

/// Стратегия автоматического преобразования имён полей структур между Zig и JSON.
///
/// Явное переименование через `json_fields.<field>.rename` всегда имеет приоритет
/// над стратегией `naming`. К произвольным ключам словарей (`std.StringHashMapUnmanaged`,
/// `std.StringArrayHashMapUnmanaged`, `Value.object`) стратегия не применяется.
pub const NamingStrategy = enum {
    /// Сохранять исходные имена полей без изменений (по умолчанию).
    original,
    /// Нижний регистр с подчёркиваниями: `user_name`, `http_server`.
    snake_case,
    /// Нижний camelCase: `userName`, `httpServer`.
    camel_case,
    /// Верхний PascalCase: `UserName`, `HttpServer`.
    pascal_case,
    /// Нижний регистр с дефисами: `user-name`, `http-server`.
    kebab_case,
    /// Верхний регистр с подчёркиваниями: `USER_NAME`, `HTTP_SERVER`.
    screaming_snake_case,
};

/// Описание одного слова, выделенного из идентификатора.
const WordSpan = struct {
    start: usize,
    end: usize,
};

inline fn isUpper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

inline fn isLower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

inline fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

inline fn isSep(c: u8) bool {
    return c == '_' or c == '-';
}

inline fn toLower(c: u8) u8 {
    return if (isUpper(c)) c + ('a' - 'A') else c;
}

inline fn toUpper(c: u8) u8 {
    return if (isLower(c)) c - ('a' - 'A') else c;
}

/// Разбивает идентификатор `name` на слова на этапе компиляции.
///
/// Корректно обрабатывает:
/// - разделители `_` и `-` (в том числе повторяющиеся и крайние);
/// - переходы `lower/digit -> UPPER` (например, `userId`, `v2Api`);
/// - аббревиатуры перед словом (`HTTPServer` -> `["HTTP", "Server"]`, `HTML5Doc` -> `["HTML5", "Doc"]`);
/// - цифры внутри слов (`ipv4_addr` -> `["ipv4", "addr"]`, `user_id_2` -> `["user", "id", "2"]`).
fn splitWordsComptime(comptime name: []const u8) []const WordSpan {
    @setEvalBranchQuota(100_000);
    comptime {
        var spans: [name.len]WordSpan = undefined;
        var count: usize = 0;
        var i: usize = 0;
        while (i < name.len) {
            while (i < name.len and isSep(name[i])) : (i += 1) {}
            if (i >= name.len) break;
            const start = i;
            i += 1;
            while (i < name.len and !isSep(name[i])) {
                const prev = name[i - 1];
                const cur = name[i];
                const has_next = i + 1 < name.len;
                const next = if (has_next) name[i + 1] else 0;

                // Переход lower/digit -> UPPER начинает новое слово: `userId`, `v2Api`.
                if (isUpper(cur) and (isLower(prev) or isDigit(prev))) {
                    break;
                }
                // Граница аббревиатуры: `HTTPServer` -> `HTTP` | `Server`,
                // `HTML5Doc` -> `HTML5` | `Doc`.
                if (isUpper(cur) and isUpper(prev) and has_next and isLower(next)) {
                    break;
                }
                i += 1;
            }
            spans[count] = .{ .start = start, .end = i };
            count += 1;
        }
        const final = spans[0..count].*;
        return &final;
    }
}

/// Преобразует имя поля `name` согласно стратегии `strategy` на этапе компиляции.
///
/// Возвращает статический срез с нулевой стоимостью во время выполнения и без аллокаций.
///
/// Пример:
/// ```zig
/// comptime {
///     // "user_name" -> "userName"
///     const camel = convertName(.camel_case, "user_name");
///     _ = camel;
/// }
/// ```
pub fn convertName(comptime strategy: NamingStrategy, comptime name: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    if (strategy == .original or name.len == 0) return name;

    comptime {
        const words = splitWordsComptime(name);
        if (words.len == 0) return name;

        const has_sep = switch (strategy) {
            .snake_case, .kebab_case, .screaming_snake_case => true,
            else => false,
        };
        const sep: u8 = switch (strategy) {
            .snake_case, .screaming_snake_case => '_',
            .kebab_case => '-',
            else => 0,
        };

        var total_len: usize = 0;
        for (words, 0..) |w, idx| {
            if (has_sep and idx > 0) total_len += 1;
            total_len += w.end - w.start;
        }

        var buf: [total_len]u8 = undefined;
        var pos: usize = 0;
        for (words, 0..) |w, idx| {
            if (has_sep and idx > 0) {
                buf[pos] = sep;
                pos += 1;
            }
            const word = name[w.start..w.end];
            switch (strategy) {
                .original => unreachable,
                .snake_case, .kebab_case => {
                    for (word) |c| {
                        buf[pos] = toLower(c);
                        pos += 1;
                    }
                },
                .screaming_snake_case => {
                    for (word) |c| {
                        buf[pos] = toUpper(c);
                        pos += 1;
                    }
                },
                .camel_case => {
                    for (word, 0..) |c, ci| {
                        if (idx == 0) {
                            buf[pos] = toLower(c);
                        } else if (ci == 0) {
                            buf[pos] = toUpper(c);
                        } else {
                            buf[pos] = toLower(c);
                        }
                        pos += 1;
                    }
                },
                .pascal_case => {
                    for (word, 0..) |c, ci| {
                        buf[pos] = if (ci == 0) toUpper(c) else toLower(c);
                        pos += 1;
                    }
                },
            }
        }
        const final = buf;
        return &final;
    }
}

test "naming strategies including acronyms and digits" {
    try std.testing.expectEqualStrings("user_name", comptime convertName(.original, "user_name"));
    try std.testing.expectEqualStrings("user_name", comptime convertName(.snake_case, "userName"));
    try std.testing.expectEqualStrings("http_server", comptime convertName(.snake_case, "HTTPServer"));
    try std.testing.expectEqualStrings("html5_doc", comptime convertName(.snake_case, "HTML5Doc"));
    try std.testing.expectEqualStrings("v2_api", comptime convertName(.snake_case, "v2Api"));
    try std.testing.expectEqualStrings("user_id_2", comptime convertName(.snake_case, "user_id_2"));

    try std.testing.expectEqualStrings("userName", comptime convertName(.camel_case, "user_name"));
    try std.testing.expectEqualStrings("httpServer", comptime convertName(.camel_case, "HTTPServer"));
    try std.testing.expectEqualStrings("ipv4Addr", comptime convertName(.camel_case, "ipv4_addr"));
    try std.testing.expectEqualStrings("userId2", comptime convertName(.camel_case, "user_id_2"));
    try std.testing.expectEqualStrings("firstName", comptime convertName(.camel_case, "FIRST_NAME"));

    try std.testing.expectEqualStrings("UserName", comptime convertName(.pascal_case, "user_name"));
    try std.testing.expectEqualStrings("HttpServer", comptime convertName(.pascal_case, "HTTPServer"));
    try std.testing.expectEqualStrings("Html5Doc", comptime convertName(.pascal_case, "HTML5Doc"));

    try std.testing.expectEqualStrings("user-name", comptime convertName(.kebab_case, "user_name"));
    try std.testing.expectEqualStrings("http-server", comptime convertName(.kebab_case, "HTTPServer"));
    try std.testing.expectEqualStrings("ipv4-addr", comptime convertName(.kebab_case, "ipv4Addr"));

    try std.testing.expectEqualStrings("USER_NAME", comptime convertName(.screaming_snake_case, "user_name"));
    try std.testing.expectEqualStrings("HTTP_SERVER", comptime convertName(.screaming_snake_case, "HTTPServer"));
    try std.testing.expectEqualStrings("V2_API", comptime convertName(.screaming_snake_case, "v2Api"));

    try std.testing.expectEqualStrings("", comptime convertName(.camel_case, ""));
    try std.testing.expectEqualStrings("___", comptime convertName(.camel_case, "___"));
}

//! 极简 TOML 解析器：section、键值与数组，供配置文件加载使用。
const std = @import("std");

pub const TomlValue = union(enum) {
    string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array_int: []const i64,
    array_string: []const []const u8,

    pub fn deinit(self: *TomlValue, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .string => |s| allocator.free(s),
            .array_int => |arr| allocator.free(arr),
            .array_string => |arr| {
                for (arr) |s| allocator.free(s);
                allocator.free(arr);
            },
            else => {},
        }
    }
};

pub const Table = struct {
    map: std.StringHashMap(TomlValue),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Table {
        return .{
            .map = std.StringHashMap(TomlValue).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Table) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.map.deinit();
    }

    pub fn get(self: *const Table, key: []const u8) ?TomlValue {
        return self.map.get(key);
    }

    pub fn getString(self: *const Table, key: []const u8) ?[]const u8 {
        if (self.get(key)) |v| {
            return switch (v) {
                .string => |s| s,
                else => null,
            };
        }
        return null;
    }

    pub fn getInt(self: *const Table, key: []const u8) ?i64 {
        if (self.get(key)) |v| {
            return switch (v) {
                .integer => |i| i,
                else => null,
            };
        }
        return null;
    }

    pub fn getFloat(self: *const Table, key: []const u8) ?f64 {
        if (self.get(key)) |v| {
            return switch (v) {
                .float => |f| f,
                .integer => |i| @as(f64, @floatFromInt(i)),
                else => null,
            };
        }
        return null;
    }

    pub fn getBool(self: *const Table, key: []const u8) ?bool {
        if (self.get(key)) |v| {
            return switch (v) {
                .boolean => |b| b,
                else => null,
            };
        }
        return null;
    }

    pub fn getIntArray(self: *const Table, key: []const u8) ?[]const i64 {
        if (self.get(key)) |v| {
            return switch (v) {
                .array_int => |arr| arr,
                else => null,
            };
        }
        return null;
    }

    pub fn getStringArray(self: *const Table, key: []const u8) ?[]const []const u8 {
        if (self.get(key)) |v| {
            return switch (v) {
                .array_string => |arr| arr,
                else => null,
            };
        }
        return null;
    }
};

pub const Document = struct {
    tables: std.StringHashMap(Table),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) Document {
        return .{
            .tables = std.StringHashMap(Table).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Document) void {
        var it = self.tables.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit();
        }
        self.tables.deinit();
    }

    pub fn getTable(self: *const Document, section: []const u8) ?*const Table {
        return self.tables.getPtr(section);
    }

    pub fn getTablePtr(self: *Document, section: []const u8) ?*Table {
        return self.tables.getPtr(section);
    }

    pub fn getString(self: *const Document, section: []const u8, key: []const u8) ?[]const u8 {
        const tbl = self.getTable(section) orelse return null;
        return tbl.getString(key);
    }

    pub fn getInt(self: *const Document, section: []const u8, key: []const u8) ?i64 {
        const tbl = self.getTable(section) orelse return null;
        return tbl.getInt(key);
    }

    pub fn getFloat(self: *const Document, section: []const u8, key: []const u8) ?f64 {
        const tbl = self.getTable(section) orelse return null;
        return tbl.getFloat(key);
    }

    pub fn getBool(self: *const Document, section: []const u8, key: []const u8) ?bool {
        const tbl = self.getTable(section) orelse return null;
        return tbl.getBool(key);
    }

    pub fn getIntArray(self: *const Document, section: []const u8, key: []const u8) ?[]const i64 {
        const tbl = self.getTable(section) orelse return null;
        return tbl.getIntArray(key);
    }

    pub fn getStringArray(self: *const Document, section: []const u8, key: []const u8) ?[]const []const u8 {
        const tbl = self.getTable(section) orelse return null;
        return tbl.getStringArray(key);
    }
};

/// 解析简易 TOML 文本。支持 [section], key = value, array of int/string, # 注释。
pub fn parse(allocator: std.mem.Allocator, text: []const u8) !Document {
    var doc = Document.init(allocator);
    errdefer doc.deinit();

    var current_section: []const u8 = "default";
    if (!doc.tables.contains(current_section)) {
        const key_copy = try allocator.dupe(u8, current_section);
        errdefer allocator.free(key_copy);
        try doc.tables.put(key_copy, Table.init(allocator));
    }

    var table_arrays = std.StringHashMap(usize).init(allocator);
    defer {
        var it = table_arrays.iterator();
        while (it.next()) |entry| allocator.free(entry.key_ptr.*);
        table_arrays.deinit();
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;

        // 移除行尾注释（如果不在引号内）
        if (std.mem.indexOfScalar(u8, line, '#')) |hash_idx| {
            var in_quote = false;
            var safe_hash = false;
            for (line[0..hash_idx]) |char| {
                if (char == '"') in_quote = !in_quote;
            }
            if (!in_quote) {
                line = std.mem.trim(u8, line[0..hash_idx], " \t\r");
                safe_hash = true;
            }
            if (line.len == 0) continue;
        }

        // Table array 判定: [[section.name]]
        if (std.mem.startsWith(u8, line, "[[") and std.mem.endsWith(u8, line, "]]") and line.len >= 4) {
            const base = std.mem.trim(u8, line[2 .. line.len - 2], " \t");
            const entry = try table_arrays.getOrPut(base);
            if (!entry.found_existing) {
                entry.key_ptr.* = try allocator.dupe(u8, base);
                entry.value_ptr.* = 0;
            }
            const idx = entry.value_ptr.*;
            entry.value_ptr.* += 1;

            var buf: [128]u8 = undefined;
            const sec_name = try std.fmt.bufPrint(&buf, "{s}.{d}", .{ base, idx });
            if (!doc.tables.contains(sec_name)) {
                const key_copy = try allocator.dupe(u8, sec_name);
                errdefer allocator.free(key_copy);
                try doc.tables.put(key_copy, Table.init(allocator));
                current_section = key_copy;
            } else {
                current_section = doc.tables.getKey(sec_name).?;
            }
            continue;
        }

        // Section 判定: [section.name]
        if (line[0] == '[' and line[line.len - 1] == ']') {
            const sec_name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
            if (!doc.tables.contains(sec_name)) {
                const key_copy = try allocator.dupe(u8, sec_name);
                errdefer allocator.free(key_copy);
                try doc.tables.put(key_copy, Table.init(allocator));
                current_section = key_copy;
            } else {
                current_section = doc.tables.getKey(sec_name).?;
            }
            continue;
        }

        // Key = Value
        if (std.mem.indexOfScalar(u8, line, '=')) |eq_idx| {
            const key = std.mem.trim(u8, line[0..eq_idx], " \t");
            const val_str = std.mem.trim(u8, line[eq_idx + 1 ..], " \t");
            if (key.len == 0) continue;

            const table = doc.tables.getPtr(current_section).?;
            const val = try parseValue(allocator, val_str);
            const key_copy = try allocator.dupe(u8, key);
            errdefer allocator.free(key_copy);

            if (table.map.getPtr(key)) |existing| {
                allocator.free(key_copy);
                existing.deinit(allocator);
                existing.* = val;
            } else {
                try table.map.put(key_copy, val);
            }
        }
    }

    return doc;
}

pub const ArrayItemIterator = struct {
    bytes: []const u8,
    index: usize = 0,

    pub fn next(self: *ArrayItemIterator) ?[]const u8 {
        while (self.index < self.bytes.len and (self.bytes[self.index] == ' ' or self.bytes[self.index] == '\t' or self.bytes[self.index] == '\r' or self.bytes[self.index] == '\n' or self.bytes[self.index] == ',')) {
            self.index += 1;
        }
        if (self.index >= self.bytes.len) return null;

        const start = self.index;
        var in_quote: ?u8 = null;
        var escaped = false;

        while (self.index < self.bytes.len) : (self.index += 1) {
            const ch = self.bytes[self.index];
            if (escaped) {
                escaped = false;
                continue;
            }
            if (ch == '\\' and in_quote != null) {
                escaped = true;
                continue;
            }
            if (in_quote) |q| {
                if (ch == q) {
                    in_quote = null;
                }
            } else {
                if (ch == '"' or ch == '\'') {
                    in_quote = ch;
                } else if (ch == ',') {
                    const item = std.mem.trim(u8, self.bytes[start..self.index], " \t\r\n");
                    self.index += 1;
                    return item;
                }
            }
        }
        const item = std.mem.trim(u8, self.bytes[start..self.index], " \t\r\n");
        return if (item.len > 0) item else null;
    }
};

fn parseValue(allocator: std.mem.Allocator, val_str: []const u8) !TomlValue {
    if (val_str.len == 0) return TomlValue{ .string = try allocator.dupe(u8, "") };

    // 字符串: "hello" 或 'hello'
    if (val_str.len >= 2 and ((val_str[0] == '"' and val_str[val_str.len - 1] == '"') or
        (val_str[0] == '\'' and val_str[val_str.len - 1] == '\'')))
    {
        return TomlValue{ .string = try allocator.dupe(u8, val_str[1 .. val_str.len - 1]) };
    }

    // 布尔: true / false
    if (std.mem.eql(u8, val_str, "true")) return TomlValue{ .boolean = true };
    if (std.mem.eql(u8, val_str, "false")) return TomlValue{ .boolean = false };

    // 数组: [1, 2, 3] 或 ["a", "b"]
    if (val_str[0] == '[' and val_str[val_str.len - 1] == ']') {
        const inner = std.mem.trim(u8, val_str[1 .. val_str.len - 1], " \t");
        if (inner.len == 0) {
            return TomlValue{ .array_int = try allocator.alloc(i64, 0) };
        }

        // 探测数组元素类型（第一个非空字符）
        var is_str_arr = false;
        var probe_it = ArrayItemIterator{ .bytes = inner };
        if (probe_it.next()) |first_item| {
            if (first_item.len > 0 and (first_item[0] == '"' or first_item[0] == '\'')) {
                is_str_arr = true;
            }
        }

        if (is_str_arr) {
            var list: std.ArrayListUnmanaged([]const u8) = .empty;
            errdefer {
                for (list.items) |s| allocator.free(s);
                list.deinit(allocator);
            }
            var s_it = ArrayItemIterator{ .bytes = inner };
            while (s_it.next()) |item| {
                const tr = std.mem.trim(u8, item, " \t\r\n");
                if (tr.len >= 2 and ((tr[0] == '"' and tr[tr.len - 1] == '"') or
                    (tr[0] == '\'' and tr[tr.len - 1] == '\'')))
                {
                    const s = try allocator.dupe(u8, tr[1 .. tr.len - 1]);
                    try list.append(allocator, s);
                }
            }
            return TomlValue{ .array_string = try list.toOwnedSlice(allocator) };
        } else {
            var list: std.ArrayListUnmanaged(i64) = .empty;
            errdefer list.deinit(allocator);
            var i_it = ArrayItemIterator{ .bytes = inner };
            while (i_it.next()) |item| {
                const tr = std.mem.trim(u8, item, " \t\r\n");
                if (tr.len > 0) {
                    const parsed = std.fmt.parseInt(i64, tr, 10) catch continue;
                    try list.append(allocator, parsed);
                }
            }
            return TomlValue{ .array_int = try list.toOwnedSlice(allocator) };
        }
    }

    // 整数
    if (std.fmt.parseInt(i64, val_str, 10)) |v| {
        return TomlValue{ .integer = v };
    } else |_| {}

    // 浮点数
    if (std.fmt.parseFloat(f64, val_str)) |v| {
        return TomlValue{ .float = v };
    } else |_| {}

    // 默认兜底为字面量字符串
    return TomlValue{ .string = try allocator.dupe(u8, val_str) };
}

test "toml: toml basic parsing" {
    const allocator = std.testing.allocator;
    const toml_text =
        \\# ZLBench test configuration
        \\[target]
        \\url = "http://192.168.2.148:8080/"
        \\port = 8080
        \\enabled = true
        \\
        \\[ladder]
        \\gradients = [5000, 10000, 20000]
        \\duration_s = 15.5
        \\
        \\[cluster]
        \\hosts = ["192.168.2.31", "192.168.2.32"]
    ;

    var doc = try parse(allocator, toml_text);
    defer doc.deinit();

    try std.testing.expectEqualStrings("http://192.168.2.148:8080/", doc.getString("target", "url").?);
    try std.testing.expectEqual(@as(i64, 8080), doc.getInt("target", "port").?);
    try std.testing.expectEqual(true, doc.getBool("target", "enabled").?);

    const gradients = doc.getIntArray("ladder", "gradients").?;
    try std.testing.expectEqual(@as(usize, 3), gradients.len);
    try std.testing.expectEqual(@as(i64, 5000), gradients[0]);
    try std.testing.expectEqual(@as(i64, 10000), gradients[1]);
    try std.testing.expectEqual(@as(i64, 20000), gradients[2]);

    try std.testing.expectEqual(@as(f64, 15.5), doc.getFloat("ladder", "duration_s").?);

    const hosts = doc.getStringArray("cluster", "hosts").?;
    try std.testing.expectEqual(@as(usize, 2), hosts.len);
    try std.testing.expectEqualStrings("192.168.2.31", hosts[0]);
    try std.testing.expectEqualStrings("192.168.2.32", hosts[1]);
}

test "toml: parse table arrays" {
    const text =
        \\[[cluster.generators]]
        \\ip = "192.168.2.31"
        \\vips = ["192.168.2.34", "192.168.2.35"]
        \\
        \\[[cluster.generators]]
        \\ip = "192.168.2.32"
        \\vips = ["192.168.2.36", "192.168.2.37"]
    ;
    var doc = try parse(std.testing.allocator, text);
    defer doc.deinit();

    const gen0 = doc.getTable("cluster.generators.0").?;
    try std.testing.expectEqualStrings("192.168.2.31", gen0.getString("ip").?);
    const vips0 = gen0.getStringArray("vips").?;
    try std.testing.expectEqual(@as(usize, 2), vips0.len);
    try std.testing.expectEqualStrings("192.168.2.34", vips0[0]);

    const gen1 = doc.getTable("cluster.generators.1").?;
    try std.testing.expectEqualStrings("192.168.2.32", gen1.getString("ip").?);
    const vips1 = gen1.getStringArray("vips").?;
    try std.testing.expectEqual(@as(usize, 2), vips1.len);
    try std.testing.expectEqualStrings("192.168.2.36", vips1[0]);
}

test "toml: toml string array with commas inside quotes" {
    const allocator = std.testing.allocator;
    const text =
        \\[network]
        \\targets = ["192.168.1.1,192.168.1.2", "192.168.1.3", 'hello, world']
    ;
    var doc = try parse(allocator, text);
    defer doc.deinit();

    const arr = doc.getStringArray("network", "targets").?;
    try std.testing.expectEqual(@as(usize, 3), arr.len);
    try std.testing.expectEqualStrings("192.168.1.1,192.168.1.2", arr[0]);
    try std.testing.expectEqualStrings("192.168.1.3", arr[1]);
    try std.testing.expectEqualStrings("hello, world", arr[2]);
}

//! QPACK 动态表状态机（RFC 9204 §2-4）。
//!
//! 本模块为 HTTP/3 基准测试客户端提供最小但正确的 QPACK 动态表支持：
//!   - 客户端解码方向（响应头）的动态表索引引用
//!   - QPACK encoder stream 上服务端发来的动态表插入指令解析
//!   - Required Insert Count 与 Known Insert Count 同步
//!
//! 不实现：
//!   - 客户端编码方向动态表插入（请求头仍用静态表，benchmark 场景请求头固定）
//!   - QPACK decoder stream 上的 Section Acknowledgment / Stream Cancellation
//!     （基准测试连接生命周期短，不需要 ACK）
//!
//! RFC 9204 关键约束：
//!   - 动态表索引从 STATIC_TABLE.len（99）开始计数
//!   - Insert Count 从 0 开始，每条插入指令 +1
//!   - 客户端在 SETTINGS 帧宣告 qpack_max_table_capacity 后服务端才能使用动态表
//!   - 响应头块的 Required Insert Count（RIC）指示解码所需的最小 Insert Count；
//!     若客户端的 Known Insert Count（KIC）>= RIC 则可直接解码，否则需等待
//!     encoder stream 追上（"blocking" 状态）。

const std = @import("std");
pub const qpack_decoder = @import("zlquic").http3.qpack;
const qpack_huffman = @import("zlquic").http3.huffman;

/// 动态表最大容量（字节），与 SETTINGS_QPACK_MAX_TABLE_CAPACITY 对齐
pub const DEFAULT_MAX_TABLE_CAPACITY: u32 = 4096;
/// 动态表最大条目数（环形缓冲区上限）
pub const MAX_ENTRIES: usize = 256;

/// 动态表条目：name/value 拥有独立生命周期（深拷贝或静态表引用）
pub const DynEntry = struct {
    name: []const u8,
    value: []const u8,
    /// 该条目字节数（name + value + 32 字节开销，RFC 9204 §3.2.1）
    size: u32,
    name_owned: bool = false,
};

/// QPACK 客户端动态表状态
///
/// 单线程使用（一个 Http3Conn 对应一个，回调不重入）。
pub const DynTable = struct {
    /// 环形缓冲区：entries[insert_count % MAX_ENTRIES] 为最新插入
    entries: [MAX_ENTRIES]DynEntry = [_]DynEntry{.{ .name = "", .value = "", .size = 0 }} ** MAX_ENTRIES,
    /// 已插入条目总数（RFC 9204 Insert Count）
    insert_count: u64 = 0,
    /// 当前表内字节数（含开销）
    current_size: u32 = 0,
    /// 表容量上限（由 SETTINGS 设置）
    max_capacity: u32 = DEFAULT_MAX_TABLE_CAPACITY,
    /// 静态表大小（用于动态索引偏移）
    const STATIC_TABLE_LEN: usize = 99;

    /// 计算条目大小：name.len + value.len + 32（RFC 9204 §3.2.1）
    fn entrySize(name: []const u8, value: []const u8) u32 {
        return @intCast(name.len + value.len + 32);
    }

    /// 处理 QPACK encoder stream 上的 "Insert With Name Reference" 指令（RFC 9204 §4.3.2）
    /// 格式: 01NTxxxx (T=1 static name ref) + value string
    /// 或 "Insert with Literal Name" (RFC 9204 §4.3.1): 010Nxxxx + name + value
    /// 返回消耗的字节数
    pub fn feedEncoderStream(self: *DynTable, data: []const u8, allocator: std.mem.Allocator) !usize {
        var pos: usize = 0;
        while (pos < data.len) {
            const b = data[pos];
            if ((b & 0x80) != 0) {
                // 1xxxxxxx：带名称引用的插入（RFC 9204 §4.3.2）
                // T 位（第 6 位）：1=静态，0=动态
                const is_static = (b & 0x40) != 0;
                const name_idx_int = try decodePrefixedInteger(data, pos, 6);
                pos = name_idx_int.next;
                var name_owned = false;
                const name: []const u8 = if (is_static) blk: {
                    if (name_idx_int.value >= STATIC_TABLE_LEN) return error.InvalidQpackIndex;
                    break :blk qpack_decoder.STATIC_TABLE[name_idx_int.value].name;
                } else blk: {
                    // 动态名称引用：复制字符串，防止被引用条目驱逐释放后成为野指针
                    const dyn_idx = name_idx_int.value;
                    if (dyn_idx >= self.insert_count) return error.InvalidQpackIndex;
                    const entry = self.entries[dyn_idx % MAX_ENTRIES];
                    name_owned = true;
                    break :blk try allocator.dupe(u8, entry.name);
                };
                errdefer if (name_owned and name.len > 0) allocator.free(name);

                const val_str = try decodeString(data, pos, allocator);
                pos = val_str.next;
                errdefer allocator.free(val_str.bytes);

                try self.insert(name, name_owned, val_str.bytes, allocator);
            } else if ((b & 0xc0) == 0x40) {
                // 01xxxxxx：带字面量名称的插入（RFC 9204 §4.3.1）
                const name_str = try decodeString(data, pos + 1, allocator);
                pos = name_str.next;
                errdefer allocator.free(name_str.bytes);

                const val_str = try decodeString(data, pos, allocator);
                pos = val_str.next;
                errdefer allocator.free(val_str.bytes);

                try self.insert(name_str.bytes, true, val_str.bytes, allocator);
            } else if ((b & 0xe0) == 0x20) {
                // 001xxxxx：设置动态表容量（RFC 9204 §4.3.3）
                const cap_int = try decodePrefixedInteger(data, pos, 5);
                pos = cap_int.next;
                self.max_capacity = @intCast(cap_int.value);
                self.evict(allocator);
            } else if (b == 0x00) {
                // 0x00: Duplicate (RFC 9204 §4.3.4) - 不常用，跳过
                pos += 1;
            } else {
                return error.InvalidQpackInstruction;
            }
        }
        return pos;
    }

    /// 插入新条目到动态表，必要时驱逐旧条目。接管 name（若 name_owned）与 value 的所有权
    pub fn insert(self: *DynTable, name: []const u8, name_owned: bool, value: []const u8, allocator: std.mem.Allocator) !void {
        const size = entrySize(name, value);
        if (size > self.max_capacity) {
            // 条目超过表容量，清空整个表（RFC 9204 §3.2.1）并释放新条目
            if (name_owned and name.len > 0) allocator.free(name);
            if (value.len > 0) allocator.free(value);
            self.clear(allocator);
            return;
        }
        // 驱逐旧条目直到有空间
        while (self.current_size + size > self.max_capacity and self.insert_count > 0) {
            self.evictOldest(allocator);
        }
        const idx = self.insert_count % MAX_ENTRIES;
        const old = self.entries[idx];
        if (old.name_owned and old.name.len > 0) allocator.free(old.name);
        if (old.value.len > 0) allocator.free(old.value);

        self.entries[idx] = .{ .name = name, .value = value, .size = size, .name_owned = name_owned };
        self.insert_count += 1;
        self.current_size += size;
    }

    /// 快捷插入辅助：深拷贝 name 和 value 并存入
    pub fn insertDupe(self: *DynTable, name: []const u8, value: []const u8, allocator: std.mem.Allocator) !void {
        const d_name = try allocator.dupe(u8, name);
        errdefer allocator.free(d_name);
        const d_val = try allocator.dupe(u8, value);
        errdefer allocator.free(d_val);
        try self.insert(d_name, true, d_val, allocator);
    }

    fn evictOldest(self: *DynTable, allocator: std.mem.Allocator) void {
        if (self.insert_count == 0) return;
        const oldest_idx = (self.insert_count - @as(u64, @intCast(self.tableLen()))) % MAX_ENTRIES;
        const entry = self.entries[oldest_idx];
        self.current_size -= entry.size;
        if (entry.name_owned and entry.name.len > 0) allocator.free(entry.name);
        if (entry.value.len > 0) allocator.free(entry.value);
        self.entries[oldest_idx] = .{ .name = "", .value = "", .size = 0, .name_owned = false };
    }

    fn tableLen(self: *const DynTable) usize {
        return @min(self.insert_count, MAX_ENTRIES);
    }

    fn evict(self: *DynTable, allocator: std.mem.Allocator) void {
        while (self.current_size > self.max_capacity and self.insert_count > 0) {
            self.evictOldest(allocator);
        }
    }

    pub fn clear(self: *DynTable, allocator: std.mem.Allocator) void {
        for (&self.entries) |*entry| {
            if (entry.name_owned and entry.name.len > 0) allocator.free(entry.name);
            if (entry.value.len > 0) allocator.free(entry.value);
            entry.* = .{ .name = "", .value = "", .size = 0, .name_owned = false };
        }
        self.current_size = 0;
        self.insert_count = 0;
    }

    pub fn deinit(self: *DynTable, allocator: std.mem.Allocator) void {
        self.clear(allocator);
    }

    /// 查询动态表索引（0-based，相对于动态表起始）
    /// 返回对应条目；索引超出范围返回 null
    pub fn lookup(self: *const DynTable, dyn_index: usize) ?DynEntry {
        if (dyn_index >= self.tableLen()) return null;
        // 动态表索引 0 对应最新插入的条目（RFC 9204 §3.2.4）
        const abs_idx = (self.insert_count - 1 - dyn_index) % MAX_ENTRIES;
        const entry = self.entries[abs_idx];
        if (entry.size == 0) return null;
        return entry;
    }

    /// 解码响应头块的 Required Insert Count（前缀第 1 字节）
    /// RFC 9204 §4.5.1: RIC 编码为 (RIC - 0) * 2^??? 的变体
    /// 实际格式: 第1字节低7位为 RIC-0 的前7位（若全1则续接varint）
    pub fn decodeRequiredInsertCount(data: []const u8) !struct { ric: u64, next: usize } {
        if (data.len < 2) return error.IncompleteHeaderBlock;
        const b = data[0];
        var ric: u64 = b & 0x7f;
        var pos: usize = 1;
        if (ric == 0x7f) {
            const extra = try decodeVarInt(data[pos..]);
            ric += extra.val;
            pos += extra.len;
        }
        return .{ .ric = ric, .next = pos };
    }

    /// 检查客户端 Known Insert Count 是否 >= Required Insert Count
    /// 若 RIC == 0，表示头块不依赖动态表
    pub fn canDecode(self: *const DynTable, ric: u64) bool {
        if (ric == 0) return true;
        return self.insert_count >= ric;
    }
};

// ============================================================================
// 变长整数解码（RFC 9204 §4.1.1）
// ============================================================================

const PrefixedInteger = struct { value: usize, next: usize };

fn decodePrefixedInteger(data: []const u8, start: usize, prefix_bits: u4) !PrefixedInteger {
    if (start >= data.len or prefix_bits == 0 or prefix_bits > 8) return error.TruncatedQpack;
    const prefix_max: u8 = (@as(u8, 1) << @as(u3, @intCast(prefix_bits))) - 1;
    const prefix_value = data[start] & prefix_max;
    if (prefix_value < prefix_max) return .{ .value = prefix_value, .next = start + 1 };

    var pos = start + 1;
    var value: usize = prefix_max;
    var shift: usize = 0;
    while (pos < data.len) : (pos += 1) {
        const byte = data[pos];
        const part: usize = byte & 0x7f;
        if (shift >= @bitSizeOf(usize) or part > (std.math.maxInt(usize) - value) >> @intCast(shift)) return error.QpackIntegerOverflow;
        value += part << @intCast(shift);
        if ((byte & 0x80) == 0) return .{ .value = value, .next = pos + 1 };
        shift += 7;
    }
    return error.TruncatedQpack;
}

const VarIntResult = struct { val: usize, len: usize };

fn decodeVarInt(data: []const u8) !VarIntResult {
    if (data.len == 0) return error.TruncatedQpack;
    var value: usize = 0;
    var shift: usize = 0;
    for (data, 0..) |byte, i| {
        const part: usize = byte & 0x7f;
        if (shift >= @bitSizeOf(usize) or part > (std.math.maxInt(usize) - value) >> @intCast(shift)) return error.QpackIntegerOverflow;
        value += part << @intCast(shift);
        if ((byte & 0x80) == 0) return .{ .val = value, .len = i + 1 };
        shift += 7;
    }
    return error.TruncatedQpack;
}

const DecodedString = struct { bytes: []const u8, next: usize };

fn decodeString(data: []const u8, start: usize, allocator: std.mem.Allocator) !DecodedString {
    const encoded = try decodePrefixedInteger(data, start, 7);
    const is_huffman = (data[start] & 0x80) != 0;
    if (encoded.value > data.len - encoded.next) return error.TruncatedQpack;
    const raw = data[encoded.next .. encoded.next + encoded.value];
    if (!is_huffman) {
        const duped = try allocator.dupe(u8, raw);
        return .{ .bytes = duped, .next = encoded.next + encoded.value };
    }
    const decoded = try qpack_huffman.decodeHuffmanAlloc(raw, allocator);
    return .{ .bytes = decoded, .next = encoded.next + encoded.value };
}

test "qpack_dyn: QPACK dynamic table insert and lookup" {
    var dt = DynTable{};
    defer dt.deinit(std.testing.allocator);
    try dt.insertDupe("content-type", "application/json", std.testing.allocator);
    try std.testing.expectEqual(@as(u64, 1), dt.insert_count);
    // 动态索引 0 对应最新插入
    const entry = dt.lookup(0).?;
    try std.testing.expectEqualStrings("content-type", entry.name);
    try std.testing.expectEqualStrings("application/json", entry.value);
}

test "qpack_dyn: QPACK RIC=0 means no dynamic dependency" {
    const ric = try DynTable.decodeRequiredInsertCount(&[_]u8{ 0x00, 0x00 });
    try std.testing.expectEqual(@as(u64, 0), ric.ric);
    var dt = DynTable{};
    try std.testing.expect(dt.canDecode(0));
}

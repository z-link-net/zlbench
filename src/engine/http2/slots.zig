//! HTTP/2 流槽位与开流准入守卫。
//!
//! 从 engine/http2.zig 拆出：canOpenStream 是纯函数（无副作用），把 RFC 7540 §5.1.1
//! 流 ID 上限、并发流上限、HEADERS 帧缓冲容量三条 fail-closed 判据集中在此，便于
//! 用边界用例覆盖；slot 的 epoch/measured 记账决定指标是否计入，同样归此文件。
const std = @import("std");
const http2 = @import("../http2.zig");
const Http2Conn = http2.Http2Conn;
const metrics = http2.metrics;

pub const StreamSlot = struct {
    stream_id: u32 = 0,
    start_ns: u64 = 0,
    sched_ns: u64 = 0,
    active: bool = false,
    last_status: u16 = 0,
    measured: bool = false,
    wu_pending: u64 = 0, // 该流已消费但尚未回 WINDOW_UPDATE 的 DATA 字节
    win: u64 = 65535, // 该流可发送的剩余字节（服务端初始窗口，WINDOW_UPDATE 递增）
    data_sent: usize = 0, // 该流已排队发送的请求体字节数
};

pub fn prepareRequestSlotAt(slot: *StreamSlot, stream_id: u32, dispatch_ns: u64, sched_ns: u64, m: *metrics.WorkerMetrics) bool {
    if (m.measurement_end_ns != 0 and dispatch_ns >= m.measurement_end_ns) return false;
    slot.stream_id = stream_id;
    slot.start_ns = dispatch_ns;
    slot.sched_ns = sched_ns;
    slot.measured = m.isMeasurementOpenAt(dispatch_ns);
    slot.active = true;
    return true;
}

/// fillStreams 开新流前的纯决策守卫（无副作用，便于单测覆盖边界）。
/// 任一条件成立即返回 false（fail-closed，禁止再开新流）：
///   1. 客户端流 ID 逼近 RFC 7540 §5.1.1 上限（2^31-1，留出一帧余量）；
///   2. 活动流数已达 max_streams；
///   3. 待写入的 HEADERS 帧（9 字节帧头 + HPACK 负载）超出发送缓冲容量。
pub fn canOpenStream(
    next_stream_id: u32,
    active_stream_count: usize,
    max_streams: usize,
    send_len: usize,
    hpack_req_len: usize,
    send_buf_cap: usize,
) bool {
    if (next_stream_id >= 0x7F_FF_FF_00) return false;
    if (active_stream_count >= max_streams) return false;
    if (send_len + 9 + hpack_req_len > send_buf_cap) return false;
    return true;
}

/// 是否存在测量窗口内的在途流（用于区分"空闲连接被服务端回收"与"在途请求失败"）
pub fn hasMeasuredInflight(self: *const Http2Conn) bool {
    for (self.stream_slots) |slot| {
        if (slot.active and slot.measured) return true;
    }
    return false;
}

test "slots: canOpenStream gate" {
    // 默认放行：远未到流 ID / 并发 / 缓冲上限
    try std.testing.expect(canOpenStream(1, 0, 100, 0, 64, 32768));

    // 流 ID 触及上限（>= 0x7FFF_FF00）→ 拒绝
    try std.testing.expect(!canOpenStream(0x7F_FF_FF_00, 0, 100, 0, 64, 32768));
    try std.testing.expect(canOpenStream(0x7F_FF_FE_FF, 0, 100, 0, 64, 32768));

    // 活动流数达到 max_streams → 拒绝；仍有一个空位 → 放行
    try std.testing.expect(!canOpenStream(1, 100, 100, 0, 64, 32768));
    try std.testing.expect(canOpenStream(1, 99, 100, 0, 64, 32768));

    // HEADERS 帧（9 + hpack）恰好越界 1 字节 → 拒绝；恰好填满 → 放行
    try std.testing.expect(!canOpenStream(1, 0, 100, 32768 - 9 - 64 + 1, 64, 32768));
    try std.testing.expect(canOpenStream(1, 0, 100, 32768 - 9 - 64, 64, 32768));
}

#!/usr/bin/env python3
"""第三方 HTTP/3 服务端（aioquic + pylsqpack），用于验证 zlbench 手写 H3 客户端的互操作性。

定位说明：这是**互操作冒烟**，不是门禁。它只回答一个问题 —— 我们用静态表手写编码的
HEADERS 字段，能否被一个严格遵循 RFC 的第三方 QPACK 解码器正确解出；不做动态表、
trailers、push、DATAGRAM 等能力面的符合性主张。

用法（通常由 scripts/h3_interop_smoke.sh 调用）：
    python3 scripts/h3_aioquic_server.py --port 44331 --cert c.pem --key k.pem --seconds 30
"""
import argparse
import asyncio

from aioquic.asyncio import serve, QuicConnectionProtocol
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated

STATS = {"requests": 0, "bodies": 0, "connections_terminated": 0}


class H3Protocol(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._http = H3Connection(self._quic)
        self._responded = set()

    def quic_event_received(self, event):
        if isinstance(event, ConnectionTerminated):
            STATS["connections_terminated"] += 1
        for h3_event in self._http.handle_event(event):
            self._on_h3(h3_event)

    def _on_h3(self, ev):
        if isinstance(ev, HeadersReceived):
            # 客户端发起的请求流：bidirectional，stream_id % 4 == 0
            if ev.stream_id % 4 != 0 or ev.stream_id in self._responded:
                return
            self._responded.add(ev.stream_id)
            STATS["requests"] += 1
            if STATS["requests"] <= 3 or STATS["requests"] % 1000 == 0:
                # 这行输出就是对端解码结果的直接证据（伪头逐条列出）
                hdrs = [(k.decode(), v.decode()) for k, v in ev.headers]
                print("DECODED_REQUEST #%d stream=%d %s" % (STATS["requests"], ev.stream_id, hdrs), flush=True)
            body = b"hello-from-aioquic-h3\n"
            self._http.send_headers(
                stream_id=ev.stream_id,
                headers=[
                    (b":status", b"200"),
                    (b"content-type", b"text/plain"),
                    (b"content-length", str(len(body)).encode()),
                    (b"server", b"aioquic-h3"),
                ],
                end_stream=False,
            )
            self._http.send_data(stream_id=ev.stream_id, data=body, end_stream=True)
            self.transmit()
        elif isinstance(ev, DataReceived):
            STATS["bodies"] += 1


async def run(port: int, cert: str, key: str, seconds: float) -> None:
    config = QuicConfiguration(is_client=False, alpn_protocols=["h3"], max_datagram_frame_size=65536)
    config.load_cert_chain(cert, key)
    server = await serve("127.0.0.1", port, configuration=config, create_protocol=H3Protocol)
    print("AIOQUIC_H3_READY port=%d" % port, flush=True)
    await asyncio.sleep(seconds)
    server.close()
    print("STATS %s" % STATS, flush=True)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--cert", required=True)
    ap.add_argument("--key", required=True)
    ap.add_argument("--seconds", type=float, default=30.0)
    a = ap.parse_args()
    try:
        asyncio.run(run(a.port, a.cert, a.key, a.seconds))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

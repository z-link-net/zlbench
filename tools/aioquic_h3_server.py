#!/usr/bin/env python3
"""zlbench e2e 集成测试用 HTTP/3 服务器（基于 aioquic，独立于 zl 栈实现）。

对任意请求返回:
  200 OK
  Content-Length: <n>
  body: "OK len=<request_body_bytes>"

用法:
  aioquic_h3_server.py --cert cert.pem --key key.pem --port 8444 [--host 127.0.0.1]
"""
import argparse
import asyncio
import sys

from aioquic.asyncio import QuicConnectionProtocol, serve
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, ProtocolNegotiated


class H3EchoServer(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._http = None
        self._body = {}

    def quic_event_received(self, event):
        if isinstance(event, ProtocolNegotiated):
            self._http = H3Connection(self._quic)
        elif isinstance(event, ConnectionTerminated):
            self._http = None
            return
        if self._http is None:
            return
        for h3_event in self._http.handle_event(event):
            if isinstance(h3_event, HeadersReceived):
                self._on_headers(h3_event)
            elif isinstance(h3_event, DataReceived):
                self._on_data(h3_event)

    def _on_headers(self, event):
        # 仅处理客户端发起的双向流（stream_id % 4 == 0）
        if event.stream_id % 4 != 0:
            return
        self._body[event.stream_id] = b""
        if event.stream_ended:
            self._respond(event.stream_id)

    def _on_data(self, event):
        if event.push_id is not None:
            return
        self._body[event.stream_id] = self._body.get(event.stream_id, b"") + event.data
        if event.stream_ended:
            self._respond(event.stream_id)

    def _respond(self, stream_id):
        body = self._body.pop(stream_id, b"")
        resp = b"OK len=%d" % len(body)
        self._http.send_headers(
            stream_id,
            [
                (b":status", b"200"),
                (b"content-length", str(len(resp)).encode()),
                (b"server", b"aioquic-zlbench-e2e"),
            ],
        )
        self._http.send_data(stream_id, resp, end_stream=True)


async def main(args):
    config = QuicConfiguration(
        is_client=False,
        alpn_protocols=["h3"],
        max_datagram_frame_size=65536,
    )
    config.load_cert_chain(args.cert, args.key)
    await serve(
        args.host,
        args.port,
        configuration=config,
        create_protocol=H3EchoServer,
    )
    print("H3 server ready", flush=True)
    await asyncio.Event().wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="HTTP/3 echo server for zlbench e2e")
    parser.add_argument("--cert", required=True)
    parser.add_argument("--key", required=True)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8444)
    args = parser.parse_args()
    try:
        asyncio.run(main(args))
    except KeyboardInterrupt:
        sys.exit(0)

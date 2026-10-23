# Minimal HTTP/3 (QUIC) origin used only by scripts/test_integration.sh.
# Serves a fixed 200 text/plain body on every request via aioquic.
# NOT a production server; exists solely to exercise zlbench's H3 data path.
import asyncio
import sys

from aioquic.asyncio import serve
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import HeadersReceived
from aioquic.quic.configuration import QuicConfiguration


class H3Protocol(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic)

    def h3_event_received(self, event):
        if isinstance(event, HeadersReceived):
            body = b"hello-zlbench-h3\n"
            self.http.send_headers(
                event.stream_id,
                [
                    (b":status", b"200"),
                    (b"content-type", b"text/plain"),
                    (b"content-length", str(len(body)).encode()),
                ],
                end_stream=False,
            )
            self.http.send_data(event.stream_id, body, end_stream=True)
            self.transmit()


async def _main():
    port = int(sys.argv[1])
    cert = sys.argv[2]
    key = sys.argv[3]
    cfg = QuicConfiguration(
        is_client=False,
        alpn_protocols=["h3"],
        max_datagram_frame_size=65536,
    )
    cfg.load_cert_chain(cert, key)
    await serve(
        "127.0.0.1",
        port,
        configuration=cfg,
        create_protocol=lambda *a, **kw: H3Protocol(*a, **kw),
    )
    print("H3_SERVER_READY udp %d" % port, flush=True)
    await asyncio.sleep(3600)


asyncio.run(_main())

"""After zig build: python3 tests/stream.py /path/to/river /path/to/chromium"""

import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib


class Mcp:
    def __init__(self, process):
        self.process = process
        self.sequence = 0

    def call(self, name, **args):
        self.sequence += 1
        request = dict(jsonrpc="2.0", id=self.sequence, method="tools/call",
                       params=dict(name=name, arguments=args))
        self.process.stdin.write(json.dumps(request) + "\n")
        self.process.stdin.flush()
        assert select.select([self.process.stdout], [], [], 20)[0], name
        reply = json.loads(self.process.stdout.readline())
        assert reply["id"] == self.sequence and not reply["result"]["isError"], reply
        result = reply["result"]
        if name == "screenshot":
            return base64.b64decode(result["content"][1]["data"], validate=True)
        return result["structuredContent"]


class WebSocket:
    def __init__(self, port, *, stalled=False, status=101, **overrides):
        self.socket = socket.socket()
        try:
            if stalled:
                self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8192)
            self.socket.settimeout(8)
            self.socket.connect(("127.0.0.1", port))
            self.reader = self.socket.makefile("rb")
            headers = dict(Host=f"127.0.0.1:{port}", Connection="keep-alive, Upgrade",
                           Upgrade="websocket")
            key = base64.b64encode(os.urandom(16)).decode()
            headers.update({"Sec-WebSocket-Key": key, "Sec-WebSocket-Version": "13"})
            headers.update(overrides)
            request = "GET /stream HTTP/1.1\r\n" + "".join(
                f"{name}: {value}\r\n" for name, value in headers.items()
            )
            self.socket.sendall((request + "\r\n").encode())
            reply = self.reader.readline()
            assert reply.split()[1] == str(status).encode(), reply
            response = {}
            for line in self.reader:
                if line == b"\r\n":
                    break
                name, value = line.split(b":", 1)
                response[name.lower()] = value.strip()
            if status == 101:
                expected = hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode())
                assert response[b"sec-websocket-accept"] == base64.b64encode(expected.digest())
        except BaseException:
            self.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def close(self):
        if hasattr(self, "reader"):
            self.reader.close()
        self.socket.close()

    def send(self, opcode, data=b""):
        mask = os.urandom(4)
        payload = bytes(byte ^ mask[i % 4] for i, byte in enumerate(data))
        self.socket.sendall(bytes((0x80 | opcode, 0x80 | len(data))) + mask + payload)

    def message(self):
        header, length = self.reader.read(2)
        assert header & 0xF0 == 0x80 and not length & 0x80
        if length == 126:
            length = struct.unpack("!H", self.reader.read(2))[0]
        elif length == 127:
            length = struct.unpack("!Q", self.reader.read(8))[0]
        assert length < 128 * 1024 * 1024
        data = self.reader.read(length)
        assert len(data) == length
        return header & 0x0F, data

    def frame(self):
        opcode, data = self.message()
        assert opcode == 2, opcode
        return data

    def wait_control(self, code, payload):
        while True:
            opcode, data = self.message()
            if opcode != 2:
                assert (opcode, data) == (code, payload)
                return


def png_pixels(png, size):
    assert png[:8] == b"\x89PNG\r\n\x1a\n"
    assert struct.unpack_from("!II", png, 16) == size
    data = bytearray()
    offset = 8
    while True:
        length, tag = struct.unpack_from("!I4s", png, offset)
        body = png[offset + 8:offset + 8 + length]
        checksum = struct.unpack_from("!I", png, offset + 8 + length)[0]
        assert zlib.crc32(body, zlib.crc32(tag)) == checksum
        offset += length + 12
        if tag == b"IDAT":
            data.extend(body)
        if tag == b"IEND":
            assert offset == len(png)
            break
    pixels = zlib.decompress(data)
    assert len(pixels) == (size[0] * 3 + 1) * size[1]
    return pixels


def open_page(mcp, directory, browser, content):
    page = directory / "stream.html"
    page.write_text(content)
    mcp.call("spawn_client", argv=[
        browser, "--ozone-platform=wayland", "--no-first-run",
        "--no-default-browser-check", "--disable-background-networking",
        f"--user-data-dir={directory}/profile", f"--app={page.as_uri()}",
    ])
    window = mcp.call("wait_for", window={"title_contains": "Stream ready"}, timeout_ms=15000)["windows"][0]
    mcp.call("wait_for", focused=window["id"])


def exercise(mcp, port, directory, browser):
    info = mcp.call("session_info")
    size = info["width"], info["height"]
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    connection.request("GET", "/")
    response = connection.getresponse()
    assert response.status == 200 and b"createImageBitmap" in response.read()
    connection.request("GET", "/missing")
    assert connection.getresponse().status == 404
    connection.close()

    for headers in [
        {"Sec-WebSocket-Key": "invalid"},
        {"Connection": "keep-alive"},
        {"Sec-WebSocket-Version": "12"},
        {"Origin": "http://example.org"},
    ]:
        with WebSocket(port, status=403 if "Origin" in headers else 400, **headers):
            pass

    with WebSocket(port, Host="other.example.org", Origin="https://viewer.example.org", status=403):
        pass

    open_page(mcp, directory, browser, """
        <style>body { margin: 0; background: #123456 } canvas { display: block; }</style>
        <div style="height:100vh; display:grid; place-items:start center; color:white">
            <h1>Aquarium streaming</h1>
        </div>
        <canvas></canvas>
        <script>
          const canvas = document.querySelector("canvas");
          canvas.width = window.innerWidth;
          canvas.height = window.innerHeight * 4;
          const ctx = canvas.getContext("2d");
          const image = ctx.createImageData(canvas.width, canvas.height);
          let seed = 25;
          for (let i = 0; i < image.data.length; i += 4) {
            seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
            image.data[i] = seed >>> 24;
            image.data[i+1] = seed >>> 16;
            image.data[i+2] = seed >>> 8;
            image.data[i+3] = 255;
          }
          ctx.putImageData(image, 0, 0);
          document.title = "Stream ready";
        </script>
    """)
    mcp.call("mouse_move", x=0.5, y=0.5)

    def check_crops(x):
        for width, height in [(17, 3), (9, 7), (17, 3)]:
            crop = dict(x=x, y=size[1] // 2, width=width, height=height)
            expected = (b"\0" + b"\x12\x34\x56" * width) * height
            deadline = time.monotonic() + 8
            while True:
                pixels = png_pixels(mcp.call("screenshot", region=crop), (width, height))
                if pixels == expected:
                    break
                assert time.monotonic() < deadline, pixels[:24].hex()
                time.sleep(0.1)

    check_crops(size[0] // 2)
    without_cursor = png_pixels(mcp.call("screenshot"), size)
    with WebSocket(port, Origin=f"http://127.0.0.1:{port}") as first:
        with WebSocket(port, Host="viewer.example.org", Origin="https://viewer.example.org") as second:
            assert png_pixels(first.frame(), size) == png_pixels(second.frame(), size)
            png_pixels(first.frame(), size)  # The unchanged desktop still emits full frames.
            for payload in (b"", b"aquarium", bytes(range(125))):
                second.send(9, payload)
                second.wait_control(10, payload)
            second.send(10, b"unsolicited pong")
            second.send(8, b"\x03\xe8")
            second.wait_control(8, b"\x03\xe8")
            assert not second.reader.read(1)
        check_crops(size[0] // 2 + 48)
        ocr = mcp.call("read_text")
        assert (ocr["width"], ocr["height"]) == size
        assert "aquarium" in ocr["text"].lower(), ocr["text"]

        # Compare with the MCP screenshot taken before the stream forced a software cursor.
        deadline = time.monotonic() + 8
        while True:
            before_scroll = png_pixels(first.frame(), size)
            different = sum(a != b for a, b in zip(before_scroll, without_cursor))
            if 0 < different < 5000:
                break
            assert time.monotonic() < deadline, "Missing cursor overlay"

        mcp.call("mouse_scroll", x=0.5, y=0.5, dy=24)
        deadline = time.monotonic() + 8
        while True:
            frame = first.frame()
            if len(frame) > 250_000:
                assert png_pixels(frame, size) != before_scroll
                break
            assert time.monotonic() < deadline, "Scroll did not change desktop"

        with WebSocket(port, stalled=True) as stalled:
            end = time.monotonic() + 6
            healthy_count = 0
            while time.monotonic() < end:
                assert len(first.frame()) > 250_000
                healthy_count += 1
            assert healthy_count >= 6, healthy_count
            # The stalled socket should be closed by the write deadline. Only
            # data from the TCP send buffer can remain to be drained.
            drained = 0
            while chunk := stalled.reader.read1(65536):
                drained += len(chunk)
                assert drained < 8 * 1024 * 1024, "Stalled socket stayed subscribed"

    with WebSocket(port) as invalid:
        invalid.send(10, b"unsolicited pong")
        invalid.send(8, b"\x03")  # Truncated close code.
        invalid.wait_control(8, b"\x03\xea")
    with WebSocket(port) as reconnected:
        png_pixels(reconnected.frame(), size)
        reconnected.send(1, b"not accepted")
        reconnected.wait_control(8, b"\x03\xeb")
    with WebSocket(port) as still_connected:
        png_pixels(still_connected.frame(), size)
        mcp.process.stdin.close()
        assert mcp.process.wait(timeout=10) == 0


if __name__ == "__main__":
    river, browser = sys.argv[1:]
    with socket.socket() as occupied:
        occupied.bind(("127.0.0.1", 0))
        occupied.listen()
        port = occupied.getsockname()[1]
        aquarium = [
            "zig-out/bin/aquarium", f"--river-path={river}", "--stream", f"127.0.0.1:{port}",
            "--stream-origin=https://viewer.example.org",
        ]
        failure = subprocess.run(aquarium, capture_output=True, timeout=8)
        assert failure.returncode and not failure.stdout
        assert b"cannot bind desktop stream" in failure.stderr and b"AddressInUse" in failure.stderr

    with tempfile.TemporaryDirectory() as tmp, subprocess.Popen(
        aquarium, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
    ) as process:
        try:
            exercise(Mcp(process), port, Path(tmp), browser)
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()

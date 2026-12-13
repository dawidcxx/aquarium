"""Run after zig build: python3 tests/desktop.py /path/to/river /path/to/chromium"""

import base64
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import zlib


def exercise(server, directory, browser):
    sequence = 0

    def call(name, expect_error=None, **args):
        nonlocal sequence
        sequence += 1
        request = dict(jsonrpc="2.0", id=sequence, method="tools/call",
                       params=dict(name=name, arguments=args))
        server.stdin.write(json.dumps(request) + "\n")
        server.stdin.flush()
        reply = json.loads(server.stdout.readline())
        assert reply["id"] == sequence and "result" in reply, reply
        result = reply["result"]
        if expect_error:
            assert result["isError"] and expect_error in result["content"][0]["text"], result
            return
        assert not result["isError"], result
        if name == "screenshot":
            return base64.b64decode(result["content"][1]["data"], validate=True)
        return result["structuredContent"]

    # Larger than a typical pipe: the actor must keep dispatching while reading.
    text = "Aquarium 🌊\n" * 10000
    call("clipboard_write", text=text)
    assert call("clipboard_read")["text"] == text
    call("paste_text", text="wrong window", if_focused="w999", expect_error="FocusChanged")
    assert call("clipboard_read")["text"] == text

    page = directory / "test.html"
    page.write_text("""
        <title>Clipboard test</title>
        <body style="background:#123456">
        <input autofocus oninput="document.title='Input: '+this.value">
        <button onclick="document.title='Action complete'">Accept note</button>
    """)
    call("spawn_client", argv=[
        browser, "--ozone-platform=wayland", "--force-renderer-accessibility",
        "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
        f"--user-data-dir={directory}/profile", f"--app={page.as_uri()}",
    ])
    window = call("wait_for", window={"title_contains": "Clipboard test"}, timeout_ms=15000)["windows"][0]
    call("wait_for", focused=window["id"])
    deadline = time.monotonic() + 10
    while True:
        nodes = call("accessibility_tree", max_nodes=512)["nodes"]
        button = next((n for n in nodes if n["role"] == "button" and n["name"] == "Accept note"), None)
        if button and button["actions"]:
            break
        assert time.monotonic() < deadline, "No accessible button"
        time.sleep(0.1)
    call("paste_text", text="café 🌊", if_focused=window["id"])
    call("wait_for", window={"title_contains": "Input: café 🌊"})
    assert "press" in button["actions"]
    call("accessibility_action", id=button["id"], action="press")
    call("wait_for", window={"title_contains": "Action complete"})

    # An odd-sized crop in the solid part of the page checks RGB order and stride.
    info = call("read_text")
    png = call("screenshot", region=dict(x=info["width"] // 2, y=info["height"] // 2, width=17, height=3))
    assert png.startswith(b"\x89PNG\r\n\x1a\n")
    assert png[16:24] == b"\0\0\0\x11\0\0\0\x03"
    start = png.index(b"IDAT")
    length = int.from_bytes(png[start - 4:start], "big")
    pixels = zlib.decompress(png[start + 4:start + 4 + length])
    assert pixels == (b"\0" + b"\x12\x34\x56" * 17) * 3


if __name__ == "__main__":
    river, browser = sys.argv[1:]
    with tempfile.TemporaryDirectory() as tmp, subprocess.Popen(
        ["zig-out/bin/aquarium", f"--river-path={river}"],
        text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
    ) as server:
        try:
            exercise(server, Path(tmp), browser)
            server.stdin.close()
            assert server.wait(timeout=10) == 0
        finally:
            if server.poll() is None:
                server.terminate()

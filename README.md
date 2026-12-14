![A river flowing into an aquarium where little agents explore a desktop](assets/aquarium-banner.svg)

# Aquarium

Aquarium is a headless Wayland compositor built around [River](https://codeberg.org/river/river). The goal is to give an LLM its own desktop where it can use ordinary Linux applications without taking over yours.

The [MCP interface](docs/mcp.md) describes how agents inspect the screen, use applications and check their work.

For example, you could ask a model to open a spreadsheet, make a chart and paste it into a document, all through the same menus and dialogs you'd use yourself.

## What works today

Aquarium starts River with one virtual display and speaks MCP over stdio. The
tools cover the whole observe/act/verify loop:

- **Session and programs:** `session_info`, `spawn_client`, `list_programs`, `program_tail`
- **Windows:** `list_windows`, `focus_window`, `close_window`, `wait_for`
- **Pointer and keyboard:** `mouse_move`, `mouse_click`, `mouse_scroll`,
  `mouse_drag`, `press_key`, `type_text`
- **Clipboard:** `clipboard_read`, `clipboard_write`, `paste_text`
- **Accessibility:** `accessibility_tree`, `accessibility_action`
- **Screen reading:** `screenshot` (PNG), `read_text`, `find_text`,
  `describe_desktop`

`read_text` and `find_text` return normalized centers for the labels they
recognize, so a text-only model can click what it reads. `describe_desktop`
adds UI labels such as `button`, `input` and `menu` using the same on-device
models as the original demo. See [docs/mcp.md](docs/mcp.md) for the interface
and an example workflow.

## Install on NixOS

Keep your existing `nixpkgs` input and add Aquarium's overlay in `flake.nix`:

```nix
{
  # ... your existing inputs ...
  inputs.aquarium.url = "github:dawidcxx/aquarium";
  inputs.aquarium.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, aquarium, ... }: {
    nixosConfigurations.yourhostname = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        ./configuration.nix
        { nixpkgs.overlays = [ aquarium.overlays.default ]; }
      ];
    };
  };
}
```

Then add `pkgs.aquarium` in `configuration.nix`:

```nix
{ pkgs, ... }: {
  environment.systemPackages = [ pkgs.aquarium ];
}
```

After rebuilding, run `aquarium` or use it as your MCP server command.
The overlay uses River from your `nixpkgs` and includes it with Aquarium.
You don't need to install River separately.

To try Aquarium without installing, run `nix run github:dawidcxx/aquarium`.

## Vision acceleration

`AQUARIUM_OCR_BACKEND=gpu` (default) requests Vulkan for text and UI
detection, with CPU fallback when Vulkan is unavailable. Word recognition
stays on the CPU. Set `AQUARIUM_OCR_BACKEND=cpu` to run all inference on
the CPU. Detected text and bounds can vary slightly between backends.

The first OCR request loads the text models. The first `describe_desktop`
also loads the UI detector. Each model stays loaded until the session ends.

## Watch the desktop

```sh
aquarium --stream 127.0.0.1:8080
aquarium --stream='[::1]:8080' --stream-fps=15
```

Open `http://127.0.0.1:8080/` (or `http://[::1]:8080/`) in a browser. MCP
continues over stdio. The viewer is read-only and shows the cursor. The
optional `--stream-fps` caps frame production at 1–60 FPS (default 15).
Capture runs only while at least one viewer is connected.

`GET /stream` upgrades to a WebSocket. Each binary message is a complete PNG;
clients can read its dimensions from the PNG and skip frames independently.
The server sends full frames even when the desktop is unchanged. Viewers share
one capture and encoder, and a slow viewer skips frames or disconnects.
MCP screenshots do not request a cursor overlay. They can still show a
software cursor that River has already drawn into the output, including when
the stream asks River to draw the cursor.

Anyone who can reach the listener can view the desktop; there is no
authentication or TLS. Bind to loopback for local viewing. Browser WebSocket
requests must have an `Origin` matching the HTTP host and port; use an IP
literal or `localhost` in the viewer URL. Clients that omit `Origin` are
accepted so command-line and other non-browser clients can connect.

For an HTTPS reverse proxy or tunnel on port 443, pass
`--stream-origin=https://viewer.example.org` (no trailing slash). Preserve
`Host` and `Origin` when proxying WebSocket upgrades. This option permits the
named browser origin; configure access control on the proxy or tunnel.

### Measured performance

ReleaseFast at 1280×720 on a Ryzen 7 8845HS / Radeon 780M, using River
0.5.2 and Chromium. The stream was capped at 15 FPS. The desktop showed a
page of text and gradient charts, either stationary or scrolling at about
180 CSS pixels/s. An MCP client requested full screenshots about every
300 ms in each run.

| Desktop | Viewers | FPS per viewer | Capture (ms) | Encode (ms) | Aquarium CPU | Total PNG payload (Mb/s) | MCP screenshot (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Idle | 0 | — | — | — | 5.1% | 0 | 17.8 |
| Idle | 1 | 14.92 | 1.8 | 14.4 | 27.3% | 21.3 | 18.6 |
| Idle | 2 | 14.98 | 1.9 | 14.8 | 27.8% | 42.8 | 19.7 |
| Scrolling | 0 | — | — | — | 4.8% | 0 | 24.2 |
| Scrolling | 1 | 14.99 | 9.5 | 13.5 | 26.3% | 21.3 | 24.3 |
| Scrolling | 2 | 15.00 | 10.0 | 13.5 | 26.8% | 46.8 | 24.2 |

Times are medians, and CPU is a percentage of one logical core for the
Aquarium process. With two viewers, Aquarium encoded 15 frames/s in total;
its RSS stayed between 33.7 and 34.4 MiB during the 25-second scrolling run.
There were no stream captures before the first viewer or after the last
viewer disconnected.

## Build from source

With Nix, run `nix develop` in the repository root, then `zig build` and
`zig build test`. If you use direnv, run `direnv allow` once to load the
shell automatically.

You'll need Linux, Zig 0.17.1, pkg-config, development files for Wayland,
libxkbcommon, libsystemd and ncnn. At runtime, Aquarium needs River with
`river-window-management-v1`. We test against **River 0.5.2**, the version
in Aquarium's `flake.lock`.

For accessibility, install `dbus-daemon` and `at-spi2-core`. If your distro
puts `at-spi2-registryd` outside the usual locations, set
`AQUARIUM_AT_SPI_REGISTRY` to its absolute path.

```sh
zig build
./zig-out/bin/aquarium
```

Aquarium looks for `river` on your `PATH`. If you're running a local build, pass `--river-path=/path/to/river`.

## Try it

Run `aquarium` and paste this line into the running process:

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"session_info"}}
```

If you have `foot` installed, you can launch it from MCP:

```json
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"spawn_client","arguments":{"argv":["foot"]}}}
```

`spawn_client` returns `pid` and `launch_id` as soon as the process starts. It accepts `cwd`, `env` and `backend:"xwayland"` for X11 clients. `list_programs` keeps every launch for the session, including failures. Use `program_tail` with the launch ID to read recent stdout or stderr. Press Ctrl+D in Aquarium's terminal to end the session and stop the clients it launched.

To move the pointer to the center of the virtual display:

```json
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"mouse_move","arguments":{"x":0.5,"y":0.5}}}
```

The reply acknowledges that input was queued, rather than waiting for an application to process it.

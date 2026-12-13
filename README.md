![A river flowing into an aquarium where little agents explore a desktop](assets/aquarium-banner.svg)

# Aquarium

Aquarium is a headless Wayland compositor built around [River](https://codeberg.org/river/river). The goal is to give an LLM its own desktop where it can use ordinary Linux applications without taking over yours.

The [MCP interface](docs/mcp.md) describes how agents inspect the screen, use applications and check their work.

For example, you could ask a model to open a spreadsheet, make a chart and paste it into a document, all through the same menus and dialogs you'd use yourself.

## What works today

Aquarium starts River with one virtual display and speaks MCP over stdio. The
tools cover the whole observe/act/verify loop:

- **Session:** `session_info`, `spawn_client`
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

## Try it

You'll need Linux, Zig 0.17.1, pkg-config, development files for Wayland,
libxkbcommon, libsystemd and ncnn, and River with `river-window-management-v1`.
Aquarium captures pixels directly over Wayland.

For accessibility, install `dbus-daemon` and `at-spi2-core`. If your distro
puts `at-spi2-registryd` outside the usual locations, set
`AQUARIUM_AT_SPI_REGISTRY` to its absolute path.

```sh
zig build
./zig-out/bin/aquarium
```

Aquarium looks for `river` on your `PATH`. If you're running a local build, pass `--river-path=/path/to/river`.

To try it by hand, paste this line into the running process:

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"session_info"}}
```

If you have `foot` installed, you can launch it from MCP:

```json
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"spawn_client","arguments":{"argv":["foot"]}}}
```

`spawn_client` returns the process ID as soon as the process starts. Press Ctrl+D in Aquarium's terminal to end the session and stop the clients it launched.

To move the pointer to the center of the virtual display:

```json
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"mouse_move","arguments":{"x":0.5,"y":0.5}}}
```

The reply acknowledges that input was queued, rather than waiting for an application to process it.

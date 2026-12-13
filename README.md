![A river flowing into an aquarium where little agents explore a desktop](assets/aquarium-banner.svg)

# Aquarium

Aquarium is a headless Wayland compositor built around [River](https://codeberg.org/river/river). The goal is to give an LLM its own desktop where it can use ordinary Linux applications without taking over yours.

For example, you could ask a model to open a spreadsheet, make a chart and paste it into a document, all through the same menus and dialogs you'd use yourself.

## What works today

Aquarium starts River with one virtual display and exposes an MCP server over stdio. The only tool so far is `session_info`. It returns the Wayland display name and runtime directory you need to launch applications in the session.

The model can't interact with windows yet. We also plan to integrate a vision model that labels what's on screen so the LLM can identify things like buttons and text fields.

## Try it

You'll need Linux, Zig 0.17.1, the Wayland client development files and a version of River that supports `river-window-management-v1`.

```sh
zig build
./zig-out/bin/aquarium
```

Aquarium looks for `river` on your `PATH`. If you're running a local build, pass `--river-path=/path/to/river`.

To try it by hand, paste this line into the running process:

```json
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"session_info"}}
```

In another terminal, replace the example path with `xdg_runtime_dir` from the reply to launch a Wayland app such as `foot`:

```sh
XDG_RUNTIME_DIR=/run/user/1000/aqua-example WAYLAND_DISPLAY=wayland-1 foot
```

The app opens on the virtual display. Press Ctrl+D in Aquarium's terminal to close stdin and end the session.

![A river flowing into an aquarium where little agents explore a desktop](assets/aquarium-banner.svg)

# Aquarium

Aquarium is a headless Wayland compositor built around [River](https://codeberg.org/river/river). The goal is to give an LLM its own desktop where it can use ordinary Linux applications without taking over yours.

The [MCP interface proposal](docs/mcp.md) describes how agents will inspect the screen, use applications and check their work.

For example, you could ask a model to open a spreadsheet, make a chart and paste it into a document, all through the same menus and dialogs you'd use yourself.

## What works today

Aquarium starts River with one virtual display and exposes an MCP server over stdio. Use `session_info` to get the display name and runtime directory, or `spawn_client` to launch a process in the session.

`mouse_move` moves the pointer using normalized coordinates from 0 to 1, with the origin at the top-left. Window management, clicking and keyboard input are still to come. We also plan to integrate a vision model that labels what's on screen so the LLM can identify things like buttons and text fields.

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

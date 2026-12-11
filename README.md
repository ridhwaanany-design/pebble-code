<p align="center"><img src="docs/icon.png" width="128" alt="Pebble Code icon"></p>

<h1 align="center">Pebble Code</h1>

<p align="center">A Mac app for making Pebble watchfaces.</p>

<p align="center"><a href="https://ridhwaanany-design.github.io/pebble-code/">Website</a></p>

<p align="center"><img src="docs/screenshot.png" alt="Pebble Code editing an analog watchface, running on a round Pebble beside the code, with live CPU, heap and energy stats"></p>

Pebble Code is a Mac app for making Pebble watchfaces. You write your code on the left, and the watch runs on the right and updates as you type. It also has a debugger, the SDK docs, and shows how much memory and battery your watchface uses.

## Set it up with your own agent

Point Claude Code, Codex or any coding agent at [AGENTS.md](AGENTS.md):

> Read https://github.com/ridhwaanany-design/pebble-code/blob/main/AGENTS.md and set up Pebble Code for me.

It installs everything, gets a watchface running in the IDE, and then changes the IDE however you ask: themes, shortcuts, layout.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/ridhwaanany-design/pebble-code/main/install.sh | bash
```

This puts Pebble Code in /Applications and installs the Pebble SDK if you don't have it (it uses Homebrew for that). macOS 15 or later.

## What's in it

- **Editor**: Vim key bindings (counts, operators, text objects, visual mode, `.`, `:s`), and live errors from clangd for C. Typing stays instant in large files.
- **Autocomplete that explains**: every Pebble SDK function with its full signature and return type, and a panel beside the list with its description, what each parameter means, the return value and any warnings from the docs. After you type `(` a hint shows the signature with the argument you're on highlighted, and follows you through nested calls. JavaScript gets completion for the Pebble and Alloy APIs.
- **Hover for definitions**: rest the pointer on any SDK type or function to see its declaration from the SDK headers (a struct's fields, an enum's values) and what the docs say about it.
- **Themes**: Xcode's own look by default, plus Midnight, Paper, Retro, Phosphor (green CRT), Amber, Turbo (blue DOS) and Classic Mac. Pick one in Settings or Editor ▸ Theme; the whole window changes with it.
- **Images**: PNG, JPEG, GIF (animated), WebP, HEIC, TIFF, BMP, ICO, SVG and PDF open in the editor, pixel-sharp when zoomed, with transparency shown as a checkerboard.
- **Live watch**: the emulator's screen sits beside your code and updates as you type. Click the side buttons, or use the arrow keys, to press Back, Up, Select and Down. Choose Full Screen from the preview's ⋯ menu (⌥⌘F) to see the watch large, pixel for pixel.
- **Debugger**: click a line number to set a breakpoint. Step over, into and out, browse the call stack, expand structs, add watch expressions, and hover a variable to see its value.
- **Live stats**: heap use read from the running app, CPU time sampled from the emulator, redraws per minute, an energy‑impact rating, the functions using the most CPU, and app size against the platform's limits.
- **Documentation**: the whole Pebble SDK reference and guides with search, available offline. ⌥‑click any SDK function in the editor for Quick Help.
- **C and JavaScript**: C watchfaces, C with PebbleKit JS on the phone, and Alloy watchfaces in JavaScript. Output from each appears in the console with a label.

<p align="center"><img src="docs/debugger.png" alt="Paused at a breakpoint in the tick handler, with the call stack and the time struct's fields expanded"></p>
<p align="center"><img src="docs/documentation.png" alt="The offline SDK documentation"></p>

## Build from source

- macOS 15 or later, Apple silicon or Intel
- Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- The Pebble SDK:

  ```sh
  brew install node libpng uv
  uv tool install pebble-tool --python 3.13
  pebble sdk install latest
  ```

## Build

```sh
git clone https://github.com/ridhwaanany-design/pebble-code.git
cd pebble-code
make run        # or: make install  (copies the app to /Applications)
```

`make project` only generates `PebbleCode.xcodeproj` if you'd rather work in Xcode.

## Keyboard

| | |
|---|---|
| Run on the emulator | ⌘R |
| Build | ⌘B |
| Stop and shut down the emulator | ⌘. |
| Live preview on/off | ⌥⌘L |
| Full-screen watch preview | ⌥⌘F |
| Toggle breakpoint on the current line | ⌘\ |
| Breakpoints on/off | ⌘Y |
| Continue / Pause | ⌃⌘Y |
| Step over / into / out | F6 / F7 / F8 |
| Relaunch the app to debug `init` | ⇧⌘R |
| Completions | ⌃Space or Esc (when Vim is off) |
| Jump to definition | ⌃⌘J or ⌘‑click |
| Quick Help | ⌥‑click or ⌃⌘/ |
| Documentation | ⇧⌘0 |
| Watch buttons | ⌃⌥ + arrow keys |
| Navigator / Debug area / Watch & stats | ⌘0 / ⇧⌘Y / ⌥⌘↩ |

## How it works

Pebble Code drives the official `pebble` tool and talks directly to what it starts:

- The emulator runs with VNC. A small VNC client draws the watch screen and sends button presses as key events.
- The debugger is the SDK's `arm-none-eabi-gdb`, controlled through GDB/MI and attached to QEMU's gdbstub. The app's symbols are loaded at the firmware's load address, the same way `pebble gdb` does it.
- Stats come from QEMU's monitor. The app's heap is read from its `Heap` struct in RAM, and CPU use comes from sampling the running thread and the program counter about 40 times a second.
- Autocomplete is clangd, using the `compile_commands.json` from `pebble compile-commands`.

The emulator's CPU runs faster than the real chip, so CPU percentages are best compared between builds of your own watchface, not read as exact figures for real hardware. Breakpoints work in C. Alloy JavaScript runs in its own engine, so use `console.log` there.

## License

MIT

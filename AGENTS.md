# Pebble Code: setup and customization guide for AI agents

You're reading this because someone pointed you here. They want Pebble Code, a native Mac IDE for
Pebble watchfaces, installed and working on their Mac, and then shaped to their taste.

Do sections 1 to 4 in order without asking for anything you can check yourself. Report briefly
as you go. When a watchface is running in the IDE, tell the person and ask what they'd like to change.
Section 5 maps the code so you can make those changes.

Repository: https://github.com/ridhwaanany-design/pebble-code

## Ground rules

- **Mac only.** It needs macOS 15 or later. Stop and say so on anything else.
- **Ask before you install Homebrew.** Its installer asks for the person's password. Everything else
  installs without `sudo`.
- **Never take a screenshot of the whole screen.** It can capture the person's mail, messages or
  passwords. To look at Pebble Code, use its own `snapshot` command (section 5.4). It renders only
  the IDE's window and needs no screen-recording permission.
- **Their watchface code is theirs.** Don't rewrite files in their projects unless they ask. Make
  practice changes in a copy.
- **Customizing means building from source.** Keep their changes on a git branch in their clone, so
  that updating later is a merge, not a loss.

## 1. Check the machine

```sh
sw_vers -productVersion        # 15 or later
uname -m                       # arm64 or x86_64, both fine
command -v brew                # Homebrew, needed for the SDK
xcodebuild -version            # Xcode 26+, needed only to build Pebble Code from source
```

If Xcode is missing and the person wants to customize the IDE, they need Xcode from the App Store.
It's large, so tell them early. Without Xcode, install the ready-built app (3A) now, and build from
source once Xcode is installed.

## 2. Install the Pebble SDK

```sh
brew install node libpng uv
uv tool install pebble-tool --python 3.13
pebble sdk install latest
pebble sdk list                # one SDK marked "(active)"
```

`pebble` installs into `~/.local/bin`. If the shell can't find it, use `~/.local/bin/pebble`.
`pebble sdk install` may ask a question on first run (analytics). Answer it from the terminal, or
pass the person's answer through.

## 3. Install Pebble Code

### 3A. Ready-built (no Xcode needed)

```sh
curl -fsSL https://raw.githubusercontent.com/ridhwaanany-design/pebble-code/main/install.sh | bash
```

### 3B. From source (to customize it)

```sh
brew install xcodegen
git clone https://github.com/ridhwaanany-design/pebble-code.git ~/pebble-code
cd ~/pebble-code
git checkout -b my-ide         # their customizations live here
make install                   # builds Release and copies it to /Applications
```

`make run` builds and opens the app without installing it. `make project` only generates
`PebbleCode.xcodeproj` for working in Xcode.

## 4. Get a watchface running

```sh
mkdir -p ~/Pebble
cp -R ~/pebble-code/examples/hello ~/Pebble/hello      # or download examples/hello from the repo
open -a "Pebble Code" ~/Pebble/hello
```

Opening a project starts everything with live preview on:
- clangd for completion,
- a build,
- the emulator (Pebble Time 2 by default),
- the watch in the right-hand pane.

The first emulator start takes 10 to 30 seconds. Then the watch shows the time and the date.

To check it worked without looking at the screen:

```sh
cd ~/Pebble/hello && pebble build                       # should end "'build' finished successfully"
pebble screenshot --emulator emery /tmp/hello.png       # what the emulated watch shows
```

Then tell the person it's running, and that the watch updates as they type. They can try changing
`GColorChromeYellow` in `src/c/hello.c` to another colour.

## 5. Customizing the IDE

It's Swift: SwiftUI for the window, AppKit for the editor and text. There are no third-party
dependencies. `project.yml` is the XcodeGen spec.

### 5.1 Where things are

| Area | Files |
| --- | --- |
| App, menus, keyboard shortcuts, windows | `Sources/App/PebbleCodeApp.swift` |
| Test/automation hooks (`pcctl` commands) | `Sources/App/Automation.swift` |
| **Themes**: the list of themes | `Sources/Editor/ThemeLibrary.swift` |
| Editor colours of each theme | `Sources/Editor/Theme.swift` (`EditorTheme`) |
| Window colours for themed (non-Xcode) looks | `IDEPalette` in `ThemeLibrary.swift`, applied by `Sources/Views/IDEPalette.swift` |
| The code editor (typing, selection, gutter clicks) | `Sources/Editor/CodeTextView.swift` |
| Syntax colouring | `Sources/Editor/SyntaxHighlighter.swift` |
| Autocomplete list and its doc panel | `Sources/Editor/CompletionController.swift` |
| Parameter hints while typing a call | `Sources/Editor/SignatureHelpController.swift` |
| Hover card for SDK symbols | `Sources/Editor/HoverController.swift` |
| Typing and deleting effects | `Sources/Editor/TypingEffects.swift` |
| Vim key bindings | `Sources/Editor/Vim/VimEngine.swift` |
| Line numbers, breakpoints | `Sources/Editor/GutterView.swift` |
| Window layout, toolbar, activity viewer | `Sources/Views/MainWindow.swift`, `SplitViews.swift` |
| File navigator / editor area / console | `Sources/Views/NavigatorView.swift`, `EditorArea.swift`, `DebugArea.swift` |
| Watch preview and its buttons | `Sources/Views/InspectorPane.swift` |
| Live stats (CPU, heap, energy) | `Sources/Views/StatsPanel.swift`, `Sources/Emulator/EmulatorStats.swift` |
| Image viewer | `Sources/Views/ImageViewer.swift` |
| Settings window | `Sources/Views/SettingsView.swift` |
| Projects, build, run, diagnostics | `Sources/Model/Workspace.swift` |
| New-project templates | `Sources/Model/ProjectTemplates.swift` |
| clangd, debugger, emulator screen | `Sources/LSP/`, `Sources/Debugger/`, `Sources/Emulator/VNCClient.swift` |
| Finding the `pebble` tool and SDK | `Sources/Services/Toolchain.swift` |
| Offline SDK docs | `Sources/Docs/` |
| App icon | `tools/icon/make_icon.swift` (run `swift tools/icon/make_icon.swift`; palettes at the top) |

### 5.2 Common requests

- **A new theme.** Add colours as a new `static let` in `EditorTheme` (Theme.swift). Then add one
  `IDETheme` entry to `ThemeLibrary.all` with:
  - a family (Xcode, Modern, or Retro & Vintage),
  - a window palette, or `nil` to keep the native macOS look,
  - a font (`.system`, `.monaco`, `.terminal`),
  - optionally `glow`/`scanlines` in the editor theme.

  It then appears in Settings ▸ Editor and Editor ▸ Theme.
- **Default theme.** `ThemeLibrary.defaultID`.
- **Shortcuts and menus.** The `PebbleCodeCommands` struct in `PebbleCodeApp.swift`.
- **Editor font or size.** `IDETheme.Font` in `ThemeLibrary.swift`. The size lives in Settings.
- **Turn off the typing effects.** `TypingEffects.swift`; the entry points are `willChange` and `didChange`.
- **Change the watch case or buttons.** `WatchCanvas.watchBody` in `InspectorPane.swift`.

### 5.3 The build-and-check loop

```sh
cd ~/pebble-code
make install                                  # or: make run
Tests/vim/run_tests.sh                        # whole suite: Vim vs real Vim, completion, clangd, perf
Tests/vim/run_tests.sh CompletionBehaviourTests   # one class
```

Keep all tests passing. `TypingPerformanceTests` guards typing speed: under 10 ms per keystroke in a
3,000-line file, in Release. Rebuild and reopen the app after each change so the person sees it.

### 5.4 Driving the IDE from a script

Start a copy that listens for commands:

```sh
PEBBLECODE_AUTOMATION=1 "/Applications/Pebble Code.app/Contents/MacOS/Pebble Code" &
tools/pcctl "open|$HOME/Pebble/hello"
tools/pcctl "snapshot|/tmp/ide.png"           # PNG of the IDE window only; look at this to check your work
```

| Command | Does |
| --- | --- |
| `open\|<folder>` / `openfile\|<file>` / `close` | projects and files |
| `run` / `build` / `stop` | build and run on the emulator |
| `button\|up` (`down`, `select`, `back`) | press a watch button |
| `theme\|<id>` | switch theme (`system`, `dark`, `light`, `midnight`, `paper`, `retro`, `phosphor`, `amber`, `turbo`, `classic`) |
| `goto\|<file>:<line>` | jump to a line |
| `keys\|<keys>` | type keys into the editor; `<Esc>` `<CR>` `<BS>` `<Tab>` `<C-x>` |
| `type\|<text>` | insert text at the cursor |
| `complete` / `hover\|<line>:<col>` | open completion, or the hover card |
| `breakpoint\|<file>:<line>`, `continue`, `stepover`, `stepinto`, `stepout` | debugger |
| `panel\|debug-on` (`debug-off`, `inspector-on`, `nav-off`, …) | show or hide panes |
| `snapshot\|<png path>` | render the window to a PNG |
| `time\|<command>` | run a command and append its time in ms to `$TMPDIR/pebblecode-timing.txt` |

Other environment variables:
- `PEBBLECODE_NO_RESTORE=1`: don't reopen the last project.
- `PEBBLECODE_NO_AUTORUN=1`: don't start the emulator.
- `PEBBLECODE_AUTOMATION_CHANNEL=<name>`: a private command channel. Set the same variable for `pcctl`.

## 6. Keeping up to date

```sh
cd ~/pebble-code
git fetch origin && git merge origin/main     # their branch keeps its changes
make install
```

## Style notes for changes

- It should look like a Mac app made by Apple: system fonts, native controls, quiet colour, no clutter.
- It should feel instant:
  - no work on the main thread that grows with file size on every keystroke,
  - no blocking calls when opening files or projects,
  - no animation that holds the app up.
- Write UI text in plain, short English.

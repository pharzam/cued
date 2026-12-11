# cue-mac

Menu-bar helper for macOS. Select text, hold **Option**, and a small floating tooltip explains and
translates it (Persian and Turkish). It asks `cued` on `http://127.0.0.1:47321`.

## Build and run

```sh
cd cue-mac
./build.sh test      # headless self-tests of the logic
./build.sh           # builds cue-mac.app here
open cue-mac.app     # always start it with `open`, not from a terminal
```

`./build.sh install` also copies the app to `~/Applications`. Use this for the Services menu (below).

`cued` must be running (`cd cued && cargo run --release`). It reads `~/.config/cue/config.json`.
The default provider is `default`, a `split` provider (see `cued/src/config.rs`):

| Part | Provider | Model |
| --- | --- | --- |
| short English definition | `devin_flash` | `swe-2-flash-medium` |
| "More detail" button | `devin_haiku` | `claude-haiku-5-5-low` |
| Persian and Turkish translation of the description | `devin_gemini` | `gemini-3-7-flash-low` |

The first lookup returns only the English description. A translation is requested only when you click
**FA** or **TR**, and it translates the description you see (short or detailed). Pick a single provider in the tooltip menu
to use one model for everything. `fast_cloud` (Gemini API) needs `GEMINI_API_KEY` in the shell that starts `cued`.

## Accessibility permission (required)

cue-mac needs it to read the selected text and to press Cmd+C in the fallback path.

1. Start the app. macOS asks for permission, or use the menu-bar icon → "Accessibility: NOT allowed".
2. System Settings → Privacy & Security → Accessibility → turn **cue-mac** on.
3. Quit and start cue-mac again.

The menu shows "Accessibility: allowed ✓" when it works.

Two traps:
- **Rebuilding resets the permission.** The default signature is ad-hoc, and macOS ties the grant to
  it. After each rebuild, remove cue-mac from the list and add it again. For a stable grant, create a
  code-signing certificate in Keychain Access and build with `CODESIGN_IDENTITY="My Cert" ./build.sh`.
- **Start with `open`.** If you start the binary from a terminal, macOS gives the permission to the
  terminal app instead.

## Use

| Trigger | What it does |
| --- | --- |
| `⌥` + drag over text | Look up the selection when you release the mouse |
| `⌥` + double-click a word | Look up that word |
| `⌥⇧Space` | Look up the current selection (fallback) |
| Services → **Look Up with cue** | Look up the selected text (fallback) |

Normal clicks and drags are never touched. The menu-bar icon has a switch for the `⌥` mouse trigger.

The tooltip does not take focus from your app. Close it with `×`, a click outside, or `Esc`.
`Esc` is only seen if Accessibility is allowed, and the app below still receives the key too.
Click a term chip to explain it in the same panel. `Back` goes up one level. `FA` / `TR` translate the description on demand (click again to hide), and Copy copies the translation. **More detail** asks for a longer English explanation. The provider menu switches provider and retries.

### Services menu

macOS lists Services only for apps in `/Applications` or `~/Applications`:

```sh
./build.sh install
/System/Library/CoreServices/pbs -update
```

Then check System Settings → Keyboard → Keyboard Shortcuts → Services → Text → "Look Up with cue".

## How capture works

1. Accessibility: `AXSelectedText`, plus the paragraph around it from `AXValue` (cut near 500 characters
   each side, at a sentence edge) as `local_window`.
2. If that is empty (some Electron, canvas and web views): press Cmd+C, read the clipboard, and put
   the old clipboard back.
3. Selections that are empty or longer than 1000 characters are ignored.

## Debug

`open -n cue-mac.app --args --lookup TERM [--window TEXT] [--at X,Y]` shows the tooltip with no mouse.

## Apple's on-device model (`apple_local`)

`cue-apple/` is a small command that runs a prompt through Apple's on-device model
(macOS 26+, Apple Intelligence on). `cued` runs it like any other CLI provider.

```sh
cd cue-apple && ./build.sh install     # copies to ~/.local/bin/cue-apple
```

Then pick **apple_local** in the menu-bar **Default model** submenu. It is fast (1-2.5 s), free and
offline. Quality is lower than the `devin` models, and **Persian is not a supported language** for it:
use it for English and Turkish, and Gemini for Persian.

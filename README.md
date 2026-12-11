# cue

A context tooltip for macOS. Select text in any app, hold **Option**, and a small floating panel
explains it in plain English. One click translates the explanation into Persian or Turkish.
It does not take focus from the app you are in, and it does not touch your chat sessions.

```
 cue-mac  ──HTTP──▶  cued  ──▶  a model (CLI, OpenAI-compatible server, or Gemini)
 (Swift, menu bar)   (Rust, 127.0.0.1:47321)
```

| Folder | What it is |
| --- | --- |
| [`cued/`](cued) | Rust broker. Builds the prompts, calls a model, returns clean JSON. |
| [`cue-mac/`](cue-mac) | Swift menu-bar app: triggers, text capture, the floating tooltip. See its [README](cue-mac/README.md). |
| [`cue-apple/`](cue-apple) | Small Swift command that runs Apple's on-device model, used as a `cued` provider. |

## Use it

1. Start `cued`: `cd cued && cargo run --release`
2. Build and open the app: `cd cue-mac && ./build.sh install && open ~/Applications/cue-mac.app`
3. Allow **Accessibility** for cue-mac (System Settings → Privacy & Security). Details in the [cue-mac README](cue-mac/README.md).
4. In any app: hold `⌥` and drag over text, or `⌥` and double-click a word, or press `⌥⇧Space`.

In the panel: **More detail** asks for a longer explanation, **FA** / **TR** translate the description
you see, a term chip explains that term in place (**Back** goes up), and the provider menu switches the model.

## `cued`

Listens on `127.0.0.1:47321` only. It refuses to start on any other address, and it rejects requests
that carry an `Origin` header or a non-loopback `Host`, so a web page cannot use it.

| Endpoint | Purpose |
| --- | --- |
| `GET /health` | Liveness. |
| `GET /config` | The active config. It holds env var **names**, never keys. |
| `POST /config/provider` | `{"provider": "name", "persist": false}` switches the active provider. `persist: true` also saves it. |
| `POST /explain` | `{target_term, local_window, source_app, provider_override?, detail?}` → `{provider_used, definition, follow_up_terms}`. `detail: true` gives a longer definition. |
| `POST /translate` | `{text, lang: "fa" \| "tr", target_term?, provider_override?}` → `{provider_used, lang, translation}`. |

Replies are plain JSON. `cued` takes the first JSON object of the right shape from the model output,
even if it has logs or code fences around it. `follow_up_terms` has at most 3 items and never repeats the selected term.
Technical terms, code identifiers, acronyms and file names stay in English in translations.

### Providers

Config file: `~/.config/cue/config.json` (created on first run, or set `CUE_CONFIG`).
A provider has a `type`:

| `type` | What it runs |
| --- | --- |
| `cli` | A command. The prompt goes to stdin. A timeout kills the process. Example: `devin -p --model … --permission-mode normal`. |
| `openai_compat` | `POST {base_url}/chat/completions` (local `mlx_lm.server`, Ollama, or any compatible API). |
| `gemini` | Gemini `generateContent`. The key is read from the env var named in `api_key_env`. |
| `split` | Uses other providers per job: `definition`, `detail` and `translation`. The default config uses a fast model for the short description, a stronger one for detail, and Gemini for translation. |

`cli` providers should run read-only. The default `devin` entries use `--permission-mode normal`.
The default config also has `apple_local` (see `cue-apple/`), `fast_cloud` (Gemini API, needs `GEMINI_API_KEY`) and `local_or_openai`.

## Privacy

The selected text and about one paragraph around it go to whichever provider is active. With `apple_local`
or a local server, nothing leaves the Mac. With the others, it goes to that provider's service.
cue-mac's log (`~/.config/cue/cue-mac.log`) holds app ids and text lengths, never the text.

## Requirements and status

- macOS 13 or later. `cue-apple` needs macOS 26 or later with Apple Intelligence on.
- Rust (stable) for `cued`, and the Swift toolchain (`swiftc`) for the apps.
- Tests: `cd cued && cargo test`, `cd cue-mac && ./build.sh test`.
- Early software, used by one person so far. Tested in Alacritty and Chrome. The Services menu item and some
  close gestures (`Esc`, click outside) are not confirmed on a real machine yet.

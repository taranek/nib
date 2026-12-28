# Nib

A local-first writing assistant for macOS. Nib lives in the menu bar, watches
the text field you're typing in — in **any** app — and offers grammar fixes and
rewrites powered entirely by a **local LLM** (llama.cpp). Your text never
leaves your Mac.

[![Nib fixing English, German and Polish messages in Slack, then rephrasing and translating](assets/nib-promo.gif)](https://github.com/taranek/nib/blob/master/assets/nib-promo.mp4)

Click the preview for the full-quality video (28 seconds, no sound).

Nib runs on its own model,
[**Nib Grammar on Hugging Face**](https://huggingface.co/taranek/nib-grammar):
a fine-tuned Gemma 4 E2B, 1.9 GB, open under Apache 2.0. You can use it without
the app too.

> Internal code name: `loco` — the Swift package, binary, and `LOCO_*` env vars
> keep that name; everything user-facing is **Nib**.

## What it does

- **Inline checking** — mistakes get a squiggle right in the app you're typing
  in (via the macOS Accessibility API + a transparent, click-through overlay).
  Hover a squiggle for the fix, or double-tap <kbd>⌘</kbd> to accept them all. The local model reads a whole sentence at a
  time, so it catches more than typos: awkward word order, roundabout phrasing,
  a word that doesn't say what you meant. It runs when you pause, not on every
  keystroke.
- **Rewrite card** — select text anywhere and press <kbd>⌘</kbd><kbd>`</kbd>
  (or hover the pill) for Grammar / Rephrase / Translate tabs, quick-edit chips
  (Shorten, Expand, More formal, Confident), and a composer for custom
  instructions.
- **Its own local model** — [Nib Grammar](https://huggingface.co/taranek/nib-grammar),
  a fine-tuned Gemma 4 E2B for English and German (and some Polish), downloaded
  once from Hugging Face. It does the grammar checks, rewrites and translations
  (into English, German or Polish), served by a bundled `llama-server`.
- **First-run onboarding** — guided setup (Accessibility → model) plus a
  hands-on sandbox to try both interactions before using them for real.

## Requirements

- macOS 13+, Apple Silicon (the bundled `llama-server` is arm64)
- 2 GB of disk for the model (downloaded on first run, not bundled)
- Accessibility permission (prompted on first launch)

## Install

From a terminal:

```sh
curl -sL -o /tmp/Nib.zip https://github.com/taranek/nib/releases/latest/download/Nib.zip
ditto -xk /tmp/Nib.zip /tmp/nib-extract && ditto /tmp/nib-extract/Nib.app /Applications/Nib.app
open /Applications/Nib.app
```

The build isn't notarized yet, and a browser download would leave the app
quarantined — Gatekeeper then blocks it (or, at worst, silently hangs the
launch). Installing via `curl` sets no quarantine, so the app just opens.
Updates from then on are in-app: **Settings → Check → Update**.

If you prefer `Nib.dmg` from [Releases](https://github.com/taranek/nib/releases)
instead: after the *"Apple could not verify 'Nib' is free of malware"* dialog,
click **Done**, then **System Settings → Privacy & Security** → *"Nib" was
blocked* → **Open Anyway** — or clear the flag with
`xattr -dr com.apple.quarantine /Applications/Nib.app`.

## Development

The UI is a React app rendered in `WKWebView`s; the host is a Swift menu-bar
agent. One command runs both with hot reload:

```sh
./dev.sh        # Vite (HMR) + Swift rebuild-on-save + llama-server kept warm
```

Or by hand:

```sh
cd web && npm install && npm run dev    # terminal A — http://localhost:5173
swift run loco                          # terminal B — the native agent
```

First launch prompts for Accessibility: **System Settings → Privacy &
Security → Accessibility**, enable the binary (or your terminal — macOS often
attributes CLI tools to their parent), then re-run.

### Environment overrides

| Variable | Purpose |
|---|---|
| `LOCO_WEB_URL` | Where the web UI loads from (default: bundled `Resources/web`, dev.sh sets `http://localhost:5173`) |
| `LOCO_MODEL` | Path to a `.gguf` model to run instead of Nib's own (development) |
| `LOCO_LLAMA_SERVER` | Path to a `llama-server` binary |
| `LOCO_DEBUG` | Verbose logging |

### Useful scripts

```sh
./scripts/fresh-onboarding.sh   # relaunch in a fresh first-run state (replays onboarding)
./scripts/package.sh            # build release/Nib.app + drag-to-install DMG + zip
./scripts/build-llama-server.sh # build the bundled server (package.sh does this when needed)
```

App data lives in `~/Library/Application Support/Nib/` (`bin/llama-server`,
`models/*.gguf`, `state.json` for the onboarding flag).

## Licenses & attributions

### Model

Nib ships **no model weights**. It downloads
[Nib Grammar](https://huggingface.co/taranek/nib-grammar) from Hugging Face: a
fine-tuned Gemma 4 E2B, Apache-2.0.

### llama.cpp (bundled server)

The app includes `llama-server` from
[llama.cpp](https://github.com/ggml-org/llama.cpp), MIT licensed
(`scripts/llama/LICENSE`), with one change: the model file is not read into
memory up front, which saves about 0.5 GB. The version and the patch are in
`scripts/build-llama-server.sh` and `scripts/llama/`.

### Lato (bundled font)

Nib bundles [Lato](https://www.latofonts.com/) (Łukasz Dziedzic), licensed
under the [SIL Open Font License 1.1](https://openfontlicense.org). It's the
typeface Slack renders its composer in; Nib lays text out in it to place
inline squiggles accurately in apps that don't expose per-word geometry
(Slack and other Electron apps). The font file lives at
`Sources/loco/Resources/fonts/Lato-Regular.ttf`.

### CoEdIT

During model evaluation, this project tested
[grammarly/coedit-large](https://huggingface.co/grammarly/coedit-large) —
"CoEdIT: Text Editing by Task-Specific Instruction Tuning" (Raheja, Kumar,
Koo, Kang; 2023) © Grammarly, licensed
[CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/).
CoEdIT is **not** bundled with, distributed by, or used in Nib; its
license is **non-commercial**.

## Architecture

| Piece | Where |
|---|---|
| Controller: focus watching, detection, cards, settings | `Sources/loco/Controller/AppController.swift` |
| Accessibility helpers (`AXBoundsForRange`, web-area checks) | `Sources/loco/Accessibility/AX.swift` |
| Click-through overlay (squiggles + pill) | `Sources/loco/Overlay/` |
| llama-server lifecycle + paths | `Sources/loco/LLM/LLM.swift` |
| Card + settings/onboarding panels (`WKWebView` hosts) | `Sources/loco/UI/` |
| React UI: card, settings, onboarding, model catalog | `web/src/` |
| Swift ⇄ JS contract | `web/src/bridge.ts` |

Detection is event-driven (`AXObserver` for focus/value/selection, workspace
notifications for app switches) with a slow safety poll. Browser page content
is read via the DOM bridge or AX fallback; browser chrome (address bar) is
excluded by requiring an `AXWebArea` ancestor.

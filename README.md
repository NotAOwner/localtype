# LocalType

A macOS menu-bar app that suggests how to finish your sentence in **any app**, using a language model that runs **entirely on your Mac**. Independent, unofficial project inspired by tools like Cotypist; not affiliated with them.

<p align="center"><img src="docs/suggestion.png" width="720" alt="A suggestion as faded text at the cursor in TextEdit, with the alternative-words list below it and the accessory button in the corner"></p>

- Ghost-text suggestion at the caret · each **Tab** accepts one word · **⌥Tab** accepts it all · **Esc** dismisses
- Models run inside LocalType on the Apple Neural Engine through LiteRT-LM. Download Gemma 4 E2B or import a Core AI `.litertlm` model from **Models…**.
- Screen context: reads the window you're typing in (ScreenCaptureKit + on-device Vision OCR) so replies fit the conversation. Only the column of the field you're in counts (not a chat list or sidebar beside it), and after a click, another tab or chat, or a sent message it reads the window again before suggesting
- Emoji: `:fire` → 🔥, `:thumbs_up:`, a lone ` :` for your most-used, emoticons (`:-)` → 🙂, `<3` → ❤️), preferred skin tone and gender (↓/↑ for other matches)
- Inline ghost text in the field's own font (read via Accessibility), or a bubble; typo fixes strike through the typo
- Per-app and per-website rules (websites work in any browser), typing-history viewer with per-app deletion
- Statistics: today, a 7/30/90/365-day chart by day/week/month, daily average, estimated time saved
- Battery: suggestions only on demand, a smaller model, shorter completions; "current word only" length; Setup page that flags macOS inline predictions
- Works in Chromium/Electron apps (Chrome, Slack, Discord, VS Code…): enables their accessibility tree and finds the caret through text markers
- Background-aware look: a tiny screenshot next to the caret gives readable contrast and a solid backing over text after the cursor
- Labs: alternative words under the cursor and synonyms for a selected word (press 1–5); optional floating accessory button
- Typing history encrypted at rest; optional sync between your Macs through iCloud Drive, end-to-end encrypted with a passphrase
- About page with a GitHub release check; `localtype://settings/<page>`, `localtype://setup`, `localtype://history` links
- Per-app enable/disable, typo guard with suggested fixes, custom style instructions, optional clipboard context,
  optional local writing history for personalization, battery pausing, remappable shortcuts, local statistics
- No accounts, no analytics, nothing sent anywhere

<p align="center"><img src="docs/settings.png" width="720" alt="LocalType Settings, General page, in dark mode"></p>

## Download

Get `LocalType-<version>.zip` from [Releases](https://github.com/ramirobuisan/localtype/releases), unzip it and move LocalType.app to Applications. The setup window walks you through permissions and the model. If macOS blocks an older ad hoc build, open System Settings → Privacy & Security and click "Open Anyway".

## Build

Requires an Apple silicon Mac with macOS 27+, the Xcode 27 toolchain, and `uv` to fetch the pinned runtime libraries at build time.

```bash
./build.sh                 # builds and signs LocalType.app (ad-hoc; use SIGN_ID="My Cert" ./build.sh to sign with your own certificate)
open LocalType.app
```

On first launch, grant **Accessibility** permission and open **Models…** to download a model. Choose [Gemma 4 E2B Skyfall](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai) or the stock [Gemma 4 E2B Instruct Core AI model](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm). Each is about 3.2 GB. LocalType starts preparing the selected model as soon as the app opens. Core AI compiles it on first use and caches the result locally. Import an existing Core AI `.litertlm` file with **Import Model…**. LocalType uses Core AI for text generation and reports failures to load or prepare the model.

Screen context is optional and requires **Screen Recording**. The app feeds recognized text to the model. The build bundles the LiteRT-LM and Apple Core AI dispatch libraries. Model weights are stored separately so updates can reuse them.

To publish a release, run `SIGN_ID="Developer ID Application: …" NOTARY_PROFILE=localtype scripts/release.sh <version> <notes.md>` with the publisher’s Developer ID Application certificate and a `notarytool` Keychain profile. The script signs and notarizes the app and publishes the ZIP with a SHA-256 checksum for the updater. Use the same Apple Developer team for subsequent releases so macOS can keep Accessibility and Screen Recording grants. macOS may ask users of an ad hoc build to grant them again when moving to the first Developer ID release.

`scripts/make-icon.swift` regenerates the app icon.

Self-tests: `--selftest model.litertlm "text"` (bundled Neural Engine runtime), `--selftest-emoji ":fir"`, `--selftest-screen <pid>`, `--selftest-screen-layout` (which screen text a reply box gets, on a mock chat window), `--selftest-field <bundle ID>` (reads an app's focused field, with its screen text), `--selftest-labs`, `--selftest-update`, and `LOCALTYPE_SUPPORT_DIR=/tmp/x --selftest-sync` (two simulated Macs in a scratch folder).

Headless engine check: `LocalType.app/Contents/MacOS/LocalType --selftest model.litertlm "Some text to continue"`

## How it works

After a brief typing pause, LocalType reads the text before the caret and shows the first complete word when available. It then extends the suggestion as the Neural Engine finishes generating. Inline text stays at the caret. If the suggestion would run off the edge of the screen, LocalType shows it in a nearby bubble. If you type again, LocalType cancels the outdated request. Tab is swallowed only while a suggestion is visible. Accepted text is typed back with synthetic key events. The app passes a text completion prompt with a ‸ cursor marker to Gemma's chat template through the bundled LiteRT-LM C API. The prompt carries the app and website, and for a half-typed word the dictionary's likely words. The reply is re-joined to the text (spacing, mid-word, echoes) and checked for made-up figures, a switch of language, placeholders, run-on sentences, repeats and replies addressed to the user.

## Limits

Apps that don't expose caret bounds via Accessibility (some Electron apps, terminals) get no suggestions. The first screen-context read in a session takes ~25 s while the OCR model loads (it's warmed up in the background at launch); after that ~0.15–0.3 s. Ad-hoc builds lose the Accessibility grant on every rebuild; sign with your own certificate (`SIGN_ID=…`) to keep it.

## License

MIT. LiteRT-LM and the Core AI dispatch library are Apache 2.0. The in-process integration follows the approach documented by [Skyfall](https://github.com/PycKamil/skyfall). Downloaded models carry their own licenses.

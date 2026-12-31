# LocalType

LocalType is a macOS menu bar app. It suggests how to finish your sentence in compatible text fields.
The language model runs **entirely on your Mac**. LocalType is an independent project inspired by Cotypist.

<p align="center"><img src="docs/suggestion.png" width="720" alt="A suggestion as faded text at the cursor in TextEdit, with the alternative-words list below it and the accessory button in the corner"></p>

- Ghost-text suggestion at the caret · each **Tab** accepts one word · **⌥Tab** accepts it all · **Esc** dismisses
- Models run inside LocalType on the Apple Neural Engine through LiteRT-LM. Download Gemma 4 E2B or import a Core AI `.litertlm` model from **Models…**.
- Screen context: reads the window you're typing in (ScreenCaptureKit + on-device Vision OCR) so replies fit the conversation. Only the column of the field you're in counts (not a chat list or sidebar beside it), and after a click, another tab or chat, or a sent message it reads the window again before suggesting
- Emoji: `:fire` / `:fuego` → 🔥, `:thumbs_up:` / `:lgtm` → 👍, a lone ` :` for your most-used, emoticons (`:-)` → 🙂, `<3` → ❤️), preferred skin tone and gender (↓/↑ or →/← for other matches)
- Inline ghost text in the field's own font (read via Accessibility), or a bubble (including automatic right-to-left bubble layout for Arabic and Hebrew); typo fixes strike through the typo
- Set writing instructions, completion length, writing recording, suggestions, and screen access for each app or website (including one-click toggles and length menus in the menu bar and accessory button). A website rule also applies to its subdomains.
- Live field diagnostics in the menu bar explain why suggestions are inactive in the focused field (for example, mid-line text, password field, or an unsupported editor) without exposing any text. Live Accessibility window tracking dismisses or repositions overlays automatically when windows move, resize, or change focus.
- The most specific website rule applies. Password managers require explicit app permission (temporary overrides never bypass them). A screen exclusion also stops background color sampling. LocalType also detects macOS Secure Input and reports which app is holding it.
- Smart Quotes matching aligns curly or straight quotes and apostrophes with your document, code editor, and macOS Smart Quotes, while keeping type-ahead tolerant of both quote styles and continuing compatible streaming generations as you type.
- Words in your custom vocabulary list or global and per-app instructions are automatically learned for typo protection, word-only completions, and unfinished-word hints. Dismissing a typo fix with **Esc** ignores that word for the current session; Escape pauses apply only to the current field.
- Turn on **Complete inside existing text** to insert suggestions before text on the same line. LocalType removes repeated words at the boundary.
- To complete an email signature, give your name in writing instructions. For example, use “My name is Alex.”, “Me llamo Ana.”, “Je m'appelle Claire.”, “Ich heiße Lukas.”, “Mi chiamo Giulia.”, or “Meu nome é Tiago.”
- For a budget or invoice total, LocalType can reuse an amount stated in the same draft. Check suggested facts before you accept them.
- Search saved writing, copy selected sentences (⌘C or **Copy selected**), or delete them (⌫ or **Delete selected**). Deleting a sentence also removes it from future searches for writing examples.
- Statistics: today, a 7/30/90/365-day chart by day/week/month, Top Apps breakdown, daily average, estimated time saved
- Battery: suggestions only on demand, a smaller model, shorter completions; "current word only" length; Setup page that flags macOS inline predictions
- Works in Chromium/Electron apps (Chrome, Slack, Discord, VS Code…): enables their accessibility tree and finds the caret through text markers
- Background-aware look: a tiny screenshot next to the caret gives readable contrast (even when dark-mode apps report dark text color) and a solid backing over text after the cursor
- Labs: alternative words under the cursor and synonyms for a selected word (press 1–5, use ↓/↑ + Return, or click); optional floating accessory button; temporary 15-minute or 1-hour pause from the menu bar
- Typing history encrypted at rest; optional sync between your Macs through iCloud Drive, end-to-end encrypted with a passphrase
- About page with a GitHub release check; `localtype://settings/<page>`, `localtype://setup`, `localtype://models`, `localtype://history`, `localtype://toggle`, `localtype://pause[/minutes]`, and `localtype://resume` links
- Per-app enable/disable, per-app and per-website recording exclusions (with website-boosted personalization), typo guard with suggested fixes, custom style instructions with presets, optional clipboard context (automatically skipping password-manager and secret tokens), optional local writing history for personalization, battery and critical-thermal pausing, remappable shortcuts (including undo last accepted suggestion and Tab passthrough), local statistics
- LocalType needs no account and collects no analytics. Model downloads and update checks use the network. Optional history sync uses iCloud Drive.

<p align="center"><img src="docs/settings.png" width="720" alt="LocalType Settings, General page, in dark mode"></p>

## Download

Get `LocalType-<version>.zip` from [Releases](https://github.com/NotAOwner/localtype/releases), unzip it and move LocalType.app to Applications. The app isn't notarized, so the first time macOS blocks it: open System Settings → Privacy & Security and click "Open Anyway". The setup window then walks you through permissions and the model.

## Build

Requires an Apple silicon Mac with macOS 27+, the Xcode 27 toolchain, and `uv` to fetch the pinned runtime libraries at build time.

```bash
swift test                 # runs the regression suite with synthetic data
./build.sh                 # builds and signs LocalType.app (ad-hoc; use SIGN_ID="My Cert" ./build.sh to sign with your own certificate)
open LocalType.app
```

On first launch, grant **Accessibility** permission and open **Models…** to download a model. Choose [Gemma 4 E2B Skyfall](https://huggingface.co/KamilPyc/gemma-4-E2B-skyfall-coreai) or the stock [Gemma 4 E2B Instruct Core AI model](https://huggingface.co/litert-community/gemma-4-E2B-it-litert-lm). Each is about 3.2 GB. LocalType starts preparing the selected model as soon as the app opens. Core AI compiles it on first use and caches the result locally. Import an existing Core AI `.litertlm` file with **Import Model…**. LocalType uses Core AI for text generation and reports failures to load or prepare the model.

Screen context is optional and requires **Screen Recording**. The app feeds recognized text to the model. The build bundles the LiteRT-LM and Apple Core AI dispatch libraries. Model weights are stored separately so updates can reuse them.

Releasing: `scripts/release.sh <version> <notes.md>` bumps the version, builds an ad-hoc-signed app, checks it contains nothing from your Mac, and publishes the zip with its SHA-256 (the app's built-in updater verifies downloads against it). `scripts/make-icon.swift` regenerates the app icon.

## Tests

Run these commands from the project directory.

- `swift test` runs the unit tests with temporary data and separate settings. The keyboard tests intercept all simulated keystrokes.
- `swift test --parallel --num-workers 4` runs four test processes at a time.
- `scripts/test.sh` tests debug and release builds. It checks the app signature, update archive, settings, emoji, typing speed, and simulated history sync.
- `scripts/test.sh --full` also checks GitHub for updates and imports a temporary copy of the model.
  It tests screen reading and Accessibility with temporary editors and a sample chat window.
  It checks that LocalType reads a normal window and withholds the text when it detects a sample password.
- `scripts/test.sh --full --coverage` uses the debug app for the app checks. It combines unit and app coverage in `.build/coverage/index.html`.

The script uses a temporary app and a separate writer profile. It leaves the installed app, saved writing, and clipboard unchanged.
It uses the first installed `.litertlm` model it finds. To select a model, run `scripts/test.sh --full /path/to/model.litertlm`.

The model tests check partial words, text after the cursor, alternative words, synonyms, and cancellation.
The chat tests cover English, Spanish, French, German, Italian, Portuguese, Arabic, and Hebrew.
They check when the app must withhold a suggestion. They also check eight changes to the suggestion length.
These tests require a compatible model and English and Spanish spelling dictionaries. Results can vary with the model.

The practice test sends Tab and Option-Tab to the keyboard handler in the Setup editor.
It checks the text and cursor after insertion, spelling correction, emoji replacement, and undo in short and long documents.
It also checks that practice leaves the counters unchanged.

To run a group of chat tests, set `LT_CASES` to part of a case name.
For example, `LT_CASES=he- LocalType.app/Contents/MacOS/LocalType --selftest-diverse` runs the Hebrew cases with your configured model.
The full test script clears the filter and uses its separate profile.

The full run requires Screen Recording and Accessibility access. The script reports skipped checks. A skipped check makes the full run fail.
The update check reads release information only. The archive test verifies a local build without installing it.
The sync test uses temporary files on this Mac. The Keychain tests simulate successful writes and access errors.

Run the memory and thread checks separately. Each command builds its own copy of the tests.

```bash
swift test --sanitize=address --scratch-path .build/check-address
swift test --sanitize=thread --scratch-path .build/check-thread
```

## How it works

After a short typing pause, LocalType reads the text near the cursor. It shows the first complete word when available.
The suggestion grows as the model generates more text. If it would extend past the screen, LocalType shows a nearby bubble.
When you type again, LocalType cancels the old request.

LocalType checks the field and the text again before it accepts a suggestion. It sends the accepted text as simulated keystrokes.
Each press of Tab keeps a space before a word that already follows the cursor.
LocalType counts one accepted suggestion even if you press Tab several times to insert it.
Undo removes the words you accepted from the same suggestion. It checks the field and the cursor again before deleting text.

When macOS enables Secure Input, LocalType stops reading fields and hides visible suggestions and synonym lists.
LocalType checks for common credential formats, such as a labeled password or an API key, before it uses text for suggestions.
It skips these sentences when it records writing or searches saved writing for examples. The filter does not delete older records.
The filter can miss secrets. Exclude apps and websites where you handle sensitive text.

If LocalType cannot read the daily statistics file, it keeps the file and holds new counts in memory.
Use **Retry** on the Statistics page after you restore file access. LocalType also tries again after an insertion and before it quits.
If the file remains unavailable when you quit, you can lose the unsaved counts.

The app marks the cursor with ‸ in the model prompt. It includes the app, website, and likely dictionary matches for partial words.
It checks the result for repeated text, language changes, placeholders, invented figures, and replies addressed to the writer.
The Medium setting usually shows two to four words. It can keep a fifth word to finish a short question or phrase.

## Limits

Apps that don't expose caret bounds via Accessibility (some Electron apps, terminals) get no suggestions. The first screen-context read in a session takes ~25 s while the OCR model loads (it's warmed up in the background at launch); after that ~0.15–0.3 s. Ad-hoc builds lose the Accessibility grant on every rebuild; sign with your own certificate (`SIGN_ID=…`) to keep it.

## License

MIT. LiteRT-LM and the Core AI dispatch library are Apache 2.0. The in-process integration follows the approach documented by [Skyfall](https://github.com/PycKamil/skyfall). Downloaded models carry their own licenses.

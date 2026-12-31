# CopyPasta

A clipboard history manager for macOS, an open-source take on [Paste.app](https://pasteapp.io), with dictation and AI copy tricks built in. It lives in the menu bar, remembers everything you copy, and brings it back with a keystroke.

![The CopyPasta panel, open over the bottom of the screen](docs/images/panel.png)

- **Clipboard history** — text, links, images and files; search covers all of it
- **Boards** — organize snippets into pinboards (Prompts, Code, Useful Links, …)
- **Plain text by default** — `⌘V` pastes text without formatting across apps. Use `⌥⌘V` to keep the original style.
- **Quick paste** — `⇧⌘V` opens the panel. Type to search, then press `Enter` for plain text or `⌥Enter` to keep formatting
- **Multi-select** — `Shift`-click or `⇧←/→` a range, `⌘`-click to add or remove one card, paste them all at once: the texts join into one (in order, blank line between), images and files come along as files, like a Finder copy
- **Drag and drop** — drag a card into any app, or onto a pinboard tab to pin it
- **Configurable retention** — keep history a day, week, month, year, or forever
- **Copy Tricks** — select text and press `⌘C` twice to translate it (French ↔ English), three times to fix its typos. The result replaces the selection and lands on the clipboard; `⌘Z` undoes it
- **Dictation** — press `⌥⇧⌘Space` in any app, talk, press it again: CopyPasta types what you said where you were
- **Recordings** — every dictation is kept in the panel's Recordings tab: paste, copy or play it again, and retry a failed one right in its card
- **Launch at login**, rebindable shortcuts, hidden dock icon

CopyPasta used to be called Pastey. The first launch under the new name quits Pastey and moves its history, pinboards and settings over.

Dictation used to be a separate app, SuperSamuel. The first launch copies its settings, API keys, unsent recordings and transcript history into CopyPasta, and leaves SuperSamuel's own copy alone. If that data is over 1 GB, the transcripts come over without their audio, which stays in `~/Library/Application Support/SuperSamuel`.

## Requirements

- macOS 14 (Sonoma) or later
- To build it yourself: [Xcode Command Line Tools](https://developer.apple.com/xcode/resources/) (provides Swift 5.9) — `xcode-select --install`

## Install

**Download** [CopyPasta.dmg](https://github.com/slooowshutter/copy-pasta/releases/latest/download/CopyPasta.dmg), open it and drag CopyPasta into Applications. It's signed with a Developer ID and notarized by Apple, so it opens like any app. CopyPasta checks for updates once a day. When a new version is available, the next time you open the clipboard panel you can choose **Update Now** or **Skip This Version**. Skipping silences prompts until a newer release arrives. You can still install a skipped version from the menu bar icon › **Check for Updates…**.

To build from source instead (takes ~30s):

```bash
git clone https://github.com/slooowshutter/copy-pasta.git
cd copy-pasta
./build.sh install
```

That builds CopyPasta, copies it to `/Applications` and launches it. From then on Spotlight and Raycast find it: search **CopyPasta**.

CopyPasta has no dock icon — it runs from the menu bar. Press `⇧⌘V` to open it.

Grant CopyPasta **Accessibility** access in Settings › Shortcuts to use plain-text paste across apps. Without access, `⌘V` works as usual and `Enter` in the panel copies the item for you to paste yourself. You can turn panel auto-paste off in Settings › General.

### Accessibility permission

CopyPasta needs Accessibility access to paste for you (clipboard items and dictation) and to notice `⌘C` taps for Copy Tricks. macOS ties the permission to the app's code signature. Release builds keep it across updates (same Developer ID). `./build.sh` signs ad-hoc by default, and that signature changes on every build, so **each rebuild loses the permission**: remove CopyPasta (or CopyPasta Dev) from the list in System Settings › Privacy & Security › Accessibility with **−**, then grant access again. The Microphone permission for dictation is lost the same way, and macOS asks for it again at the next recording.

To keep the permission across rebuilds, sign with a certificate. `build.sh` picks a valid Developer ID Application or Apple Development certificate from your keychain on its own (`security find-identity -v -p codesigning` lists yours). Without one, make a self-signed one: **Keychain Access › Certificate Assistant › Create a Certificate…**, Identity Type **Self Signed Root**, Certificate Type **Code Signing**. Then build with `COPYPASTA_SIGN_IDENTITY="<certificate name>" ./build.sh` (export it in your shell profile to make it stick).

## Usage

With CopyPasta running, press **`⌘V`** for plain text or **`⌥⌘V`** to keep formatting. CopyPasta puts plain text on the clipboard just for the paste, then restores the original if you haven't copied anything else. Files, images, private copies from password managers and other apps’ Paste menus keep their usual behavior. Pause watching or turn off **Paste plain text in any app** in Settings › Shortcuts to leave both keys to your apps.

The panel slides up from the bottom of the screen, over the Dock, without taking you out of the app you're in. Each copy is a card, colored after the app it came from: text keeps its formatting, links show their site, images their size, files their names.

![Every kind of card: rich text, links, images, files, code, messages](docs/images/cards.png)

- **`⇧⌘V`** — open / close the panel (rebindable in Settings › Shortcuts)
- **Type** (or `⌘F`) — search card titles, text and source apps across Clipboard and every pinboard. Title matches come first. Each result shows where it lives. `Esc` returns to your original tab. Recordings searches its own transcripts.
- **`← →`** — move between cards; **`⌘← ⌘→`** — switch tabs
- **`Enter`** / double-click — paste into the app you were in. Text and links paste as plain text. Images and files stay intact.
- **`⌥Enter`** / Option-double-click — paste a card with its original formatting. You can also right-click it and choose **Paste with Formatting**.
- **`⌘C`** — copy the selection from the panel. Text and links go on the clipboard as plain text, with the original formatting still available in history.
- **`Shift`-click** / **`⇧← →`** — select a range to paste together
- **`⌘`-click** — add a card to the selection, or take it out
- **`⌘E`** — edit the selected text item; **`⌘⌫`** — delete the selection
- **`⌘T`** — give the selected cards a title (one for all of them, shown in place of "Text"; searchable); also right-click › Rename
- **Drag within a pinboard** — neighboring cards slide aside to show where your selection will land. Hold near either edge to scroll. Drop to save the order. Clear search first to arrange a board.
- **Drag to another pinboard tab** to move the selection there. Dragging from Clipboard keeps a copy in history. You can also drag a card into another app (an image lands as a file).
- **Right-click a card** — paste, copy, pin to a board, delete
- **Click the open board** — rename it; **right-click a board** — rename, color, delete
- **Recordings tab** — your dictations, newest first (see [Dictation](#dictation))
- **`⌥⇧⌘Space`** — start / stop dictation, in any app (rebindable in Settings › Shortcuts; `⌥Space` stays free for SuperSamuel)
- **Menu bar icon** — Settings, check for updates, dictation (unsent recordings, transcript history), pause capture, quit

## Copy Tricks

Select text anywhere, hold `⌘` and tap `C`:

- **`⌘C C`** (twice) — translates it, French ↔ English
- **`⌘C C C`** (three times) — fixes its typos

The result replaces your selection and goes on the clipboard, and `⌘Z` in that app undoes it. A small bubble at the selection says what's happening:

![Copy Tricks: translating, translated, typos fixed, and a missing key](docs/images/copy-tricks.jpg)

Where the app says where its words are on screen, a typo fix is drawn right on the text for a few seconds, like Grammarly: the new words highlighted in green, the removed ones struck through above them. Elsewhere (many web apps), the bubble shows the changes instead.

![A typo fix drawn on the text, in a light and a dark field](docs/images/typo-fix-on-text.png)

Both use [OpenRouter](https://openrouter.ai). Paste your key in **Settings › API Keys** (if SuperSamuel is set up on this Mac, CopyPasta reuses its key), and turn each trick on or off in **Settings › Shortcuts**. The default model, `google/gemma-4-31b-it:nitro`, goes to OpenRouter's fastest provider for it and answers in well under a second. The language is detected on the Mac, so the model is told which way to translate. The result replaces your selection only if you're still in the same app and text field; otherwise it's just on the clipboard.

## Dictation

Press **`⌥⇧⌘Space`** to talk. The words appear at the top of the screen. Press the shortcut again to finish. The live recognizer can still refine the last words as you stop. CopyPasta pastes the completed text you see and saves the same text in history. There’s no second transcription or cleanup pass in live mode.

Click the eye to tuck the Island into the notch while you record. The timer stays visible. Click the eye again to bring the Island back.

![The dictation Island with live words, optional OpenAI screen context, recovery controls and the compact view](docs/images/dictation-island.jpg)

### Choose a provider

- **Gemini** is the default for new installs. Paste a [Google AI Studio key](https://aistudio.google.com/apikey) in **Settings › API Keys › Gemini**. Existing OpenAI users can keep their setup until they add a Gemini key. An explicit choice in **Settings › Dictation › Provider** always wins.
- **OpenAI** uses an OpenAI key for GPT Live Transcribe and an [OpenRouter](https://openrouter.ai) key for saved recordings. OpenAI also lets you attach text from a screenshot during dictation.

With **Live transcription** enabled in **Settings › Dictation**, GPT Live Transcribe offers five **Delay** levels from Minimal to Extra High. Lower levels show words sooner. Higher levels give the model more speech to consider. Choose **Language hints › English & French** if you switch between them, or leave it on **Automatic** to let the model detect the languages. Changes apply to the next live recording. Gemini manages its own delay. Switching providers preserves your OpenAI settings. Saved audio and retries use the separate file model.

Both options use **Settings › Dictation › Personal Dictionary**. Add one name or phrase per line with the spelling you want. The live service receives these hints as recording starts. Retry uses the dictionary and provider selected when you retry. Spelling hints can improve recognition without guaranteeing an exact match.

[Gemini Transcribe Live 1](https://aistudio.google.com/docs/models/gemini-transcribe-live-1#feature-support-and-limitations) accepts up to 1,000 terms and allows up to ten minutes per live session. If the session ends early, CopyPasta continues saving the recording on your Mac. To transcribe a longer recording only after you stop, turn off **Live transcription**. That mode also offers an optional text cleanup step through OpenRouter.

### Recordings

As you speak, CopyPasta streams microphone audio to the selected live service and saves audio on your Mac. If the connection fails, CopyPasta keeps the available audio and draft. It waits for you to choose **Retry** before sending that file. No partial transcript is pasted automatically.

The **Recordings** tab shows the current recording, finished transcripts and any that need attention. Press `Enter` to paste, `⌘C` to copy, or `Space` to play audio. The red stop button on the Island keeps the recording without finishing or pasting. It can’t recall audio that was already streamed.

![The Recordings tab in the panel](docs/images/recordings-tab.png)

- **Retry** sends the saved audio to [Gemini Transcribe 1](https://aistudio.google.com/docs/transcribe?generate-content=true) or the selected OpenRouter model. A retry in the panel leaves the clipboard alone and shows its result in the card.
- **Add Key…** opens Settings if the required key is missing. **Send Audio** transcribes a recording you kept for later.
- If a finished transcript contains a mistake, right-click its card and choose **Transcribe Saved Audio Again**. This sends the audio for a new file transcription and keeps the original card for comparison.

![Every state of a recording card](docs/images/recording-cards.png)

The menu bar icon has them too (**Unsent Recordings**, **Transcript History**). Recordings and transcripts live in `~/Library/Application Support/CopyPasta/Dictation`.

The first recording asks for **Microphone** access. Pasting for you needs **Accessibility** (the same permission as auto-paste), and a screenshot needs **Screen Recording**.

## Settings

Open from the menu bar icon › **Settings…**, or the panel's **•••** menu:

- **General** — launch at login, menu bar icon, sound effects, Liquid Glass panel background, paste into the active app or only copy (and its Accessibility status), how long to keep history
- **Shortcuts** — rebind Activate CopyPasta and Start / Stop Dictation: click one and press the new keys (a reset arrow appears once it's changed). If another app (the real Paste, Maccy, …) already uses one, CopyPasta warns you here (and at launch, for open/close). Copy Tricks are turned on or off here too
- **Dictation** — provider, live transcription, saved recording model, personal dictionary, paste and clipboard settings, optional file cleanup
- **API Keys** — Gemini, OpenAI and OpenRouter keys, plus the Copy Tricks model. Keys are stored in private files on this Mac.

| General | Shortcuts | Dictation |
| --- | --- | --- |
| ![Settings › General](docs/images/settings-general.png) | ![Settings › Shortcuts](docs/images/settings-shortcuts.png) | ![Settings › Dictation](docs/images/settings-dictation.png) |

## Importing from Paste.app

Moving from Paste (Setapp)? Quit CopyPasta, then run `/Applications/CopyPasta.app/Contents/MacOS/CopyPasta import-paste`: it brings your whole history and every pinboard across (rich text, images, files, links), with their names, colors and order, and each card's title. Paste's data is only read; running it again adds only what's new.

## Development

```bash
./build.sh run          # build + relaunch dist/CopyPasta Dev.app, to try a branch
./build.sh install      # build what's on main + install to /Applications + launch
scripts/check.sh        # every check before a merge (needs `brew install shellcheck actionlint`)
CopyPasta --toggle      # open/close the running instance's panel
CopyPasta --snapshot    # debug builds: render the panel to copypasta-panel.png in its data folder
CopyPasta --settings    # debug builds: open Settings and render it to copypasta-settings.png
```

**CopyPasta Dev** is a separate app, so a branch can't touch your history. It runs beside the CopyPasta you use (its menu bar icon says Dev), and has its own history, in `.context/data`, settings, API keys, permissions and shortcuts (`⌃⇧⌘V` and `⌃⌥⇧⌘Space`). It starts empty, and records what you copy while it runs. Global plain-text paste is off by default in Dev. Enable it in only one copy at a time. If you give Dev Accessibility access too, both apps answer Copy Tricks, so turn them off in one.

Only the app in a release, or from `./build.sh install`, opens `~/Library/Application Support/CopyPasta`. `install` refuses anything that isn't on `main`, because a change to the database couldn't be undone there. Tests and debug builds use a throwaway folder, or the one in `COPYPASTA_DATA_DIR`, and stop if that's the real one.

Debug builds can also render the cards and the drawer to PNGs without showing anything on screen (sample data, not your history), and run the self-checks. The screenshots in `docs/images` come from these:

```bash
swift build
.build/debug/CopyPasta --render-cards cards.png
.build/debug/CopyPasta --render-panel panel.png
.build/debug/CopyPasta --render-recordings recordings.png   # + recordings-states.png
.build/debug/CopyPasta --render-tricks tricks.png           # + tricks-island.png (dictation), tricks-inline.png
.build/debug/CopyPasta --render-island-morph morph.png      # the eye's hide/show animation, frame by frame
.build/debug/CopyPasta --demo-island                        # the live Island at the top of the screen, no mic (2 min)
.build/debug/CopyPasta --render-settings settings.png --pane Dictation --tall   # sample values, not yours
.build/debug/CopyPasta --check-migration     # Pastey → CopyPasta move, on throwaway folders
.build/debug/CopyPasta --check-copy-tricks   # language detection, whitespace handling
.build/debug/CopyPasta --check-dictation-import   # SuperSamuel → CopyPasta copy, on throwaway folders
swift test                                   # offline tests by default (scripts/check.sh runs them, and the three checks above)
```

To check both Gemini endpoints, set `GEMINI_API_KEY` in the test environment and run `COPYPASTA_GEMINI_TEST=1 swift test --filter testGoogleLiveAndFileAPIs`. This makes two paid requests with a short sentence generated by macOS. It does not read your recordings or saved keys.

`CopyPasta benchmark --help` shows how to compare transcription strategies on a folder of audio clips. [The Python benchmark](dictation/benchmark/recording_benchmark.py) compares models using recordings from Transcript History and sends samples to remote services.

[Validation](dictation/VALIDATION.md) and [model research](dictation/MODEL_RESEARCH.md) document the earlier OpenAI workflow. [Transcription research](dictation/TRANSCRIPTION_RESEARCH.md) compares live and saved recognition and explains the switch to Gemini.

History is stored in a SQLite database at `~/Library/Application Support/CopyPasta/copypasta.db`.

The app icon is `Resources/AppIcon.svg`; `scripts/make_icon.sh` renders it into `Resources/AppIcon.icns` (needs `brew install librsvg`). Commit both.

## Releasing

Every push to `main` publishes an update: merge a PR and installed copies pick it up within a day. Before that, the [CI workflow](.github/workflows/ci.yml) runs `scripts/check.sh` on the PR.

The [Release workflow](.github/workflows/release.yml) picks the next version (the last release's `X.Y.Z+1`), runs the tests, builds the app for Apple silicon and Intel, signs it with Developer ID, notarizes it, packs it in a notarized `CopyPasta.dmg`, writes the Sparkle feed (`appcast.xml`), publishes the GitHub release `vX.Y.Z` with both, and updates the Homebrew cask. The release notes, on GitHub and in the update alert, are the `feat:`, `fix:` and `perf:` PR titles since the last release, so write those for users. A push that changes nothing in the app publishes nothing: only docs, tests, `dictation/`, `packaging/`, `.gitignore`, CI (`scripts/check.sh` too), or Claude's settings and `scripts/stop-hook.sh`. The build number, which updates compare, is the commit count on `main`.

For a minor or major version, set `CFBundleShortVersionString` in `Info.plist` to it (say `0.2.0`) in the PR: the merge releases that version, and later pushes `0.2.1`, `0.2.2`…

The app reads its feed from `…/releases/latest/download/appcast.xml`, which GitHub always serves from the newest release: no server to run. The workflow publishes a release only once both files are on it. Sometimes GitHub has no free Mac for a run: the [Retry workflow](.github/workflows/retry.yml) starts it again, up to five times, unless a newer commit has a run of its own. If a run fails for another reason, fix it, or re-run it from the Actions tab or with `gh run rerun`; the next push releases its changes anyway.

`scripts/release.sh` does the same build locally, into `dist/` (`--help` lists its settings). Without a Developer ID certificate it makes an ad-hoc signed, un-notarized DMG, for testing only. That app is the release, so it opens your real history.

### One-time setup

1. **Developer ID certificate.** In Xcode › Settings › Accounts, select the team, **Manage Certificates… › + › Developer ID Application** (only the team's Account Holder can create one). In Keychain Access › My Certificates, right-click it › **Export…** as a `.p12` with a password.
2. **Notarization key.** [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api) › Users and Access › Integrations › Team Keys › **+**, access **Developer**. Download the `AuthKey_<KEYID>.p8` (it's offered only once), and note the Key ID and the Issuer ID above the list.
3. **Sparkle update key.** It signs every update, and the app installs only updates signed with it:
   ```bash
   swift package resolve
   .build/artifacts/sparkle/Sparkle/bin/generate_keys              # keeps the private key in your keychain, prints the public key
   .build/artifacts/sparkle/Sparkle/bin/generate_keys -x sparkle_private_key   # a copy for CI
   ```
   Put the public key in `Info.plist` as `SUPublicEDKey` (replacing `REPLACE_WITH_SPARKLE_PUBLIC_ED_KEY`) and commit it. Back the private key up, in a password manager: without it, installed copies can't be updated anymore.
4. **Homebrew tap.** Create the public repo `slooowshutter/homebrew-tap`, with a README. Then a [fine-grained token](https://github.com/settings/personal-access-tokens/new) for that repo only, with **Contents: Read and write**.
5. **Secrets.** From this repo's folder:
   ```bash
   base64 -i DeveloperID.p12 | gh secret set DEVELOPER_ID_P12_BASE64
   gh secret set DEVELOPER_ID_P12_PASSWORD          # prompts for it
   gh secret set NOTARY_API_KEY_P8 < AuthKey_<KEYID>.p8
   gh secret set NOTARY_API_KEY_ID --body <KEYID>
   gh secret set NOTARY_API_ISSUER_ID --body <issuer ID>
   gh secret set SPARKLE_PRIVATE_KEY < sparkle_private_key
   gh secret set HOMEBREW_TAP_TOKEN                 # prompts for the token
   ```
   Then delete the exported files (`DeveloperID.p12`, `sparkle_private_key`); keep the `.p8` somewhere safe.

To build a release on this Mac (to debug the pipeline, not to publish: `main` does that): `xcrun notarytool store-credentials copypasta --key AuthKey_<KEYID>.p8 --key-id <KEYID> --issuer <issuer ID>` once, then `NOTARY_KEYCHAIN_PROFILE=copypasta scripts/release.sh`.

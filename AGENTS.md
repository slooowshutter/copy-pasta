# CopyPasta

**Merging to `main` publishes.** The merge signs the app and updates it on users' Macs within a day, and the only way back is another release. So open the PR, and merge it only when the owner says to. A PR that only changes `*.md`, `docs/`, `Tests/`, `dictation/`, `packaging/`, `.github/`, `.claude/`, `.gitignore`, `scripts/check.sh` or `scripts/stop-hook.sh` publishes nothing.

**The PR title is the release note.** Users read it in the update window: `feat: …` or `fix: …`, then what changed for them, in plain words. A title with another prefix (`chore:`, `ci:`) stays out of the notes.

## Check

A change is done when `scripts/check.sh` prints `CHECK PASSED`. CI runs the same script on the PR. It builds with the release's Xcode: the default on the owner's Mac is a beta, whose newer Swift accepts code that the release refuses, so a green `swift test` isn't enough.

Installed copies migrate their own history, and can't undo it. To change the tables in `Database.swift`, first add the schema that users have today to `DatabaseUpgradeTests`.

## See a change

Draw it with sample data, then look at the PNG. Nothing opens on the owner's screen:

```bash
swift build
.build/debug/CopyPasta --render-panel /tmp/panel.png
```

`--render-cards`, `--render-recordings`, `--render-tricks` and `--render-settings` work the same way. These PNGs are also the proof to put in a PR. This repo is public, and a screenshot of a running CopyPasta shows what the owner copied.

To click through it, `./build.sh run` starts **CopyPasta Dev** beside the CopyPasta the owner uses, with its own history, settings and shortcuts. It records what the owner copies, so quit it when you're done: `pkill -x "CopyPasta Dev"`. The owner's history, in `~/Library/Application Support/CopyPasta`, is private: never open or copy it, not even from a script. To reproduce a bug, copy sample text into CopyPasta Dev. `dist/CopyPasta.app`, which `scripts/release.sh` builds, is the release and opens it, so check that app without launching it.

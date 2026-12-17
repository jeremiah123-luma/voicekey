<p align="center">
  <img src="docs/logo.png" width="220" alt="VoiceKey">
</p>

<h1 align="center">VoiceKey</h1>

<p align="center"><b>Talk to Claude Code like you're texting a friend.</b><br>
Press <kbd>⌥ Z</kbd> anywhere on your Mac, say what you want, press it again. Your words go straight into your Claude Code session, and the reply comes back as a message in the corner of your screen. Everything runs on your Mac.</p>

<p align="center">
  <img alt="macOS 26+" src="https://img.shields.io/badge/macOS-26%2B-black">
  <img alt="Apple Silicon and Intel" src="https://img.shields.io/badge/Apple%20Silicon%20%C2%B7%20Intel-universal-blue">
  <img alt="MIT license" src="https://img.shields.io/badge/license-MIT-green">
  <img alt="On-device" src="https://img.shields.io/badge/speech-on--device-orange">
</p>

<p align="center">
  <a href="../../releases/latest"><b>Download the latest release</b></a>
</p>

![VoiceKey: press Option+Z, talk, and read Claude's reply in a glass thread](docs/banner.png)

<p align="center"><img src="docs/thread.png" width="760" alt="Listening, Claude working, and the reply"></p>

## Why

Claude Code lives in a terminal. When you're reading docs, looking at a design, or walking around thinking, switching back to type a prompt breaks the flow. VoiceKey lets you talk to the session from wherever you are and read the answer without leaving what you're doing.

## What it does

- **⌥ Z from anywhere.** Tap to start, tap again to send. Or hold, talk, and let go. <kbd>Esc</kbd> cancels.
- **Pick which session hears you.** The menu-bar icon lists every Claude Code session you have open, by name. Your words go to the one you pick, or to the one you used last.
- **Replies as messages.** A small glass thread in the top-right corner shows what you said and Claude's answer, with a "thinking" pill naming the tool Claude is using. Hover it to scroll back.
- **Optional voice.** Turn on *Speak replies out loud* and replies are read in your Mac's voice, with the words lighting up as they're spoken. Off by default, every launch. <kbd>⌥ Z</kbd> or <kbd>Esc</kbd> stops it.
- **Safe typing.** VoiceKey won't type into a tab where Claude is asking you a question (so your words can't pick an answer by accident), won't type into a paused session, and strips a leading `!` or `/` so speech can't run a shell or slash command.
- **Private.** Speech recognition is Apple's on-device model. Audio never leaves your Mac, and the log keeps timings only, never your words.

## Install

1. Download `VoiceKey-x.y.z-macOS.zip` from [Releases](../../releases/latest) and unzip it.
2. Drag **VoiceKey.app** into **Applications**.
3. Open it. This build isn't notarized by Apple yet, so the first time macOS will refuse. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**. (Or run `xattr -dr com.apple.quarantine /Applications/VoiceKey.app` once.)
4. The setup window walks you through three permissions: the microphone, Apple's speech model, and typing into Terminal.
5. Start Claude Code in Terminal (`claude`), press <kbd>⌥ Z</kbd>, and talk.

Turn on **Open at Login** in the menu if you want it there every time.

### Requirements

- macOS 26 (Tahoe) or later. VoiceKey uses Apple's new on-device `SpeechAnalyzer` and Liquid Glass.
- Claude Code, a recent version (VoiceKey reads its session list in `~/.claude/sessions`).
- Claude running in **Apple's Terminal app**. iTerm2, Ghostty, Warp and editor terminals aren't supported yet. VoiceKey tells you when a session runs somewhere else and puts your words on the clipboard.

## Settings

Most things are in the menu-bar menu: which session hears you, start listening, keep the conversation open, speak replies, microphone, setup, open at login.

A few extras live in `defaults`:

| What | Command |
|---|---|
| Send automatically 3 s after you stop talking | `defaults write com.jeremiahsleman.voicekey autosend -bool true` |
| Font of the thread (`rounded`, or any installed family) | `defaults write com.jeremiahsleman.voicekey font rounded` |
| Frosted card instead of Liquid Glass | `defaults write com.jeremiahsleman.voicekey surface frosted` |
| Claude Code folder, if you moved it (`CLAUDE_CONFIG_DIR`) | `defaults write com.jeremiahsleman.voicekey claudeDir ~/path` |
| Keep spoken words in the log (for bug reports) | `defaults write com.jeremiahsleman.voicekey logWords -bool true` |

Quit and reopen VoiceKey after changing one. The log is at `~/Library/Logs/VoiceKey.log`.

### Open VoiceKey whenever Claude Code starts

Add a `SessionStart` hook to `~/.claude/settings.json`:

```json
"hooks": {
  "SessionStart": [
    { "hooks": [ { "type": "command", "command": "open -g -a VoiceKey", "timeout": 3 } ] }
  ]
}
```

## How it works

- Claude Code keeps a small registry of running sessions in `~/.claude/sessions/<pid>.json`. VoiceKey reads it every 1.5 s and checks each process with `ps` to know which sessions are alive, which Terminal tab (tty) they're in, and whether Claude is in the foreground.
- Your voice goes through `AVAudioEngine` into Apple's `SpeechAnalyzer` + `SpeechTranscriber`, on device.
- Sending uses AppleScript to type into the Terminal tab whose tty matches the session. Claude Code reads a fast burst of typing as a paste, so VoiceKey checks the prompt a moment later and presses Return again if your words are still sitting there.
- Replies are read from the session's transcript (`~/.claude/projects/…/<session>.jsonl`) as it grows.
- It's one Swift file (`main.swift`), AppKit + SwiftUI, no dependencies.

## Build from source

```sh
git clone https://github.com/jeremiah123-luma/voicekey.git
cd voicekey
./build.sh install     # builds, runs the self-tests, installs to ~/Applications and opens it
```

`./build.sh` alone builds `dist/VoiceKey.app`; `./build.sh release` builds a universal app and zips it. Needs Xcode 26 command-line tools. `VoiceKey --selftest` runs the logic tests on their own.

## Known limits

- Apple Terminal only, for now.
- English and the other languages Apple's on-device recognizer supports; it follows your Mac's language.
- The hotkey is fixed at <kbd>⌥ Z</kbd>.
- If Claude Code is in vim mode and the prompt is in NORMAL mode, typed words are treated as vim keys.

## License

MIT. Built by Jeremiah Sleman, with Claude Code as a pair programmer.

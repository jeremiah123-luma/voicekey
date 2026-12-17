<p align="center">
  <img src="docs/logo.png" width="220" alt="VoiceKey">
</p>

<h1 align="center">VoiceKey</h1>

<p align="center"><b>Speak to Claude Code like you're texting a friend.</b><br>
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

![VoiceKey: press Option+Z, speak, and read (or hear) Claude's reply in a glass thread](docs/banner.png)

<p align="center"><img src="docs/thread.png" width="760" alt="Listening, Claude working, and the reply"></p>

<p align="center"><img src="docs/typing.png" width="400" alt="The thread with the typing box and the close button"></p>

## Why

Claude Code lives in a terminal. When you're reading docs, looking at a design, or walking around thinking, switching back to type a prompt breaks the flow. VoiceKey lets you speak to the session from wherever you are and read (or hear) the answer without leaving what you're doing.

## What it does

- **⌥ Z from anywhere.** Tap to start, tap again to send. Or hold, speak, and let go. <kbd>Esc</kbd> cancels. Change the shortcut in Settings.
- **Works where you run Claude.** Terminal, iTerm2, Ghostty (1.4 or later), VS Code and Cursor.
- **Pick which session hears you.** The menu-bar icon lists every Claude Code session you have open, by name. Your words go to the one you pick, or to the one you used last.
- **Replies as messages.** A small glass thread in the top-right corner shows what you said and Claude's answer, with a "thinking" pill naming the tool Claude is using. Scroll it to read back; it stays where you put it while new messages arrive, and an arrow takes you back to the newest.
- **Type when you can't speak.** Put the pointer on the thread and a box appears to type a message in, before or after you speak. <kbd>Return</kbd> sends it to the same session. The box steps aside while the microphone is on.
- **Out of your way.** The thread hides by itself when you're done. The ✕ closes it right away, and you can drag it anywhere on the screen. Drop it back near the corner and it snaps home.
- **Optional voice.** Turn on *Speak replies out loud* and replies are read in your Mac's voice, with the words lighting up as they're spoken. Off by default, every launch. <kbd>⌥ Z</kbd> or <kbd>Esc</kbd> stops it.
- **Safe typing.** VoiceKey won't type into a tab where Claude is asking you a question (so your words can't pick an answer by accident). It checks two ways: Claude Code's own "waiting for an answer" status, and what the tab shows. In Ghostty, VS Code and Cursor it can't see the screen, so it also waits while Claude is in the middle of a step. It won't type into a paused session, and strips a leading `!` or `/` so speech can't run a shell or slash command.
- **Private.** Speech recognition is Apple's on-device model. Audio never leaves your Mac, and the log keeps timings only, never your words.

## Install

With Homebrew:

```sh
brew trust jeremiah123-luma/tap
brew install --cask jeremiah123-luma/tap/voicekey
```

Then do step 3 below the first time you open it. Or by hand:

1. Download `VoiceKey-x.y.z-macOS.zip` from [Releases](../../releases/latest) and unzip it.
2. Drag **VoiceKey.app** into **Applications**.
3. Open it. This build isn't notarized by Apple yet, so the first time macOS will refuse. Go to **System Settings → Privacy & Security**, scroll down, and click **Open Anyway**. (Or run `xattr -dr com.apple.quarantine /Applications/VoiceKey.app` once.)
4. The setup window walks you through three permissions: the microphone, Apple's speech model, and typing into Terminal.
5. Start Claude Code (`claude`), press <kbd>⌥ Z</kbd>, and speak.

Using VS Code or Cursor? Open **Settings → Terminals** and click **Install** next to it. That adds the small VoiceKey Bridge extension, which is how VoiceKey types into the editor's terminal. iTerm2 and Ghostty need nothing extra: macOS asks once if VoiceKey may control them.

Turn on **Open at Login** in the menu if you want it there every time.

### Requirements

- macOS 26 (Tahoe) or later. VoiceKey uses Apple's new on-device `SpeechAnalyzer` and Liquid Glass.
- Claude Code, a recent version (VoiceKey reads its session list in `~/.claude/sessions`).
- Claude running in Terminal, iTerm2, Ghostty 1.4+, VS Code or Cursor (with the bridge). Other apps, like Warp, aren't supported yet. VoiceKey tells you when a session runs somewhere else and puts your words on the clipboard.

## Settings

The menu-bar menu has which session hears you, start listening, type a message, keep the conversation open, speak replies, microphone, and open at login.

**Settings…** (<kbd>⌘ ,</kbd> in the menu) has the shortcut (click it and press a new one), hold to speak, sending automatically after a pause, which terminals are ready, the rounded font, and word logging.

A few extras live in `defaults`:

| What | Command |
|---|---|
| Font of the thread (any installed family) | `defaults write com.jeremiahsleman.voicekey font "Instrument Sans"` |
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
- VoiceKey walks up from the Claude process to find the app that owns its terminal.
  - **Terminal and iTerm2:** AppleScript types into the tab whose tty matches the session. Claude Code reads a fast burst of typing as a paste, so VoiceKey presses Return on its own a moment later, checks the prompt, and presses it again if your words are still sitting there.
  - **Ghostty:** AppleScript finds the terminal by its folder (and title, if several share one), then sends the text and an Enter key.
  - **VS Code and Cursor:** the [VoiceKey Bridge](tools/vscode-bridge) extension listens on a socket only your user can open and types into the terminal whose shell started the session.
  - Where the screen can't be read, VoiceKey checks the transcript: it won't send while a tool call has no result yet, and it confirms your words arrived.
- Replies are read from the session's transcript (`~/.claude/projects/…/<session>.jsonl`) as it grows.
- It's one Swift file (`main.swift`), AppKit + SwiftUI, no dependencies.

## Build from source

```sh
git clone https://github.com/jeremiah123-luma/voicekey.git
cd voicekey
./build.sh install     # builds, runs the self-tests, installs to ~/Applications and opens it
```

`./build.sh` alone builds `dist/VoiceKey.app`; `./build.sh release` builds a universal app and zips it. Needs Xcode 26 command-line tools. `VoiceKey --selftest` runs the logic tests on their own.

## FAQ

**How do I talk to Claude Code with my voice on a Mac?**
Install VoiceKey, start Claude Code in your terminal (`claude`), press <kbd>⌥ Z</kbd>, speak, and press it again. Your words are typed into the session and sent; the reply appears in VoiceKey's thread.

**Can I type instead of speaking?**
Yes. Put the pointer on the thread, or choose **Type a message…** in the menu, and type in the box that appears. <kbd>Return</kbd> sends it to the session you picked, through the same safety checks as spoken words. <kbd>Esc</kbd> gives the keyboard back to the app you were in. Slash commands and `!` shell lines are not sent from there; type those in the terminal.

**How do I close the thread or move it?**
Click the ✕ that appears when the pointer is on it, or drag it somewhere else. It comes back when you press <kbd>⌥ Z</kbd> again, and when the reply you were waiting for is finished.

**Does Claude Code have voice input built in?**
Claude Code has its own dictation for the prompt you're typing in ([docs](https://code.claude.com/docs/en/voice-dictation)). VoiceKey works from any app, without switching to the terminal first, lets you pick which of several open sessions hears you, and shows (or reads) the reply where you are.

**Is my voice sent anywhere?**
No. Recognition runs on your Mac with Apple's on-device `SpeechAnalyzer`. VoiceKey has no server and no account. What you say goes only into the Claude Code session you picked, the same as if you had typed it.

**Can it approve a permission prompt by accident?**
It refuses to type while Claude Code is asking a question (it checks Claude Code's own "waiting" status and what the tab shows) and tells you to answer it first. It also strips a leading `!` or `/`, so speech can't run a shell or slash command.

**Which terminals work?**
Terminal, iTerm2, Ghostty 1.4 or later, VS Code and Cursor (with the bundled VoiceKey Bridge extension, installed from Settings). Not yet: Warp, and sessions inside tmux or screen.

**Does it work with several Claude Code sessions?**
Yes. The menu-bar menu lists every open session by name, with whether it's working, idle or asking you something, and which app it's in. Pick one, or let VoiceKey use the one you used last.

**Windows or Linux?**
Not yet. VoiceKey is a native macOS 26 app.

## Known limits

- Warp and other terminals aren't supported yet, and neither are sessions inside tmux or screen (the menu says so).
- In VS Code and Cursor, VoiceKey types into the editor's built-in terminal. Cursor's Agents window has no terminal, and Cursor has had less testing than VS Code.
- The bridge works in Restricted Mode, but not in remote windows (SSH, containers): Claude runs on another machine there.
- In Ghostty, two tabs in the same folder with the same title can't be told apart; VoiceKey says so and copies your words.
- English and the other languages Apple's on-device recognizer supports; it follows your Mac's language.
- If Claude Code is in vim mode and the prompt is in NORMAL mode, typed words are treated as vim keys.

## License

MIT. Built by Jeremiah Sleman, with Claude Code as a pair programmer.

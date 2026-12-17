# VoiceKey Bridge

Lets the [VoiceKey](https://github.com/jeremiah123-luma/voicekey) Mac app type what you say into the VS Code or Cursor terminal where Claude Code is running.

It opens a socket in `~/Library/Application Support/VoiceKey/bridge/` that only your user can use, and it only types into the terminal whose shell started the Claude session VoiceKey asks for. VoiceKey installs it for you from Settings → Terminals.

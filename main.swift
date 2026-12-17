// VoiceKey 2: talk to a Claude Code session from anywhere.
// Option+Z starts the microphone; Option+Z again stops it and sends what was said. The words are typed into the
// Terminal tab of the chosen Claude session as a normal prompt, so Claude answers in the terminal as usual.
// A small thread at the top right shows the words and Claude's reply as message bubbles.
// Nothing is spoken unless "Speak replies out loud" is switched on in the menu (off at every launch).
import AppKit
import AVFoundation
import Carbon.HIToolbox
import Combine
import CoreAudio
import Speech
import ServiceManagement
import SwiftUI

// MARK: - log

let home = FileManager.default.homeDirectoryForCurrentUser
let logURL = home.appendingPathComponent("Library/Logs/VoiceKey.log")
let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss.SSS"; return f }()
let logLock = NSLock()
/// The log never holds what you said or what Claude answered, only lengths and timings, unless you ask for it with
///   defaults write com.jeremiahsleman.voicekey logWords -bool true
var logWords: Bool { UserDefaults.standard.bool(forKey: "logWords") }
/// The language to listen in: the Mac's own when the on-device recognizer supports it, else US English.
var speechLocale = Locale(identifier: "en-US")
/// The hotkey as shown to people, like "⌥Z". Set in Settings.
var hotkeyLabel: String { UserDefaults.standard.string(forKey: "hotKeyLabel") ?? "⌥Z" }

func said(_ t: String) -> String { logWords ? t : "(\(t.count) characters)" }
/// One line to ~/Library/Logs/VoiceKey.log (kept under 1 MB).
func vlog(_ text: String) {
    logLock.lock(); defer { logLock.unlock() }
    let line = "\(stamp.string(from: Date())) \(text.prefix(600))\n"
    if let size = try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? Int, size > 1_000_000 { try? FileManager.default.removeItem(at: logURL) }
    if let h = try? FileHandle(forWritingTo: logURL) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.data(using: .utf8)!.write(to: logURL) }
}

// MARK: - Claude sessions (read from Claude Code's own registry, ~/.claude/sessions/<pid>.json)

/// Claude Code's folder. Apps opened from the Dock don't see shell variables, so CLAUDE_CONFIG_DIR can also be given with
///   defaults write com.jeremiahsleman.voicekey claudeDir /path/to/folder
let claudeDir: URL = {
    if let d = UserDefaults.standard.string(forKey: "claudeDir"), !d.isEmpty { return URL(fileURLWithPath: (d as NSString).expandingTildeInPath) }
    if let d = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !d.isEmpty { return URL(fileURLWithPath: d) }
    return home.appendingPathComponent(".claude")
}()

/// The app a Claude session runs in. VoiceKey can type into the first five.
enum Host: Equatable {
    case terminal, iterm, ghostty, vscode, cursor, other(String)
    var supported: Bool { if case .other = self { return false }; return true }
    var name: String {
        switch self {
        case .terminal: return "Terminal"
        case .iterm: return "iTerm2"
        case .ghostty: return "Ghostty"
        case .vscode: return "VS Code"
        case .cursor: return "Cursor"
        case .other(let n): return n.isEmpty ? "another app" : n
        }
    }
    /// From the path of a process that owns the session's terminal, if it is a terminal app.
    static func from(_ comm: String) -> Host? {
        let c = comm.lowercased()
        if c.contains("/terminal.app/") { return .terminal }
        if c.contains("/iterm.app/") || c.contains("/iterm2.app/") { return .iterm }
        if c.contains("/ghostty.app/") { return .ghostty }
        if c.contains("/cursor.app/") { return .cursor }
        if c.contains("/visual studio code") || c.contains("/code - insiders.app/") || c.contains("/vscodium.app/") || c.contains("/windsurf.app/") { return .vscode }
        if let r = comm.range(of: ".app/") {
            let app = (String(comm[..<r.lowerBound]) as NSString).lastPathComponent
            return .other(app)
        }
        return nil
    }
}

struct CSession: Equatable {
    var pid: Int32; let id: String, name: String, cwd: String, status: String
    let tty: String          // "/dev/ttys002", or "" when it has no terminal
    let foreground: Bool     // Claude is the program reading the keyboard in that tab
    let stopped: Bool        // paused with Ctrl+Z
    let updated: Double
    var host: Host = .terminal
    var shellPid: Int32 = 0  // the process that started Claude (its shell), used to find the VS Code terminal
    var deliverable: Bool { !tty.isEmpty && foreground && !stopped && host.supported }
    var folder: String { cwd == home.path ? "" : (cwd as NSString).lastPathComponent }
    var state: String {
        if stopped { return "paused (type fg in its tab)" }
        if !host.supported { return "in \(host.name), which VoiceKey can't type into" }
        if tty.isEmpty || !foreground { return "not reading the keyboard" }
        let where_ = host == .terminal ? "" : "  ·  \(host.name)"
        return (status == "busy" ? "working" : status == "waiting" ? "asking you something" : "idle") + where_
    }
}

typealias PTree = [Int32: (ppid: Int32, comm: String)]
/// Every process's parent and program path, from one ps call.
func processTree() -> PTree {
    var t: PTree = [:]
    for line in run("/bin/ps", ["-axo", "pid=,ppid=,comm="]).split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard f.count == 3, let pid = Int32(f[0]), let pp = Int32(f[1]) else { continue }
        t[pid] = (pp, String(f[2]))
    }
    return t
}
/// Walk up from Claude to the app that owns its terminal.
func hostOf(_ pid: Int32, _ tree: PTree) -> Host {
    var p = tree[pid]?.ppid ?? 0
    for _ in 0..<40 {
        guard p > 1, let n = tree[p] else { break }
        // a multiplexer between Claude and the app: the tab's tty is not Claude's, so the app can't be typed into
        let base = (n.comm.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent.lowercased()
        if ["screen", "tmux", "zellij", "abduco", "dtach", "mosh-client", "mosh-server", "ssh", "sshd"].contains(base) || base.hasPrefix("tmux:") { return .other(base.hasPrefix("tmux") ? "tmux" : base) }
        if let h = Host.from(n.comm) { return h }
        p = n.ppid
    }
    return .other("")
}

func run(_ path: String, _ args: [String]) -> String {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
    do { try p.run() } catch { return "" }
    let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return String(data: data, encoding: .utf8) ?? ""
}

typealias PState = (tty: String, stat: String, comm: String, args: String?)     // args only where a test supplies them
/// True for an interactive Claude Code chat. Newer versions say so in the session file (kind, entrypoint); for older
/// ones the command line is checked for the one-shot flags.
func chatSession(kind: String?, entrypoint: String?, args: () -> String) -> Bool {
    if let kind, kind != "interactive" { return false }
    if let entrypoint { return entrypoint == "cli" }
    let words = args().split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init)
    return !words.contains { $0 == "-p" || $0 == "--print" || $0.hasPrefix("--print=") || $0 == "--output-format" || $0 == "--input-format" }
}

/// pid -> (tty, stat, program) for the given pids, from one ps call. A pid that is gone is absent.
func processStates(_ pids: [Int32]) -> [Int32: PState] {
    guard !pids.isEmpty else { return [:] }
    var map: [Int32: PState] = [:]
    for line in run("/bin/ps", ["-o", "pid=,tty=,stat=,comm=", "-p", pids.map(String.init).joined(separator: ",")]).split(separator: "\n") {
        let f = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard f.count >= 4, let pid = Int32(f[0]) else { continue }
        map[pid] = (String(f[1]), String(f[2]), f[3].trimmingCharacters(in: .whitespaces), nil)
    }
    return map
}

/// Claude Code's process: the `claude` program (or a versioned copy of it), or node for npm installs. Not the Claude
/// desktop app or anything else that merely has "claude" in its path.
func isClaude(_ comm: String) -> Bool {
    let c = comm.trimmingCharacters(in: .whitespaces).lowercased()
    if c.contains(".app/") { return false }
    let base = (c as NSString).lastPathComponent
    return base == "claude" || base == "node" || c.contains("/claude/versions/")
}

/// A session name fit for one menu line and the thread header: one line, no invisible or direction characters, 60 at most.
func displayName(_ raw: String) -> String {
    var n = String(String.UnicodeScalarView(raw.unicodeScalars.map { u -> Unicode.Scalar in
        CharacterSet.controlCharacters.contains(u) || CharacterSet.newlines.contains(u) || u.properties.isWhitespace || (u.properties.generalCategory == .format && u.value != 0x200D) ? " " : u
    }))
    while n.contains("  ") { n = n.replacingOccurrences(of: "  ", with: " ") }
    n = n.trimmingCharacters(in: .whitespaces)
    if n.count > 60 { n = String(n.prefix(59)).trimmingCharacters(in: .whitespaces) + "…" }
    return n
}
func parseSession(_ data: Data, states: [Int32: PState], tree: PTree = [:]) -> CSession? {
    guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let pidN = j["pid"] as? Int, let pid = Int32(exactly: pidN), pid > 0, let id = j["sessionId"] as? String, !id.isEmpty else { return nil }
    // the pid must be alive AND still be Claude: a pid can be handed to another program after Claude exits
    guard let st = states[pid], isClaude(st.comm) else { return nil }
    // Only the chat you type into. A one-shot run (claude -p, the SDK) also writes a session file, but it does not read
    // the keyboard: words typed into its tab would be run by the shell as a command when it exits.
    guard chatSession(kind: j["kind"] as? String, entrypoint: j["entrypoint"] as? String, args: { st.args ?? run("/bin/ps", ["-o", "args=", "-p", String(pid)]) }) else { return nil }
    var name = (j["name"] as? String) ?? ""
    name = displayName(name)
    if name.isEmpty || (j["nameSource"] as? String) == "derived" { name = "New session" }
    let tty = st.tty.hasPrefix("tty") ? "/dev/" + st.tty : ""
    return CSession(pid: pid, id: id, name: name, cwd: (j["cwd"] as? String) ?? "", status: (j["status"] as? String) ?? "idle",
                    tty: tty, foreground: st.stat.contains("+"), stopped: st.stat.contains("T"), updated: (j["updatedAt"] as? Double) ?? 0,
                    host: tree.isEmpty ? .terminal : hostOf(pid, tree), shellPid: tree[pid]?.ppid ?? 0)
}

func scanSessions() -> [CSession] {
    let dir = claudeDir.appendingPathComponent("sessions")
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasSuffix(".json") }
    // only ordinary small files: a pipe, a device or a huge file in that folder must not hang or bloat the scan
    let datas = files.compactMap { f -> Data? in
        let path = dir.appendingPathComponent(f).path
        guard let at = try? FileManager.default.attributesOfItem(atPath: path), at[.type] as? FileAttributeType == .typeRegular,
              let size = at[.size] as? UInt64, size < 1_000_000 else { return nil }
        return FileManager.default.contents(atPath: path)
    }
    let states = processStates(files.compactMap { Int32($0.dropLast(5)) })
    let tree = processTree()
    return datas.compactMap { parseSession($0, states: states, tree: tree) }.sorted { ($0.deliverable ? 1 : 0, $0.updated) > ($1.deliverable ? 1 : 0, $1.updated) }
}

// MARK: - sending words to a session

/// What is safe to type into Claude's prompt: one line, no control characters, and no leading character that Claude Code
/// treats as a command ("!" runs a shell command, "/" a slash command, "#" writes memory, "@" opens a file picker).
func sanitize(_ raw: String) -> String {
    // every control, invisible or line-breaking character and every kind of space becomes one plain space
    // (the joiner inside emoji like 👨‍👩‍👧 is kept)
    var s = String(String.UnicodeScalarView(raw.unicodeScalars.map { u -> Unicode.Scalar in
        if u.value == 0x200D { return u }
        return CharacterSet.controlCharacters.contains(u) || CharacterSet.newlines.contains(u) || u.properties.isWhitespace || u.properties.generalCategory == .format ? " " : u
    }))
    while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
    s = String(s.prefix(4000))
    // nothing Claude Code reads as a command may lead, however many of them are stacked
    while let c = s.unicodeScalars.first, "!/#@&$\\-~`|;<> ".unicodeScalars.contains(c) || c.value == 0x200D { s.unicodeScalars.removeFirst() }
    while s.hasSuffix(" ") { s.removeLast() }
    return s
}

func appleScriptString(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }

enum Delivery: Equatable { case sent, paused, asking, inCommand, midStep, noTab, notAllowed, noBridge, ambiguous, gone, failed(String) }

/// True when the bottom of a Claude tab shows a question with choices (a permission prompt, a picker).
/// Typing there would not be a message: Return would pick whatever choice is highlighted.
func tabIsAsking(_ contents: String) -> Bool {
    var last = contents.split(separator: "\n", omittingEmptySubsequences: true).suffix(16).map(String.init)
    // Claude Code only draws its prompt box (two divider lines with "❯" between them) when it is waiting for a message.
    // With the box at the bottom, anything above it is history: an old question, or output that happens to say "(y/n)".
    let dividers = last.indices.filter { last[$0].trimmingCharacters(in: .whitespaces).hasPrefix("──") }
    if dividers.count >= 2 {
        let top = dividers[dividers.count - 2], bottom = dividers[dividers.count - 1]
        let first = top + 1 < bottom ? last[top + 1].trimmingCharacters(in: .whitespaces) : ""
        // What is inside the box is the person's own words (they may say "(y/n)" or "esc to cancel"): only what is
        // drawn under the box can still be a question.
        if first.hasPrefix("❯"), first.range(of: "^❯\\s*\\d+\\.\\s", options: .regularExpression) == nil { last = Array(last[bottom...]) }
    }
    let tail = last.joined(separator: "\n")
    let low = tail.lowercased()
    if ["esc to cancel", "enter to select", "enter to confirm", "(y/n)", "[y/n]", "do you want to proceed?"].contains(where: low.contains) { return true }
    let lines = tail.split(separator: "\n").map(String.init)
    guard let i = lines.lastIndex(where: { $0.range(of: "^\\s*❯\\s*\\d+\\.\\s", options: .regularExpression) != nil }) else { return false }
    return lines.indices.contains { $0 != i && abs($0 - i) <= 6 && lines[$0].range(of: "^\\s*\\d+\\.\\s", options: .regularExpression) != nil }
}

/// True when Claude's prompt box is in shell mode ("!" in place of "❯") or already starts with "/". Words typed after
/// that would run as a shell command or as a slash command's arguments, not arrive as a message.
func promptHoldsCommand(_ contents: String) -> Bool {
    let last = contents.split(separator: "\n", omittingEmptySubsequences: true).suffix(16).map { $0.trimmingCharacters(in: .whitespaces) }
    let dividers = last.indices.filter { last[$0].hasPrefix("──") }
    guard dividers.count >= 2 else { return false }
    let top = dividers[dividers.count - 2], bottom = dividers[dividers.count - 1]
    guard top + 1 < bottom else { return false }
    let first = last[top + 1]
    if first.hasPrefix("!") { return true }
    return first.hasPrefix("❯") && first.dropFirst().trimmingCharacters(in: .whitespaces).hasPrefix("/")
}

/// True for what a stray tap or a cough turns into: nothing but filler sounds or a lone letter. Sending it would only
/// start a pointless turn ("Only \"I\" came through").
func fillerOnly(_ text: String) -> Bool {
    let fillers: Set<String> = ["uh", "um", "umm", "uhm", "hmm", "hm", "mm", "mhm", "ah", "oh", "er", "erm", "eh", "i", "a", "the", "and", "so"]
    let words = text.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
    return words.isEmpty || (words.count <= 2 && words.allSatisfy(fillers.contains))
}

/// Asked again right before any text or Return goes in: the checks at the top of deliver can be seconds old by then
/// (macOS's permission question, a slow screen read). Nil means go ahead.
func notSafeNow(_ s: CSession) -> Delivery? {
    guard let st = processStates([s.pid])[s.pid], isClaude(st.comm) else { return .gone }
    guard st.stat.contains("+"), !st.stat.contains("T") else { return .paused }
    if sessionWaiting(s.pid) { return .asking }
    return nil
}

/// Why something typed into the card's box is not sent, or nil when it can go. VoiceKey sends messages, never commands:
/// a leading "/" or "!" would lose its meaning on the way (it is stripped like everything else that could run something),
/// so say so and leave the words in the box.
func typedRefusal(_ raw: String) -> String? {
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let first = text.split(separator: " ").first.map(String.init) ?? ""
    if first.range(of: "^/[A-Za-z][A-Za-z0-9_:-]*$", options: .regularExpression) != nil { return "Slash commands like \(first) only work typed in the terminal itself. VoiceKey sends messages, not commands." }
    if text.hasPrefix("!") { return "A line starting with ! runs a shell command, so VoiceKey won't send it. Type it in the terminal itself." }
    // anything else sanitize would strip from the front: say so, never send a changed message
    if let c = text.unicodeScalars.first, "/#@&$\\-~`|;<>".unicodeScalars.contains(c) { return "A message can't start with \(c) here, because Claude Code reads a leading symbol as a command. Put a word in front of it." }
    if text.count > 4000 { return "That is \(text.count) characters, and VoiceKey sends up to 4,000. Shorten it, or paste it in the terminal." }
    if sanitize(text).isEmpty { return "There is nothing in that to send as a message." }
    return nil
}

/// Types the text into the Terminal tab where that session runs, and presses Return.
/// The session is checked again first: if Claude is paused or gone, the tab is showing a shell, and typing there would run the words as a command.
func deliver(_ text: String, to s: CSession) -> Delivery {
    guard let st = processStates([s.pid])[s.pid], isClaude(st.comm) else { return .gone }
    guard st.stat.contains("+"), !st.stat.contains("T") else { return .paused }
    guard st.tty.hasPrefix("tty"), "/dev/" + st.tty == s.tty else { return .noTab }
    if sessionWaiting(s.pid) { return .asking }      // Claude Code says it is showing a question: Return would answer it
    switch s.host {
    case .terminal: break
    case .iterm: return deliverITerm(text, to: s)
    case .ghostty: return deliverGhostty(text, to: s)
    case .vscode, .cursor: return deliverBridge(text, to: s)
    case .other: return .noTab
    }
    // not allowed yet (or macOS is still showing its question): say so now instead of waiting behind the dialog
    var perm = automationPermission("com.apple.Terminal", ask: false)
    if perm == -1744 { perm = automationPermission("com.apple.Terminal", ask: true) }      // never asked: macOS asks now
    if perm == -1743 || perm == -1744 { return .notAllowed }
    // look at the bottom of the tab first. A slow or failed read never blocks sending (it is logged); a visible question does.
    let readSrc = """
    with timeout of 3 seconds
      tell application "Terminal"
        repeat with w in windows
          repeat with t in tabs of w
            if tty of t is \(appleScriptString(s.tty)) then
              set shown to history of t
              set n to count of paragraphs of shown
              set firstLine to n - 60
              if firstLine < 1 then set firstLine to 1
              set AppleScript's text item delimiters to linefeed
              set tailText to (paragraphs firstLine thru n of shown) as text
              set AppleScript's text item delimiters to ""
              return tailText
            end if
          end repeat
        end repeat
        return "notab"
      end tell
    end timeout
    """
    let t0 = Date(); var readErr: NSDictionary?
    let shownTail = NSAppleScript(source: readSrc)?.executeAndReturnError(&readErr).stringValue
    vlog("read tab tail: \(Int(Date().timeIntervalSince(t0) * 1000)) ms\(readErr == nil ? "" : " (failed, sending anyway)")")
    if let shownTail, shownTail != "notab", tabIsAsking(shownTail) { return .asking }
    if let shownTail, shownTail != "notab", promptHoldsCommand(shownTail) { return .inCommand }
    if readErr != nil, transcriptMidStep(s.id) { return .midStep }      // couldn't see the screen: don't type into a step that may be asking
    if let no = notSafeNow(s) { return no }
    let src = """
    with timeout of 8 seconds
      tell application "Terminal"
        repeat with w in windows
          repeat with t in tabs of w
            if tty of t is \(appleScriptString(s.tty)) then
              do script \(appleScriptString(text)) in t
              return "ok"
            end if
          end repeat
        end repeat
        return "notab"
      end tell
    end timeout
    """
    var err: NSDictionary?
    let out = NSAppleScript(source: src)?.executeAndReturnError(&err)
    if let err {
        let code = err[NSAppleScript.errorNumber] as? Int ?? 0
        vlog("deliver error \(code): \(err[NSAppleScript.errorMessage] ?? "")")
        if code == -1712 { return .failed("Terminal did not answer (is the screen locked?).") }
        return code == -1743 ? .notAllowed : .failed("\(err[NSAppleScript.errorMessage] ?? "error \(code)")")
    }
    guard out?.stringValue == "ok" else { return .noTab }
    // Claude Code treats a quick burst of typing as a paste, and then the Return that came with it is a new line, not "send".
    // Look at the prompt a moment later; while the words are still sitting in it, press Return again on its own.
    for attempt in 1...3 {
        Thread.sleep(forTimeInterval: attempt == 1 ? 0.4 : 0.6)
        guard notSafeNow(s) == nil, let shown = readTabTail(s.tty), inputStillPending(shown, text) else { break }
        vlog("words still in the prompt (attempt \(attempt)), pressing Return")
        pressReturn(s.tty)
    }
    return .sent
}

/// The last lines of what the Terminal tab on `tty` shows, or nil when it cannot be read.
func readTabTail(_ tty: String) -> String? {
    let src = """
    with timeout of 3 seconds
      tell application "Terminal"
        repeat with w in windows
          repeat with t in tabs of w
            if tty of t is \(appleScriptString(tty)) then
              set shown to history of t
              set n to count of paragraphs of shown
              set firstLine to n - 18
              if firstLine < 1 then set firstLine to 1
              set AppleScript's text item delimiters to linefeed
              set tailText to (paragraphs firstLine thru n of shown) as text
              set AppleScript's text item delimiters to ""
              return tailText
            end if
          end repeat
        end repeat
        return ""
      end tell
    end timeout
    """
    var e: NSDictionary?
    let r = NSAppleScript(source: src)?.executeAndReturnError(&e).stringValue
    return e == nil ? r : nil
}

/// One Return keypress in the tab, with nothing typed before it.
func pressReturn(_ tty: String) {
    let src = """
    with timeout of 3 seconds
      tell application "Terminal"
        repeat with w in windows
          repeat with t in tabs of w
            if tty of t is \(appleScriptString(tty)) then do script "" in t
          end repeat
        end repeat
      end tell
    end timeout
    """
    var e: NSDictionary?; NSAppleScript(source: src)?.executeAndReturnError(&e)
}

/// True when the words are still in Claude's prompt box, not sent. The box is what sits between Claude Code's last two
/// divider lines. A long message can be taller than what's read, and Claude Code shows a long paste as "[Pasted text #n]"
/// followed by only its end, so the box is matched on the end of the words, spaces ignored.
func inputStillPending(_ shown: String, _ text: String) -> Bool {
    if tabIsAsking(shown) { return false }      // a question repeats the command it asks about: never mistake that for the prompt box
    let lines = shown.split(separator: "\n", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
    let dividers = lines.indices.filter { lines[$0].hasPrefix("──") }
    guard let bottom = dividers.last else { return false }
    let top = dividers.dropLast().last.map { $0 + 1 } ?? 0
    guard top < bottom else { return false }
    let box = lines[top..<bottom].joined(separator: "")
    func squash(_ x: String) -> String { x.filter { !$0.isWhitespace } }
    let inBox = squash(box.hasPrefix("❯") ? String(box.dropFirst()) : box)
    guard !inBox.isEmpty else { return false }
    if inBox.contains("[Pastedtext") { return true }
    let end = squash(String(text.suffix(24))), start = squash(String(text.prefix(28)))
    return (!end.isEmpty && inBox.contains(end)) || (!start.isEmpty && inBox.contains(start))
}

/// Deliveries run one at a time, in order, off the main thread: macOS can hold the first one behind a permission dialog.
let deliveryQueue = DispatchQueue(label: "voicekey.deliver")
func deliverAsync(_ text: String, to s: CSession, done: @escaping (Delivery, Int) -> Void) {
    deliveryQueue.async {
        let t0 = Date(); let r = deliver(text, to: s); let ms = Int(Date().timeIntervalSince(t0) * 1000)
        DispatchQueue.main.async { done(r, ms) }
    }
}

// MARK: - other terminals

/// Runs AppleScript; returns its text result, or the error number.
func runAppleScript(_ src: String) -> (String?, Int) {
    var e: NSDictionary?
    let r = NSAppleScript(source: src)?.executeAndReturnError(&e)
    if let e { return (nil, e[NSAppleScript.errorNumber] as? Int ?? -1) }
    return (r?.stringValue, 0)
}
func scriptFailure(_ code: Int, _ app: String) -> Delivery {
    vlog("\(app) script error \(code)")
    if code == -1743 || code == -1744 { return .notAllowed }
    if code == -1712 { return .failed("\(app) did not answer (is the screen locked?).") }
    if code == -600 || code == -1728 { return .noTab }
    return .failed("\(app) answered with error \(code).")
}

/// iTerm2 sessions have a tty and their screen can be read, so iTerm2 works like Terminal.
func itermScript(_ tty: String, _ body: String) -> String {
    """
    with timeout of 5 seconds
      tell application id "com.googlecode.iterm2"
        repeat with w in windows
          repeat with t in tabs of w
            repeat with s in sessions of t
              if tty of s is \(appleScriptString(tty)) then
                tell s
                  \(body)
                end tell
                return "ok"
              end if
            end repeat
          end repeat
        end repeat
        return "notab"
      end tell
    end timeout
    """
}
func itermTail(_ tty: String) -> String? {
    let (r, code) = runAppleScript(itermScript(tty, "return contents"))
    guard code == 0, let r, r != "notab" else { return nil }
    return r.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).joined(separator: "\n")
}
func deliverITerm(_ text: String, to s: CSession) -> Delivery {
    var perm = automationPermission("com.googlecode.iterm2", ask: false)
    if perm == -1744 { perm = automationPermission("com.googlecode.iterm2", ask: true) }      // first time: macOS asks
    if perm == -1743 { return .notAllowed }
    let before = itermTail(s.tty)
    if let before, tabIsAsking(before) { return .asking }
    if let before, promptHoldsCommand(before) { return .inCommand }
    if let no = notSafeNow(s) { return no }
    let (r, code) = runAppleScript(itermScript(s.tty, "write text \(appleScriptString(text)) newline no"))
    if code != 0 { return scriptFailure(code, "iTerm2") }
    guard r == "ok" else { return .noTab }
    // Return on its own, a moment later, so Claude Code does not take it as part of a paste
    Thread.sleep(forTimeInterval: 0.3)
    // the same checks again before Return: a question that appeared in that moment would take Return as "Yes"
    if notSafeNow(s) != nil || (itermTail(s.tty).map(tabIsAsking) ?? false) {
        vlog("iTerm2: a question appeared before Return, leaving the words in the prompt"); return .sent
    }
    _ = runAppleScript(itermScript(s.tty, "write text \"\""))
    for attempt in 1...2 {
        Thread.sleep(forTimeInterval: 0.5)
        guard notSafeNow(s) == nil, let shown = itermTail(s.tty), inputStillPending(shown, text) else { break }
        vlog("iTerm2: words still in the prompt (attempt \(attempt)), pressing Return")
        _ = runAppleScript(itermScript(s.tty, "write text \"\""))
    }
    return .sent
}

/// Ghostty 1.4 and later: text and keys go to the terminal whose tty is this session's. Older versions give no tty, and VoiceKey
/// won't guess a tab from its folder or title. Ghostty can't show what's on screen.
func ghosttyRows() -> ([[String]], Int) {
    func list(_ withTTY: Bool) -> (String?, Int) {
        runAppleScript("""
        with timeout of 5 seconds
          tell application id "com.mitchellh.ghostty"
            set out to ""
            repeat with w in windows
              repeat with tb in tabs of w
                repeat with t in terminals of tb
                  set out to out & (id of t as text) & (character id 9) & \(withTTY ? "(tty of t as text)" : "\"\"") & (character id 9) & (working directory of t as text) & (character id 9) & (name of t as text) & (character id 10)
                end repeat
              end repeat
            end repeat
            return out
          end tell
        end timeout
        """)
    }
    var (r, code) = list(true)
    if code == -1728 || code == -1708 || code == -2753 { (r, code) = list(false) }      // no tty property before Ghostty 1.4
    let rows = (r ?? "").split(separator: "\n").map { $0.components(separatedBy: "\t") }.filter { $0.count >= 4 }
    return (rows, code)
}
func deliverGhostty(_ text: String, to s: CSession) -> Delivery {
    var perm = automationPermission("com.mitchellh.ghostty", ask: false)
    if perm == -1744 { perm = automationPermission("com.mitchellh.ghostty", ask: true) }      // first time: macOS asks
    if perm == -1743 { return .notAllowed }
    if transcriptMidStep(s.id) { return .midStep }
    let (rows, code) = ghosttyRows()
    if code != 0 { return scriptFailure(code, "Ghostty") }
    vlog("Ghostty terminals: \(rows.count)")
    guard let tid = pickGhosttyTerminal(rows, tty: s.tty, cwd: s.cwd, name: s.name) else {
        if !rows.isEmpty, rows.allSatisfy({ $0[1].isEmpty }) { return .failed("Update Ghostty to 1.4 or later: older versions don't say which tab is which, and VoiceKey won't guess.") }
        return .noTab
    }
    let ref = "(first terminal whose id is \(appleScriptString(tid)))"
    func tell(_ cmd: String) -> Int { runAppleScript("with timeout of 5 seconds\ntell application id \"com.mitchellh.ghostty\" to \(cmd) to \(ref)\nend timeout").1 }
    if let no = notSafeNow(s) { return no }
    if transcriptMidStep(s.id) { return .midStep }
    let c = tell("input text \(appleScriptString(text))")
    if c != 0 { return scriptFailure(c, "Ghostty") }
    Thread.sleep(forTimeInterval: 0.25)
    if notSafeNow(s) != nil || transcriptMidStep(s.id) { vlog("Ghostty: Claude changed state before Return, leaving the words in the prompt"); return .sent }
    _ = tell("send key \"enter\"")
    confirmSent(s, text) { _ = tell("send key \"enter\"") }
    return .sent
}
/// Rows are (id, tty, folder, title). The tty decides when Ghostty gives one; otherwise one terminal in the folder,
/// or the one whose title has the session name. Nil when none or several fit.
func pickGhosttyTerminal(_ rows: [[String]], tty: String, cwd: String, name: String) -> String? {
    let rows = rows.filter { $0.count >= 4 }
    // Only the tty is certain. Matching by folder or title can land on a plain shell in the same folder, where the words
    // would run as a command, so without a tty (Ghostty before 1.4) VoiceKey does not guess.
    guard !tty.isEmpty, let r = rows.first(where: { !$0[1].isEmpty && ($0[1] == tty || "/dev/" + $0[1] == tty) }) else { return nil }
    return r[0]
}

/// VS Code and Cursor: a small extension (VoiceKey Bridge) listens on a socket in VoiceKey's folder and types into
/// the terminal whose shell started this Claude session.
let bridgeVersion = "1.0.1"      // the VoiceKey Bridge packed into this app (build.sh checks it against tools/vscode-bridge/package.json)
let bridgeDir = home.appendingPathComponent("Library/Application Support/VoiceKey/bridge")
func bridgeCall(_ sock: String, _ req: [String: Any], timeout: Int = 2) -> [String: Any]? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var tv = timeval(tv_sec: timeout, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
    let path = Array(sock.utf8)
    guard path.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in for (i, b) in path.enumerated() { raw[i] = b }; raw[path.count] = 0 }
    let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
    guard ok == 0 else {
        if errno == ECONNREFUSED || errno == ENOENT { try? FileManager.default.removeItem(atPath: sock) }   // a window that closed
        return nil
    }
    guard var data = try? JSONSerialization.data(withJSONObject: req) else { return nil }
    data.append(10)
    let wrote = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, data.count) }
    guard wrote == data.count else { return nil }
    var buf = [UInt8](repeating: 0, count: 4096), got = Data()
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n <= 0 { break }
        got.append(contentsOf: buf[0..<n])
        if got.contains(10) || got.count > 65_536 { break }
    }
    return try? JSONSerialization.jsonObject(with: got) as? [String: Any]
}
func bridgeSockets() -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: bridgeDir.path)) ?? []).filter { $0.hasSuffix(".sock") }.map { bridgeDir.appendingPathComponent($0).path }
}
func deliverBridge(_ text: String, to s: CSession) -> Delivery {
    let pids = [s.shellPid, s.pid].filter { $0 > 0 }.map { Int($0) }
    var mine: String?
    for sk in bridgeSockets() where bridgeCall(sk, ["op": "find", "pids": pids])?["ok"] as? Bool == true { mine = sk; break }
    guard let sk = mine else { return .noBridge }
    if transcriptMidStep(s.id) { return .midStep }
    if let no = notSafeNow(s) { return no }
    guard bridgeCall(sk, ["op": "type", "pids": pids, "text": text])?["ok"] as? Bool == true else { return .failed("\(s.host.name) did not answer.") }
    Thread.sleep(forTimeInterval: 0.3)
    if notSafeNow(s) != nil || transcriptMidStep(s.id) { vlog("\(s.host.name): Claude changed state before Return, leaving the words in the prompt"); return .sent }
    _ = bridgeCall(sk, ["op": "enter", "pids": pids])
    confirmSent(s, text) { _ = bridgeCall(sk, ["op": "enter", "pids": pids]) }
    return .sent
}

/// The last part of a session's transcript.
func transcriptTail(_ id: String, bytes: UInt64 = 200_000) -> String? {
    guard let url = transcriptURL(id), let fh = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? fh.close() }
    let size = (try? fh.seekToEnd()) ?? 0
    try? fh.seek(toOffset: size > bytes ? size - bytes : 0)
    return String(data: fh.readDataToEndOfFile(), encoding: .utf8)
}
/// True when Claude started a tool and has no result for it yet: it is running a step, or asking you whether it may.
/// In a terminal VoiceKey can't see, that is when Return could answer a question, so nothing is typed.
func transcriptMidStep(_ id: String) -> Bool {
    guard let txt = transcriptTail(id, bytes: 2_000_000) else { return false }
    return openToolUses(txt)
}
/// Matched as text, not line by line: one transcript line can be megabytes (a screenshot), and the tail may start inside it.
/// Only tool calls after the last finished turn or typed prompt count: a resumed session can repeat old calls whose results
/// sit earlier in the file, out of the part read.
func openToolUses(_ txt: String) -> Bool {
    let ns = txt as NSString, all = NSRange(location: 0, length: ns.length)
    func matches(_ pattern: String) -> [NSTextCheckingResult] {
        (try? NSRegularExpression(pattern: pattern))?.matches(in: txt, range: all) ?? []
    }
    let boundary = (matches(#""stop_reason"\s*:\s*"(end_turn|refusal|stop_sequence|max_tokens)""#)
                  + matches(#""role"\s*:\s*"user"\s*,\s*"content"\s*:\s*("|\[\s*\{\s*"type"\s*:\s*"text")"#))
        .map { $0.range.location }.max() ?? -1
    let answered = Set(matches(#""tool_use_id"\s*:\s*"([^"]+)""#).map { ns.substring(with: $0.range(at: 1)) })
    return matches(#""type"\s*:\s*"tool_use"\s*,\s*"id"\s*:\s*"([^"]+)""#)
        .contains { $0.range.location > boundary && !answered.contains(ns.substring(with: $0.range(at: 1))) }
}
/// The start of the words as the transcript (JSON) stores them: quotes and backslashes escaped.
func probe(_ text: String) -> String {
    String(text.prefix(30)).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
}
/// Claude Code's own word for it: "waiting" while it shows a permission question or a picker (waitingFor says which).
/// A session file caught half-written (it is rewritten the moment the status flips) counts as waiting: safe side.
func sessionWaiting(_ pid: Int32) -> Bool {
    for i in 0..<3 {
        if let st = readSessionStatus(pid) { return st == "waiting" }
        if i < 2 { Thread.sleep(forTimeInterval: 0.05) }
    }
    vlog("session file for \(pid) unreadable, treating it as asking")
    return true
}
func sessionStatus(_ pid: Int32) -> String { readSessionStatus(pid) ?? "" }
/// Nil when the file can't be read or parsed; "" when it has no status field (older Claude Code).
func readSessionStatus(_ pid: Int32) -> String? {
    guard let d = FileManager.default.contents(atPath: claudeDir.appendingPathComponent("sessions/\(pid).json").path), d.count < 1_000_000,
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return j["status"] as? String ?? ""
}
func sessionBusy(_ pid: Int32) -> Bool {
    guard let d = try? Data(contentsOf: claudeDir.appendingPathComponent("sessions/\(pid).json")),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return false }
    return j["status"] as? String == "busy"
}
/// Where the screen can't be read: wait for the words to show up in the transcript; if they don't and Claude is idle, press Return again.
func confirmSent(_ s: CSession, _ text: String, pressAgain: () -> Void) {
    let p = probe(text)
    for attempt in 1...2 {
        Thread.sleep(forTimeInterval: 1.0)
        if transcriptTail(s.id, bytes: 64_000)?.contains(p) == true || sessionBusy(s.pid) { return }
        if sessionWaiting(s.pid) || transcriptMidStep(s.id) { return }      // a question came up: Return would answer it
        vlog("\(s.host.name): words not in the transcript yet (attempt \(attempt)), pressing Return")
        pressAgain()
    }
}

enum BridgeState { case missing, old, current }
/// From the editor's extension folder names ("jeremiahsleman.voicekey-bridge-1.0.0"): is the bridge there, and is it this app's version?
func bridgeState(_ folders: [String]) -> BridgeState {
    let mine = folders.filter { $0.hasPrefix("jeremiahsleman.voicekey-bridge") }
    if mine.isEmpty { return .missing }
    return mine.contains { $0.hasSuffix("-" + bridgeVersion) || $0.contains("-" + bridgeVersion + "-") } ? .current : .old
}
/// Install the VoiceKey Bridge extension into VS Code or Cursor with their own command-line tool.
func installBridge(_ host: Host) -> String {
    let ids = host == .cursor ? ["com.todesktop.230313mzl4w4u92"] : ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.exafunction.windsurf"]
    guard let vsix = Bundle.main.url(forResource: "voicekey-bridge", withExtension: "vsix") else { return "The bridge isn't inside this copy of VoiceKey." }
    for id in ids {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { continue }
        let bin = app.appendingPathComponent("Contents/Resources/app/bin")
        let cli = ((try? FileManager.default.contentsOfDirectory(atPath: bin.path)) ?? []).first { !$0.contains(".") && $0 != "node" }
        guard let cli else { continue }
        let out = run(bin.appendingPathComponent(cli).path, ["--install-extension", vsix.path, "--force"])
        vlog("bridge install into \(app.lastPathComponent): \(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        return out.lowercased().contains("success") || out.lowercased().contains("installed") ? "Installed in \(app.deletingPathExtension().lastPathComponent)." : "Couldn't install: \(out.prefix(120))"
    }
    return "\(host.name) wasn't found in Applications."
}
func appInstalled(_ bundle: String) -> Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) != nil }

/// Ask macOS, once, to let VoiceKey type into Terminal, so the question appears at launch and not in the middle of a sentence.
/// Returns noErr when allowed, -1743 when refused, -600 when Terminal is not running (nothing to ask yet).
func terminalPermission(ask: Bool) -> OSStatus { automationPermission("com.apple.Terminal", ask: ask) }
func automationPermission(_ bundle: String, ask: Bool) -> OSStatus {
    guard let d = NSAppleEventDescriptor(bundleIdentifier: bundle).aeDesc else { return -1 }
    return AEDeterminePermissionToAutomateTarget(d, typeWildCard, typeWildCard, ask)
}

// MARK: - reading Claude's replies from the session's transcript

func transcriptURL(_ id: String) -> URL? {
    let root = claudeDir.appendingPathComponent("projects")
    for d in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] {
        let f = root.appendingPathComponent(d).appendingPathComponent("\(id).jsonl")
        if FileManager.default.fileExists(atPath: f.path) { return f }
    }
    return nil
}

enum Line: Equatable { case me(String), claude(String), tool(String) }

/// One transcript line -> what it adds to the thread (the user's prompt, Claude's text, or the name of a tool Claude started).
func parseTranscriptLine(_ line: Substring) -> [Line] {
    guard line.contains("\"type\":\"assistant\"") || line.contains("\"type\":\"user\""),
          let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let type = j["type"] as? String,
          j["isSidechain"] as? Bool != true, j["isMeta"] as? Bool != true, let msg = j["message"] as? [String: Any] else { return [] }
    if type == "assistant" {
        return ((msg["content"] as? [[String: Any]]) ?? []).compactMap { c -> Line? in
            switch c["type"] as? String {
            case "text": let t = (c["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : .claude(t)
            case "tool_use": return .tool(c["name"] as? String ?? "tool")
            default: return nil
            }
        }
    }
    guard type == "user" else { return [] }
    var text = ""
    if let s = msg["content"] as? String { text = s }
    else if let parts = msg["content"] as? [[String: Any]] {
        if parts.contains(where: { $0["type"] as? String == "tool_result" }) { return [] }
        text = parts.compactMap { $0["text"] as? String }.joined(separator: " ")
    }
    // a long message is stored wrapped in a <pasted_content id="…"> tag: the words inside are still the user's
    text = text.replacingOccurrences(of: "</?pasted_content[^>]*>", with: " ", options: .regularExpression)
    text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    // hook output, pasted command wrappers and summaries are not something the user said
    if text.isEmpty || text.hasPrefix("<") || text.hasPrefix("Stop hook") || text.hasPrefix("This session is being continued") || text.hasPrefix("[Request interrupted") { return [] }
    return [.me(text)]
}

/// True when a prompt in the transcript is (or contains) the words that were sent. Spaces are ignored: a long message
/// comes back with its own line breaks.
func echoMatches(_ shown: String, sent: String) -> Bool {
    func squash(_ x: String) -> String { x.filter { !$0.isWhitespace } }
    let want = squash(String(sent.prefix(40)))
    return !want.isEmpty && squash(shown).contains(want)
}

/// Follows one transcript file from a byte offset, handing back whole new lines.
final class Tail {
    let url: URL
    var offset: UInt64
    var partial = Data()
    var dropFirst = false        // started mid-line: the first piece is not a whole line
    init(url: URL, fromEnd: Bool, back: UInt64 = 0) {
        self.url = url
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        offset = fromEnd ? (size > back ? size - back : 0) : 0
        dropFirst = back > 0 && offset > 0
    }
    func read() -> [Line] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        if size < offset { offset = 0; partial = Data(); dropFirst = false }     // the file was replaced
        guard size > offset else { return [] }
        try? h.seek(toOffset: offset)
        let data = (try? h.read(upToCount: Int(min(size - offset, 8_000_000)))) ?? Data()
        offset += UInt64(data.count)
        var buf = Data(partial + data)
        partial = Data()
        guard let lastNL = buf.lastIndex(of: 10) else { partial = buf; return [] }
        if lastNL < buf.count - 1 { partial = Data(buf[(lastNL + 1)...]) }
        buf = Data(buf[..<lastNL])
        var lines = String(decoding: buf, as: UTF8.self).split(separator: "\n")
        if dropFirst { dropFirst = false; if !lines.isEmpty { lines.removeFirst() } }
        return lines.flatMap(parseTranscriptLine)
    }
}

/// Text fit to be read aloud or shown small: no code blocks, headings, tables or link syntax.
/// What a reply bubble shows, and (with the markdown taken out) exactly what is read aloud, so the read-along lines up.
func replyText(_ md: String) -> String { plain(md, limit: 1600) }
func markdownShown(_ t: String) -> AttributedString {
    (try? AttributedString(markdown: t, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(t)
}
func speechText(_ md: String) -> String { String(markdownShown(replyText(md)).characters) }

func plain(_ md: String, limit: Int) -> String {
    var out: [String] = []; var inCode = false
    for raw in md.components(separatedBy: "\n") {
        var l = raw.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("```") { inCode.toggle(); continue }
        if inCode || l.hasPrefix("|") { continue }
        while l.hasPrefix("#") { l.removeFirst() }
        out.append(l.trimmingCharacters(in: .whitespaces))
    }
    var s = out.joined(separator: "\n")
    while s.contains("\n\n\n") { s = s.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
    s = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.count > limit { s = String(s.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines) + "…" }
    return s
}

// MARK: - speech recognition (Apple's on-device recognizer)

/// One stretch of listening. Feed it audio; it reports the words so far, and `finish` returns everything that was said.
final class Listen {
    var onWords: ((_ done: String, _ tentative: String) -> Void)?      // main thread
    private(set) var done = ""          // sentences the recognizer has settled
    private(set) var tentative = ""     // the part still changing
    private var cont: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzer: SpeechAnalyzer?
    private var results: Task<Void, Never>?
    private var converter: AVAudioConverter?
    private var target: AVAudioFormat?
    private var early: [AVAudioPCMBuffer] = []     // audio that arrived before the recognizer was ready
    private var closed = false
    private let lock = NSLock()
    private(set) var peak: Float = 0
    private(set) var top: Float = 0         // loudest sample of the whole listen
    private(set) var buffers = 0
    private(set) var inFormat = ""
    var text: String { (done + " " + tentative).trimmingCharacters(in: .whitespaces) }
    /// The microphone was swapped mid-listen: start the silence check over.
    func resetLevels() { lock.lock(); buffers = 0; top = 0; peak = 0; converter = nil; lock.unlock() }

    func begin() async -> Bool {
        let transcriber = SpeechTranscriber(locale: speechLocale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { vlog("no speech model format (model not installed?)"); return false }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        results = Task { [weak self] in
            do {
                for try await r in transcriber.results {
                    let t = String(r.text.characters); let final = r.isFinal
                    if logWords { vlog("recognizer \(final ? "final" : "volatile") @\(String(format: "%.2f", r.range.start.seconds))–\(String(format: "%.2f", r.range.end.seconds)) s: \(t)") }
                    await MainActor.run {
                        guard let self else { return }
                        if final { self.done = (self.done + " " + t).trimmingCharacters(in: .whitespaces); self.tentative = "" } else { self.tentative = t.trimmingCharacters(in: .whitespaces) }
                        self.onWords?(self.done, self.tentative)
                    }
                }
            } catch { vlog("recognizer error: \(error.localizedDescription)") }
        }
        do { try await analyzer.start(inputSequence: stream) } catch { vlog("analyzer start failed: \(error.localizedDescription)"); return false }
        lock.lock(); self.analyzer = analyzer; self.cont = cont; self.target = format
        let waiting = early; early = []; let wasClosed = closed
        if !wasClosed { waiting.forEach(push) }      // under the lock, so newer audio can't get ahead of the early buffers
        lock.unlock()
        if wasClosed { cont.finish(); return true }       // stopped before the recognizer was ready: nothing to keep running
        return true
    }

    /// Called from the audio thread with microphone audio in any format.
    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        buffers += 1; if buffers == 1 { inFormat = "\(buffer.format.sampleRate) Hz \(buffer.format.channelCount) ch" }
        if let ch = buffer.floatChannelData?[0] { var p: Float = 0; for i in 0..<Int(buffer.frameLength) { p = max(p, abs(ch[i])) }; peak = max(peak * 0.9, p); top = max(top, p) }
        guard cont != nil, target != nil else { if early.count < 600 { early.append(buffer) }; return }
        push(buffer)
    }
    /// Converts and hands one buffer to the recognizer. The lock must be held.
    private func push(_ buffer: AVAudioPCMBuffer) {
        guard let cont, let target else { return }
        if buffer.format == target { cont.yield(AnalyzerInput(buffer: buffer)); return }
        if converter == nil || converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: target) }
        guard let converter else { return }
        let cap = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return }
        var used = false; var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if used { status.pointee = .noDataNow; return nil }
            used = true; status.pointee = .haveData; return buffer
        }
        if err == nil, out.frameLength > 0 { cont.yield(AnalyzerInput(buffer: out)) }
    }

    /// No more audio: the recognizer settles the last words at once (no wait for silence) and the full text comes back.
    func finish() async -> String {
        // if the hotkey was pressed twice quickly, the recognizer may still be starting: give it a moment to take the early audio
        for _ in 0..<40 { lock.lock(); let ready = cont != nil; lock.unlock(); if ready { break }; try? await Task.sleep(nanoseconds: 50_000_000) }
        lock.lock(); let cont = self.cont; let analyzer = self.analyzer; self.cont = nil; closed = true; lock.unlock()
        cont?.finish()
        let results = self.results
        // whichever comes first: the recognizer settles the last words, or three seconds pass. Never wait on it alone.
        let (gate, gateCont) = AsyncStream<Void>.makeStream()
        Task { try? await analyzer?.finalizeAndFinishThroughEndOfInput(); _ = await results?.value; gateCont.yield(); gateCont.finish() }
        Task { try? await Task.sleep(nanoseconds: 3_000_000_000); gateCont.yield(); gateCont.finish() }
        for await _ in gate { break }
        results?.cancel()
        return await MainActor.run { self.text }
    }
}

struct InputDevice: Equatable { let id: AudioDeviceID; let name: String; let uid: String; let builtIn: Bool }

/// The Mac's microphones (devices with an input stream), without virtual loopback drivers.
func inputDevices() -> [InputDevice] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
    func string(_ id: AudioDeviceID, _ sel: AudioObjectPropertySelector) -> String {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var v: Unmanaged<CFString>?; var n = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr, let v else { return "" }
        return v.takeRetainedValue() as String
    }
    return ids.compactMap { id in
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        var n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr, n > 0 else { return nil }
        var t: UInt32 = 0; var tn = UInt32(MemoryLayout<UInt32>.size)
        var ta = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(id, &ta, 0, nil, &tn, &t)
        if t == kAudioDeviceTransportTypeVirtual || t == kAudioDeviceTransportTypeAggregate { return nil }
        let name = string(id, kAudioObjectPropertyName); if name.isEmpty { return nil }
        return InputDevice(id: id, name: name, uid: string(id, kAudioDevicePropertyDeviceUID), builtIn: t == kAudioDeviceTransportTypeBuiltIn)
    }
}

/// The Mac's current input (what "Automatic" uses), so a message can name it.
func systemInputDevice() -> InputDevice? {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var id = AudioDeviceID(0); var n = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &n, &id) == noErr else { return nil }
    return inputDevices().first { $0.id == id }
}

/// The microphone. Off until `start`; `stop` releases it so the orange dot goes away.
final class Mic {
    private var engine: AVAudioEngine?
    private(set) var running = false
    var engineRunning: Bool { engine?.isRunning ?? false }
    private(set) var device: InputDevice?       // nil = the system's input
    /// `device` nil uses whatever input the Mac is set to.
    func start(into listen: Listen, device: InputDevice?) throws {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if let device, let unit = input.audioUnit {
            var id = device.id
            let st = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if st != noErr { throw NSError(domain: "VoiceKey", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "Could not switch to \(device.name)"]) }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw NSError(domain: "VoiceKey", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone found"]) }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { buf, _ in listen.feed(buf) }
        engine.prepare(); try engine.start()
        self.engine = engine; self.device = device; running = true
        // AirPods connecting or the input being changed stops the engine: the app starts it again
        change = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in self?.onChange?() }
    }
    var onChange: (() -> Void)?
    private var change: NSObjectProtocol?
    func stop() {
        if let change { NotificationCenter.default.removeObserver(change) }; change = nil
        guard running, let engine else { return }; engine.inputNode.removeTap(onBus: 0); engine.stop(); self.engine = nil; running = false
    }
}


/// The VoiceKey mark for the menu bar: a speech bubble with five waveform bars cut out of it.
/// Black template image normally (macOS tints it), red while listening.
func menuGlyph(listening: Bool) -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        let bubble = NSBezierPath(ovalIn: NSRect(x: 1.2, y: 4.2, width: 15.6, height: 12.3))
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: 3.6, y: 6.8)); tail.line(to: NSPoint(x: 1.4, y: 1.6)); tail.line(to: NSPoint(x: 7.4, y: 4.9)); tail.close()
        (listening ? NSColor.systemRed : NSColor.black).setFill()
        bubble.fill(); tail.fill()
        NSGraphicsContext.current?.compositingOperation = .destinationOut
        let xs: [CGFloat] = [5.0, 7.0, 9.0, 11.0, 13.0], hs: [CGFloat] = [2.6, 4.8, 6.6, 4.8, 2.6]
        for (x, h) in zip(xs, hs) {
            NSBezierPath(roundedRect: NSRect(x: x - 0.65, y: 10.35 - h / 2, width: 1.3, height: h), xRadius: 0.65, yRadius: 0.65).fill()
        }
        return true
    }
    img.isTemplate = !listening
    img.accessibilityDescription = "VoiceKey"
    return img
}

// MARK: - the thread at the top right

/// The thread's typeface: "" is the system font, "rounded" its rounded cut, anything else an installed family.
/// Change it with: defaults write com.jeremiahsleman.voicekey font "Instrument Sans"
var threadFont = UserDefaults.standard.string(forKey: "font") ?? ""
func tf(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
    switch threadFont {
    case "": return .system(size: size, weight: weight)
    case "rounded": return .system(size: size, weight: weight, design: .rounded)
    default: return Font.custom(threadFont, size: size).weight(weight)
    }
}

struct Msg: Identifiable, Equatable {
    enum Role { case me, claude }
    enum State { case live, sending, sent, failed }
    let id = UUID()
    var role: Role
    var text: String
    var state: State = .sent
}

final class Chat: ObservableObject {
    @Published var msgs: [Msg] = []
    @Published var header = ""             // "LISTENING → name"
    @Published var headerColor = Color.secondary
    @Published var listening = false       // the wave in the header
    @Published var working = false         // Claude is busy: thinking dots
    @Published var activity = ""           // "Bash", "Read"… what Claude is doing
    @Published var note = ""               // one-line notice (errors, session picked)
    @Published var pinned = false
    @Published var shown = false           // drives the open / close motion
    @Published var sentPulse = 0           // each send sweeps a light around the edge once
    @Published var speakingID: UUID?       // the reply being read aloud
    @Published var spokenUpTo = 0          // characters of it already read
    @Published var hover = false           // the pointer is over the card: the typing box and the close button appear
    @Published var draft = ""              // what has been typed into the box and not sent yet
    @Published var typing = false          // the typing box has the keyboard
    @Published var canType = true          // false when no session can take a message
    @Published var toName = ""             // the session a typed message goes to
    @Published var focusRequest = 0        // bumped to put the keyboard into the typing box
    @Published var jumpRequest = 0         // bumped to scroll back down to the newest message
    @Published var atBottom = true         // the thread is scrolled all the way down (new messages follow only then)
    @Published var unseen = 0              // messages that arrived while scrolled up
    @Published var atTop = true            // …and all the way up (the edges fade where there is more to read)
    var boxFrame = CGRect.zero             // where the typing box sits in the panel
    var scrollY: CGFloat = 0               // for tests: how far the thread is scrolled
    var scrollMax: CGFloat = 0
    var onSend: (String) -> Void = { _ in }
    var onClose: () -> Void = {}
    var onFocus: (Bool) -> Void = { _ in }
    var flat = false                       // solid background, for rendering the thread to a picture
    let meter = Meter()
    func trim() { if msgs.count > 60 { msgs.removeFirst(msgs.count - 60) } }
    /// The typing box shows when the pointer is on the card, or it is in use. Never while the microphone is on.
    /// Only while the pointer is on the card (or the keyboard is in the box). A draft is kept, out of sight, until then.
    var boxShown: Bool { !listening && (hover || typing) }
}

/// The microphone level. Kept apart from Chat so ten updates a second redraw only the wave, not the whole thread.
final class Meter: ObservableObject { @Published var level: CGFloat = 0 }

/// A line that moves like a voice: flat when quiet, taller the louder the microphone hears.
struct Wave: View {
    @ObservedObject var meter: Meter
    var color: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { tl in
            Canvas { ctx, size in
                let t = tl.date.timeIntervalSinceReferenceDate
                let amp = 1.2 + Double(min(meter.level, 1)) * Double(size.height / 2 - 1.5)
                func line(_ phase: Double, _ freq: Double, _ scale: Double) -> Path {
                    var p = Path()
                    for x in stride(from: 0.0, through: Double(size.width), by: 1.5) {
                        let u = x / Double(size.width)
                        let envelope = sin(u * .pi)                          // pinned at both ends
                        let y = Double(size.height) / 2 + sin(u * freq * .pi * 2 + t * phase) * amp * envelope * scale
                        if x == 0 { p.move(to: CGPoint(x: x, y: y)) } else { p.addLine(to: CGPoint(x: x, y: y)) }
                    }
                    return p
                }
                ctx.stroke(line(-5.2, 1.6, 0.55), with: .color(color.opacity(0.35)), lineWidth: 1)
                ctx.stroke(line(4.1, 1.15, 1), with: .color(color), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
            }
        }
        .frame(width: 54, height: 16)
    }
}

/// Three dots rising one after another, like a small wave.
struct Dots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    let s = sin(t * 5.2 - Double(i) * 0.95)
                    Circle().fill(Color.primary.opacity(0.42 + 0.3 * max(0, s))).frame(width: 5.5, height: 5.5).offset(y: -2.6 * max(0, s))
                }
            }
        }
        .frame(height: 12)
    }
}

/// Lays words out like text, so each word can arrive with its own motion.
struct Flow: Layout {
    var spacing: CGFloat = 4.2
    var lineSpacing: CGFloat = 3
    func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, lineH: CGFloat = 0, maxX: CGFloat = 0
        var pts: [CGPoint] = []
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += lineH + lineSpacing; lineH = 0 }
            pts.append(CGPoint(x: x, y: y)); x += s.width + spacing; lineH = max(lineH, s.height); maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + lineH), pts)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { arrange(subviews, width: proposal.width ?? 280).size }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let a = arrange(subviews, width: bounds.width)
        for (v, p) in zip(subviews, a.points) { v.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .unspecified) }
    }
}

struct BlurIn: ViewModifier {
    var radius: CGFloat; var opacity: Double
    func body(content: Content) -> some View { content.blur(radius: radius).opacity(opacity) }
}
extension AnyTransition {
    /// A word comes into focus: blurred and faint, then sharp.
    static var focus: AnyTransition { .modifier(active: BlurIn(radius: 5, opacity: 0), identity: BlurIn(radius: 0, opacity: 1)) }
}

struct Bubble: View {
    let m: Msg
    let compact: Bool
    var spoken: Int?                     // when this reply is being read aloud: how many characters have been said
    var claudeText: String { compact ? replyText(m.text) : plain(m.text, limit: 6000) }
    var shown: AttributedString {
        // same formatted text whether or not it is being read, so nothing jumps when the voice starts
        var a = markdownShown(claudeText)
        guard let spoken else { return a }
        // read aloud: the part already said stays bright, the rest waits dimmed
        let n = a.characters.count
        let cut = a.index(a.startIndex, offsetByCharacters: min(max(spoken, 0), n))
        if cut < a.endIndex { a[cut..<a.endIndex].foregroundColor = Color.primary.opacity(0.38) }
        return a
    }
    var words: [String] { m.text.split(separator: " ").map(String.init) }
    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if m.role == .me { Spacer(minLength: 46) }
            VStack(alignment: m.role == .me ? .trailing : .leading, spacing: 3) {
                Group {
                    if m.role == .me && m.state == .live {
                        // words come into focus one by one as they are heard
                        Flow { ForEach(Array(words.enumerated()), id: \.offset) { _, w in Text(w).transition(.focus) } }
                            .animation(.easeOut(duration: 0.28), value: words.count)
                    } else if m.role == .me {
                        Text(m.text)
                    } else {
                        Text(shown).animation(.linear(duration: 0.12), value: spoken)
                    }
                }
                .font(tf(13.5)).lineSpacing(1.5)
                .foregroundStyle(m.role == .me ? Color.white : Color.primary)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(m.role == .me ? AnyShapeStyle(Color.accentColor.opacity(m.state == .live ? 0.5 : (m.state == .sending ? 0.75 : 1))) : AnyShapeStyle(Color.primary.opacity(0.11)),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .animation(.easeOut(duration: 0.25), value: m.state)
                if m.role == .me && m.state == .failed {
                    Text("Not delivered").font(tf(10.5, .medium)).foregroundStyle(.red)
                }
            }
            if m.role == .claude { Spacer(minLength: 46) }
        }
        .transition(.asymmetric(insertion: .scale(scale: 0.9, anchor: m.role == .me ? .bottomTrailing : .bottomLeading).combined(with: .opacity), removal: .opacity))
    }
}

/// The card itself: macOS's Liquid Glass, which bends and tints whatever is behind it.
/// (A plain dark fill when the thread is drawn to a picture, where there is nothing behind it.)
struct CardSurface: ViewModifier {
    var flat: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        if flat {
            content.background(Color(white: 0.16), in: shape).overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        } else if UserDefaults.standard.string(forKey: "surface") == "frosted" {
            content.background(.ultraThinMaterial, in: shape).overlay(shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

/// How the typing box arrives: it rises out of the card's bottom edge, out of focus and slightly narrow, and settles
/// sharp and full width. It leaves the same way, a little faster.
struct BoxReveal: ViewModifier {
    var p: CGFloat          // 0 = not there yet, 1 = settled
    var hiddenAtStart: Bool { p == 0 }
    var plainAtEnd: Bool { p == 1 }
    func body(content: Content) -> some View {
        content
            .scaleEffect(x: 0.9 + 0.1 * p, y: 0.6 + 0.4 * p, anchor: .bottom)
            .offset(y: (1 - p) * 10)
            .blur(radius: (1 - p) * 6)
            .opacity(Double(p))
    }
}
extension AnyTransition {
    static var boxReveal: AnyTransition {
        .asymmetric(insertion: .modifier(active: BoxReveal(p: 0), identity: BoxReveal(p: 1)).animation(.spring(response: 0.42, dampingFraction: 0.78)),
                    removal: .modifier(active: BoxReveal(p: 0), identity: BoxReveal(p: 1)).animation(.easeIn(duration: 0.16)))
    }
}

/// A light that travels once around the edge of the card when words are sent.
struct SendGlow: View {
    var pulse: Int
    @State private var angle = 0.0
    @State private var strength = 0.0
    var body: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .strokeBorder(AngularGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.62), .init(color: Color.accentColor.opacity(0.9), location: 0.86),
                                                  .init(color: .white, location: 0.97), .init(color: .clear, location: 1)], center: .center, angle: .degrees(angle)), lineWidth: 1.6)
            .opacity(strength).blur(radius: 0.4).allowsHitTesting(false)
            .onChange(of: pulse) { _, _ in
                angle = -90; strength = 1
                withAnimation(.easeInOut(duration: 1.05)) { angle = 270 }
                withAnimation(.easeIn(duration: 0.45).delay(0.7)) { strength = 0 }
            }
    }
}

/// What the scroll view reports: where it is, and how much there is to scroll.
struct ScrollSpot: Equatable { var y: CGFloat; var content: CGFloat; var box: CGFloat; var room: CGFloat { max(0, content - box) } }

struct ThreadView: View {
    @ObservedObject var chat: Chat
    @FocusState private var boxFocused: Bool
    var visible: [Msg] { chat.msgs }
    var ready: Bool { chat.canType && !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    func submit() { if ready { chat.onSend(chat.draft) } }
    /// The bubbles, then the thinking pill.
    var list: some View {
        VStack(spacing: 6) {
            ForEach(visible) { m in Bubble(m: m, compact: !chat.pinned, spoken: m.id == chat.speakingID ? chat.spokenUpTo : nil).id(m.id) }
            if chat.working {
                HStack(spacing: 7) {
                    Dots()
                    Text(chat.activity.isEmpty ? "Thinking" : chat.activity).font(tf(11.5, .medium)).foregroundStyle(.secondary)
                        .contentTransition(.opacity).animation(.easeOut(duration: 0.2), value: chat.activity)
                }
                .padding(.horizontal, 11).padding(.vertical, 7).background(Color.primary.opacity(0.09), in: Capsule())
                .frame(maxWidth: .infinity, alignment: .leading).id("dots")
                .transition(.asymmetric(insertion: .scale(scale: 0.85, anchor: .leading).combined(with: .opacity), removal: .opacity))
            }
            Color.clear.frame(height: 0.5).id("end")
        }
    }
    /// The thread, scrollable. New messages pull it down only while it is already at the bottom: once you scroll up to
    /// read, it stays where you put it, and a small pill offers the way back down.
    var scroller: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) { list }
                .scrollIndicators(.automatic)
                .defaultScrollAnchor(.bottom)
                .onScrollGeometryChange(for: ScrollSpot.self) { g in ScrollSpot(y: g.contentOffset.y, content: g.contentSize.height, box: g.containerSize.height) } action: { old, now in
                    chat.scrollY = now.y; chat.scrollMax = now.room
                    if old.content != now.content || old.box != now.box {
                        // the thread grew or shrank: follow it only if it was at the bottom
                        if chat.atBottom { DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) } }
                        else if now.room - now.y < 24 { chat.atBottom = true; if chat.unseen != 0 { chat.unseen = 0 } }
                    } else {
                        // it was scrolled, by hand or by the line above
                        let bottom = now.room - now.y < 24
                        if bottom != chat.atBottom { chat.atBottom = bottom }
                        if bottom, chat.unseen != 0 { chat.unseen = 0 }
                    }
                    let top = now.y < 6
                    if top != chat.atTop { chat.atTop = top }
                }
                // bubbles fade out at an edge when there is more beyond it
                .mask(VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(chat.atTop ? 1 : 0), .black], startPoint: .top, endPoint: .bottom).frame(height: 16)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(chat.atBottom ? 1 : 0)], startPoint: .top, endPoint: .bottom).frame(height: 16)
                })
                .frame(maxHeight: chat.pinned ? 520 : 380).fixedSize(horizontal: false, vertical: true)
                .onChange(of: chat.msgs) { old, new in
                    if let last = new.last, last.id != old.last?.id {
                        // something of mine always comes into view; Claude's only counts up while I am reading further up
                        if last.role == .me { chat.atBottom = true; chat.unseen = 0; DispatchQueue.main.async { proxy.scrollTo("end", anchor: .bottom) } }
                        else if !chat.atBottom { chat.unseen += 1 }
                    }
                }
                .onChange(of: chat.jumpRequest) { _, _ in
                    chat.atBottom = true; chat.unseen = 0
                    withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("end", anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
                .overlay(alignment: .bottom) {
                    if !chat.atBottom {
                        Button { chat.jumpRequest += 1 } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down").font(.system(size: 9, weight: .bold))
                                if chat.unseen > 0 { Text(chat.unseen == 1 ? "1 new" : "\(chat.unseen) new").font(tf(10.5, .semibold)) }
                            }
                            .foregroundStyle(.primary).padding(.horizontal, chat.unseen > 0 ? 10 : 7).padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule()).overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
                        }
                        .buttonStyle(.plain).padding(.bottom, 6).help("Back to the newest message").accessibilityLabel("Back to the newest message")
                        .transition(.opacity.combined(with: .scale(scale: 0.8, anchor: .bottom)))
                    }
                }
        }
    }
    /// A bubble to type in. It appears when the pointer is on the card, before or after speaking, never while the mic is on.
    var typingBox: some View {
        HStack(alignment: .bottom, spacing: 6) {
            Group {
                if chat.flat {
                    Text(chat.draft.isEmpty ? "Type a message" : chat.draft).foregroundStyle(chat.draft.isEmpty ? Color.secondary : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField(chat.canType ? (chat.toName.isEmpty ? "Type a message" : "Message \(chat.toName)") : "No Claude session to type to", text: $chat.draft, axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...5).focused($boxFocused)
                        .onSubmit { submit() }
                        .onExitCommand { chat.onFocus(false) }          // Esc hands the keyboard back
                        .disabled(!chat.canType)
                }
            }
            .font(tf(13.5)).padding(.vertical, 4)
            Button(action: submit) {
                Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 24, height: 24)
                    .background(Color.accentColor.opacity(ready ? 1 : 0.28), in: Circle())
                    .scaleEffect(ready ? 1 : 0.82).shadow(color: Color.accentColor.opacity(ready ? 0.45 : 0), radius: 6, y: 1)
            }
            .buttonStyle(.plain).disabled(!ready).help("Send (Return)").accessibilityLabel("Send")
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: ready)
        }
        .padding(.leading, 12).padding(.trailing, 5).padding(.vertical, 4)
        .background {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            ZStack {
                shape.fill(Color.primary.opacity(chat.typing ? 0.11 : 0.075))
                // a thin light along the top edge, like the card's own glass
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0.02)], startPoint: .top, endPoint: .bottom), lineWidth: 0.6)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.accentColor.opacity(chat.typing ? 0.55 : 0), lineWidth: 1))
        .shadow(color: Color.accentColor.opacity(chat.typing ? 0.25 : 0), radius: 8)
        .animation(.easeOut(duration: 0.2), value: chat.typing)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chat.boxFrame = $0 }
        .onChange(of: chat.focusRequest) { _, _ in boxFocused = true }
        .onAppear { if chat.typing { boxFocused = true } }
        .onChange(of: chat.typing) { _, on in if !on { boxFocused = false } }
        .transition(.boxReveal)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Circle().fill(chat.headerColor).frame(width: 7, height: 7)
                Text(chat.header).font(tf(10.5, .semibold)).tracking(0.6).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if chat.listening { Wave(meter: chat.meter, color: .red).transition(.opacity.combined(with: .scale(scale: 0.6, anchor: .trailing))) }
                if chat.hover {
                    Button { chat.onClose() } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(.secondary)
                            .frame(width: 18, height: 18).background(Color.primary.opacity(0.12), in: Circle()).contentShape(Circle().inset(by: -4))
                    }
                    .buttonStyle(.plain).help("Close").accessibilityLabel("Close the conversation").transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
            }
            .frame(height: 18)
            if !visible.isEmpty || chat.working {
                if chat.flat { list } else { scroller }
            }
            if !chat.note.isEmpty {
                Text(chat.note).font(tf(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).transition(.opacity)
            }
            if chat.boxShown { typingBox }
        }
        .padding(14)
        .frame(width: 372, alignment: .leading)
        .modifier(CardSurface(flat: chat.flat))
        .overlay(SendGlow(pulse: chat.sentPulse))
        .shadow(color: .black.opacity(chat.flat ? 0 : 0.14), radius: 14, y: 5)
        // opens out of the menu bar corner: small and blurred, then full size and sharp
        .scaleEffect(chat.shown ? 1 : 0.9, anchor: .topTrailing).blur(radius: chat.shown ? 0 : 7).opacity(chat.shown ? 1 : 0)
        .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 26)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.spring(response: 0.34, dampingFraction: 0.82), value: chat.shown)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: chat.msgs)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: chat.working)
        .animation(.easeOut(duration: 0.2), value: chat.listening)
        .animation(.easeOut(duration: 0.2), value: chat.note)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: chat.boxShown)      // the card grows to make room as the box rises
        .animation(.easeOut(duration: 0.15), value: chat.hover)
        .animation(.easeOut(duration: 0.18), value: chat.atBottom)
        .animation(.easeOut(duration: 0.18), value: chat.atTop)
    }
}

/// The thread at the top of a tall, see-through panel. The panel never changes size (resizing a window while SwiftUI
/// animates inside it is what made the card stutter); the card grows and shrinks inside it.
struct HudRoot: View {
    @ObservedObject var chat: Chat
    var onHeight: (CGFloat) -> Void
    var body: some View {
        VStack(spacing: 0) {
            ThreadView(chat: chat)
                // how tall the card is right now: the panel takes the mouse only over that part
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in onHeight(h) }
            Spacer(minLength: 0)
        }
        .frame(width: Hud.size.width, height: Hud.size.height, alignment: .top)
    }
}

/// The panel may take the keyboard, but only for the typing box (see `becomesKeyOnlyIfNeeded`), and never becomes the main window.
final class HudPanel: NSPanel {
    var wantsKeyboard: () -> Bool = { false }
    override var canBecomeKey: Bool { isKeyWindow || wantsKeyboard() }
    override var canBecomeMain: Bool { false }
}
/// A click on the card counts even though VoiceKey is never the active app.
final class HudHost: NSHostingView<HudRoot> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The floating panel that holds the thread. The mouse passes through it, except over the card itself (so it can scroll,
/// be typed in, closed, and dragged somewhere else).
final class Hud {
    static let size = CGSize(width: 408, height: 720)
    let panel: NSPanel
    let chat = Chat()
    var hideWork: DispatchWorkItem?
    var visible = false
    var cardHeight: CGFloat = 0
    var mouseTimer: Timer?
    var dismissed = false               // closed with the ✕: stays away until asked for, or until the awaited reply is in
    var placing = false                 // the panel is being moved by `place`, not by a drag
    var hoverOffAt: Date?
    var keyboardAsked = false           // "Type a message…" was chosen: the panel may take the keyboard without a click
    /// The pointer is on the typing box (its frame is in the panel's own coordinates, measured from the top left).
    var mouseInBox: Bool {
        guard visible, chat.boxShown, chat.canType else { return false }
        let m = NSEvent.mouseLocation, f = panel.frame
        return chat.boxFrame.insetBy(dx: -2, dy: -2).contains(CGPoint(x: m.x - f.minX, y: f.maxY - m.y))
    }

    init() {
        panel = HudPanel(contentRect: NSRect(origin: .zero, size: Hud.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar; panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        let host = HudHost(rootView: HudRoot(chat: chat, onHeight: { _ in }))
        host.sizingOptions = []
        panel.contentView = host
        host.rootView = HudRoot(chat: chat, onHeight: { [weak self] h in
            guard let self else { return }
            let grew = h > self.cardHeight; self.cardHeight = h
            if grew, self.offset != .zero { DispatchQueue.main.async { self.settle() } }
        })
        // a screen was unplugged or rearranged: make sure the card is still somewhere it can be seen
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self?.settle() }
        }
        // Clicking a bubble, the ✕ or the scroll bar must not take the keyboard away from the app being typed in:
        // only a click in the typing box does, or the menu's "Type a message…".
        (panel as? HudPanel)?.wantsKeyboard = { [weak self] in self.map { $0.keyboardAsked || $0.mouseInBox } ?? false }
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main) { [weak self] _ in self?.keyChanged() }
        nc.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in self?.keyChanged() }
        nc.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in self?.moved() }
    }

    // MARK: where it sits

    /// The corner it lives in unless it has been dragged: top right of that screen, under the menu bar.
    func home(_ v: NSRect) -> NSPoint { NSPoint(x: v.maxX - Hud.size.width + 4, y: v.maxY - Hud.size.height - 2) }
    /// How far it has been dragged from that corner (kept between launches).
    var offset: CGSize {
        get { let d = UserDefaults.standard; return CGSize(width: d.double(forKey: "cardDX"), height: d.double(forKey: "cardDY")) }
        set { let d = UserDefaults.standard; d.set(Double(newValue.width), forKey: "cardDX"); d.set(Double(newValue.height), forKey: "cardDY") }
    }
    /// Never off the screen: the whole width stays on it, and the top of the card stays below the menu bar and well above the bottom.
    static func clamp(_ origin: NSPoint, in v: NSRect, card: CGFloat = 0) -> NSPoint {
        let x = min(max(origin.x, v.minX - 14), v.maxX - size.width + 14)
        let room = min(max(card + 6, 300), v.height)          // the card as it is now fits; a short one keeps room to grow
        let top = min(max(origin.y + size.height, v.minY + room), v.maxY - 2)
        return NSPoint(x: x, y: top - size.height)
    }
    var screenFrame: NSRect? {
        (NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
    }
    /// On the screen the pointer is on. Only moves when the screen changes.
    func place() {
        guard let v = screenFrame else { return }
        let h = home(v), o = offset
        let f = NSRect(origin: Hud.clamp(NSPoint(x: h.x + o.width, y: h.y + o.height), in: v, card: cardHeight), size: Hud.size)
        if f != panel.frame { placing = true; panel.setFrame(f, display: false); placing = false }
    }
    /// Dragged by hand: remember where. Let go close to the corner and it snaps back there.
    func moved() {
        guard !placing, visible, let v = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let h = home(v), f = panel.frame
        var o = CGSize(width: f.minX - h.x, height: f.minY - h.y)
        if abs(o.width) < 14 && abs(o.height) < 14 { o = .zero }
        if o != offset { offset = o }
    }
    /// After a drag ends, pull it back onto the screen (or into the corner) if it was left hanging off.
    func settle() {
        guard visible, NSEvent.pressedMouseButtons == 0, let v = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        let h = home(v), o = offset
        let want = Hud.clamp(NSPoint(x: h.x + o.width, y: h.y + o.height), in: v, card: cardHeight)
        if want != panel.frame.origin { placing = true; panel.setFrameOrigin(want); placing = false; offset = CGSize(width: want.x - h.x, height: want.y - h.y) }
    }
    var cardRect: NSRect {
        let f = panel.frame
        return NSRect(x: f.minX, y: f.maxY - cardHeight, width: f.width, height: cardHeight)
    }
    var mouseOverCard: Bool { visible && cardHeight > 0 && NSMouseInRect(NSEvent.mouseLocation, cardRect, false) }

    // MARK: showing and hiding

    /// Bring the thread up. `hideAfter` nil keeps it until something else hides it; ignored while kept open.
    /// After the ✕ it stays away, unless `wake` was called first (the hotkey, the menu, a notice).
    func show(hideAfter: TimeInterval?) {
        guard !dismissed else { return }
        hideWork?.cancel()
        if !visible {
            visible = true; place(); panel.alphaValue = 1; panel.orderFrontRegardless()
            chat.atBottom = true; chat.unseen = 0; chat.jumpRequest += 1      // it always opens on the newest message
            mouseTimer?.invalidate()
            let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)      // also while a drag or a menu is tracking the mouse
            mouseTimer = t
        }
        if !chat.shown { DispatchQueue.main.async { if self.visible { self.chat.shown = true } } }
        guard let hideAfter, !chat.pinned else { return }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
    }
    /// Thirty times a second while it is up: does the pointer sit on the card?
    func tick() {
        let over = mouseOverCard
        if panel.ignoresMouseEvents == over { panel.ignoresMouseEvents = !over }
        if over { hoverOffAt = nil; if !chat.hover { chat.hover = true } }
        else if chat.hover {
            // the typing box and the ✕ linger a moment, so brushing the edge does not make them flicker
            if hoverOffAt == nil { hoverOffAt = Date() } else if Date().timeIntervalSince(hoverOffAt!) > 0.45 { chat.hover = false; hoverOffAt = nil; settle() }
        }
    }
    /// In use right now: being read, scrolled, or typed in. It is not taken away then. (A draft left in the box does not
    /// count: it is kept and is there again the next time the card comes up.)
    var inUse: Bool { mouseOverCard || chat.typing }
    func hide() {
        guard visible, !chat.pinned else { return }
        if inUse { show(hideAfter: 2); return }
        close()
    }
    private func close() {
        hideWork?.cancel()
        guard visible else { return }
        visible = false; chat.shown = false; chat.hover = false; hoverOffAt = nil
        if panel.isKeyWindow {      // the keyboard goes back to the app underneath now, not when the closing motion ends
            panel.makeFirstResponder(nil); panel.orderOut(nil); panel.orderFrontRegardless()
            if chat.typing { chat.typing = false }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.visible else { return }
            self.panel.orderOut(nil); self.chat.note = ""
            self.mouseTimer?.invalidate(); self.mouseTimer = nil; self.panel.ignoresMouseEvents = true
        }
    }
    /// The ✕: out of the way now, pinned or not. What was typed and not sent is kept for next time.
    func dismiss() {
        dismissed = true; chat.pinned = false
        close()
    }
    /// Something the person did (the hotkey, the menu) or needs to see (a notice): the card may come back.
    func wake() { dismissed = false }
    func setPinned(_ on: Bool) {
        wake(); chat.pinned = on
        if on { show(hideAfter: nil) } else { show(hideAfter: 4) }
    }
    func header(_ text: String, _ color: Color) { chat.header = text; chat.headerColor = color }
    func note(_ text: String, hideAfter: TimeInterval = 4) { wake(); chat.note = text; show(hideAfter: hideAfter) }

    // MARK: the typing box

    func keyChanged() {
        let on = panel.isKeyWindow
        if chat.typing != on { chat.typing = on }
        if !on, visible, !chat.pinned, hideWork == nil || hideWork!.isCancelled { show(hideAfter: 6) }
    }
    /// Put the keyboard in the typing box (the menu's "Type a message…", or a click on the box).
    func focusBox() {
        wake(); show(hideAfter: nil)
        keyboardAsked = true; panel.makeKey(); keyboardAsked = false
        DispatchQueue.main.async { self.chat.focusRequest += 1 }
    }
    /// Hand the keyboard back to whatever app had it.
    func dropKeyboard() {
        guard panel.isKeyWindow else { return }
        panel.makeFirstResponder(nil)
        panel.orderOut(nil)
        if visible { panel.orderFrontRegardless() }
        if chat.typing { chat.typing = false }
    }
}

/// `VoiceKey --render out.png <state>`: draws the thread to a picture, so the look can be checked with the screen off.
@MainActor func renderThread(_ path: String, _ state: String) -> Int32 {
    let chat = Chat(); chat.flat = true; chat.shown = true
    chat.header = "FIX THE FLAKY DEPLOY"; chat.headerColor = .secondary
    switch state {
    case "listening":
        chat.header = "TO  FIX THE FLAKY DEPLOY"; chat.headerColor = .red; chat.listening = true; chat.meter.level = 0.7
        chat.msgs = [Msg(role: .me, text: "Can you check why the deploy failed", state: .live)]
    case "working":
        chat.headerColor = .green; chat.working = true; chat.activity = "Bash"
        chat.msgs = [Msg(role: .me, text: "Can you check why the deploy failed last night?")]
    case "speaking":
        let r = Msg(role: .claude, text: "The deploy failed because the build step ran out of memory. I raised the limit and re-ran it. It's live now.")
        chat.msgs = [Msg(role: .me, text: "Can you check why the deploy failed last night?"), r]; chat.speakingID = r.id; chat.spokenUpTo = 58
    case "failed":
        chat.header = "NOT SENT"; chat.headerColor = .red
        chat.msgs = [Msg(role: .me, text: "Push it to GitHub", state: .failed)]; chat.note = "Claude is asking a question in that tab. Answer it there first. Your words are on the clipboard."
    case "typing":      // the pointer is on the card: the typing box and the ✕ are there
        chat.hover = true; chat.typing = true; chat.draft = "And roll it back if the check fails"
        chat.msgs = [Msg(role: .me, text: "Can you check why the deploy failed last night?"),
                     Msg(role: .claude, text: "The deploy failed because the **build step ran out of memory**. I raised the limit in `wrangler.toml` and re-ran it.\n\nIt's live now, and the site check passed.")]
    case "hover":
        chat.hover = true
        chat.msgs = [Msg(role: .me, text: "Can you check why the deploy failed last night?"),
                     Msg(role: .claude, text: "The deploy failed because the **build step ran out of memory**. I raised the limit in `wrangler.toml` and re-ran it.")]
    default:
        chat.msgs = [Msg(role: .me, text: "Can you check why the deploy failed last night?"),
                     Msg(role: .claude, text: "The deploy failed because the **build step ran out of memory**. I raised the limit in `wrangler.toml` and re-ran it.\n\nIt's live now, and the site check passed.")]
    }
    let r = ImageRenderer(content: ThreadView(chat: chat).background(Color(white: 0.05)).environment(\.colorScheme, .dark))
    r.scale = 2
    guard let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return 1 }
    do { try png.write(to: URL(fileURLWithPath: path)); return 0 } catch { return 1 }
}

// MARK: - first-run setup window

enum Check: Equatable { case ok, todo, blocked, busy }

/// What VoiceKey needs from macOS, checked live so the window ticks things off as you allow them.
final class Setup: ObservableObject {
    @Published var mic: Check = .todo
    @Published var speech: Check = .todo
    @Published var terminal: Check = .todo
    @Published var claudeOpen = 0
    @Published var flat = false
    var allDone: Bool { mic == .ok && speech == .ok && terminal == .ok }

    func refresh() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = .ok
        case .notDetermined: if mic != .busy { mic = .todo }
        default: mic = .blocked
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let st = terminalPermission(ask: false)
            let n = scanSessions().filter { $0.deliverable }.count
            DispatchQueue.main.async {
                guard let self else { return }
                self.claudeOpen = n
                if self.terminal != .busy { self.terminal = st == noErr ? .ok : (st == -1743 ? .blocked : .todo) }
            }
        }
        Task { [weak self] in
            let t = SpeechTranscriber(locale: speechLocale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
            let st = await AssetInventory.status(forModules: [t])
            let want = speechLocale.identifier(.bcp47)
            let have = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == want }
            let ready = st == .installed || have
            if ready != (self?.speech == .ok) { vlog("setup: speech model status \(st), en installed \(have)") }
            await MainActor.run { guard let self else { return }; if self.speech != .busy { self.speech = ready ? .ok : .todo } }
        }
    }

    func allowMic() {
        if mic == .blocked { openSettings("Privacy_Microphone"); return }
        mic = .busy
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in DispatchQueue.main.async { self?.mic = .todo; self?.refresh() } }
    }
    func allowTerminal() {
        if terminal == .blocked { openSettings("Privacy_Automation"); return }
        terminal = .busy
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // macOS can only ask about Terminal while it is running
            if NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").isEmpty {
                run("/usr/bin/open", ["-g", "-j", "-a", "Terminal"]); Thread.sleep(forTimeInterval: 1.5)
            }
            let st = terminalPermission(ask: true)
            vlog("setup: permission to type into Terminal: \(st == noErr ? "allowed" : "status \(st)")")
            DispatchQueue.main.async { self?.terminal = .todo; self?.refresh() }
        }
    }
    func getSpeech() {
        speech = .busy
        Task { [weak self] in
            let t = SpeechTranscriber(locale: speechLocale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
            do { if let req = try await AssetInventory.assetInstallationRequest(supporting: [t]) { try await req.downloadAndInstall() } }
            catch { vlog("speech download failed: \(error.localizedDescription)") }
            await MainActor.run { self?.speech = .todo; self?.refresh() }
        }
    }
    func openSettings(_ pane: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") { NSWorkspace.shared.open(u) }
    }
}

struct SetupRow: View {
    let title: String, detail: String, state: Check, action: String, blockedAction: String, go: () -> Void
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle().fill(state == .ok ? Color.green.opacity(0.9) : Color.primary.opacity(0.1)).frame(width: 26, height: 26)
                switch state {
                case .ok: Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                case .busy: ProgressView().controlSize(.small).scaleEffect(0.7)
                case .blocked: Image(systemName: "exclamationmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.orange)
                case .todo: Circle().strokeBorder(Color.primary.opacity(0.35), lineWidth: 1.5).frame(width: 12, height: 12)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(tf(14, .semibold))
                Text(state == .blocked ? "Turned off in System Settings. Switch it on there, and this ticks by itself." : detail)
                    .font(tf(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if state == .todo || state == .blocked {
                Button(state == .blocked ? blockedAction : action, action: go)
                    .buttonStyle(.borderedProminent).controlSize(.regular).tint(state == .blocked ? .orange : .accentColor)
            }
        }
        .animation(.easeOut(duration: 0.2), value: state)
    }
}

struct SetupView: View {
    @ObservedObject var setup: Setup
    var finish: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "mic.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 34, height: 34).background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Set up VoiceKey").font(tf(18, .bold))
                    Text("Speak to any Claude Code session. Everything stays on this Mac.").font(tf(12)).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 14) {
                SetupRow(title: "Microphone", detail: "So it can hear you, only while you hold the hotkey or have it switched on.", state: setup.mic, action: "Allow", blockedAction: "Open Settings", go: setup.allowMic)
                SetupRow(title: "Speech recognition", detail: "Apple's on-device model turns your voice into text. About 150 MB, once.", state: setup.speech, action: "Download", blockedAction: "Open Settings", go: setup.getSpeech)
                SetupRow(title: "Typing into Terminal", detail: "Your words are typed into the Claude tab you choose, like you typed them.", state: setup.terminal, action: "Allow", blockedAction: "Open Settings", go: setup.allowTerminal)
            }
            Divider().opacity(0.5)
            HStack(spacing: 10) {
                Text(hotkeyLabel).font(.system(size: 13, weight: .semibold, design: .rounded)).padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text("Tap to start, tap again to send. Or hold, speak, let go. Esc cancels.").font(tf(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Circle().fill(setup.claudeOpen > 0 ? Color.green : Color.orange).frame(width: 7, height: 7)
                Text(!FileManager.default.fileExists(atPath: claudeDir.appendingPathComponent("sessions").path) ? "Claude Code's session list wasn't found in \(claudeDir.path). Update Claude Code, then start a session." : setup.claudeOpen > 0 ? "\(setup.claudeOpen) Claude session\(setup.claudeOpen == 1 ? "" : "s") open. Pick one from the VoiceKey menu in the menu bar."
                                          : "No Claude session is open yet. Start one with claude, then press \(hotkeyLabel).")
                    .font(tf(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(setup.allDone ? "Start using VoiceKey" : "Skip for now", action: finish)
                    .buttonStyle(.borderedProminent).controlSize(.large).tint(setup.allDone ? .accentColor : .gray).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440)
        .modifier(CardSurface(flat: setup.flat))
        .padding(14)
    }
}

/// A borderless window can only take clicks if it is allowed to become the key window.
final class SetupWindow: NSWindow { override var canBecomeKey: Bool { true } }

// MARK: - settings

struct TermRow: Identifiable, Equatable {
    var id: String { name }
    let name: String, state: String, good: Bool
    var action: String? = nil
}

/// What the Settings window shows and changes. Every switch is saved the moment it changes.
final class Prefs: ObservableObject {
    let d = UserDefaults.standard
    @Published var hotkey = hotkeyLabel
    @Published var recording = false
    @Published var hotkeyNote = ""
    @Published var hold: Bool { didSet { d.set(hold, forKey: "holdToTalk") } }
    @Published var autosend: Bool { didSet { d.set(autosend, forKey: "autosend") } }
    @Published var delay: Double { didSet { d.set(delay, forKey: "autosendDelay") } }
    @Published var rounded: Bool { didSet { threadFont = rounded ? "rounded" : ""; d.set(threadFont, forKey: "font") } }
    @Published var keepWords: Bool { didSet { d.set(keepWords, forKey: "logWords") } }
    @Published var terminals: [TermRow] = []
    @Published var busy = ""
    var setHotKey: (Int, Int, String) -> Bool = { _, _, _ in false }
    var pause: (Bool) -> Void = { _ in }
    var monitor: Any?

    init() {
        hold = d.object(forKey: "holdToTalk") as? Bool ?? true
        autosend = d.bool(forKey: "autosend")
        delay = d.object(forKey: "autosendDelay") as? Double ?? 3
        rounded = (d.string(forKey: "font") ?? "") == "rounded"
        keepWords = d.bool(forKey: "logWords")
    }

    func refresh() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            func perm(_ b: String) -> (String, Bool, String?) {
                switch automationPermission(b, ask: false) {
                case noErr: return ("Allowed", true, nil)
                case -1743: return ("Turned off in System Settings", false, "Open Settings")
                default: return ("macOS asks the first time you speak to it", true, nil)
                }
            }
            var rows: [TermRow] = []
            let t = perm("com.apple.Terminal"); rows.append(TermRow(name: "Terminal", state: t.0, good: t.1, action: t.2))
            if appInstalled("com.googlecode.iterm2") { let p = perm("com.googlecode.iterm2"); rows.append(TermRow(name: "iTerm2", state: p.0, good: p.1, action: p.2)) }
            else { rows.append(TermRow(name: "iTerm2", state: "Not installed", good: false)) }
            if let g = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.mitchellh.ghostty") {
                let v = (Bundle(url: g)?.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
                if v.compare("1.4", options: .numeric) == .orderedAscending { rows.append(TermRow(name: "Ghostty", state: "Needs Ghostty 1.4 or later (you have \(v))", good: false)) }
                else { let p = perm("com.mitchellh.ghostty"); rows.append(TermRow(name: "Ghostty", state: p.0, good: p.1, action: p.2)) }
            } else { rows.append(TermRow(name: "Ghostty", state: "Not installed", good: false)) }
            for (name, host, ext) in [("VS Code", Host.vscode, ".vscode"), ("Cursor", Host.cursor, ".cursor")] {
                let ids = host == .cursor ? ["com.todesktop.230313mzl4w4u92"] : ["com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.exafunction.windsurf"]
                guard ids.contains(where: appInstalled) else { rows.append(TermRow(name: name, state: "Not installed", good: false)); continue }
                let dir = home.appendingPathComponent("\(ext)/extensions")
                let found = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("jeremiahsleman.voicekey-bridge") }
                switch bridgeState(found) {
                case .current: rows.append(TermRow(name: name, state: "Bridge installed", good: true, action: "Reinstall"))
                case .old: rows.append(TermRow(name: name, state: "The bridge has an update", good: false, action: "Update"))
                case .missing: rows.append(TermRow(name: name, state: "Needs the VoiceKey Bridge extension", good: false, action: "Install"))
                }
            }
            DispatchQueue.main.async { self?.terminals = rows }
        }
    }

    func act(_ row: TermRow) {
        switch row.name {
        case "VS Code", "Cursor":
            busy = row.name
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let msg = installBridge(row.name == "Cursor" ? .cursor : .vscode)
                DispatchQueue.main.async { self?.busy = ""; self?.hotkeyNote = ""; self?.refresh(); self?.terminalNote = msg }
            }
        default:
            if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(u) }
        }
    }
    @Published var terminalNote = ""

    func record() {
        guard !recording else { stopRecording(); return }
        recording = true; hotkeyNote = "Press the new shortcut. Esc cancels."
        pause(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            if e.keyCode == UInt16(kVK_Escape) { self.stopRecording(); self.hotkeyNote = ""; return nil }
            let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let fkey = (e.specialKey.map { [.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19].contains($0) } ?? false)
            guard fkey || !f.intersection([.command, .option, .control]).isEmpty else { self.hotkeyNote = "Use ⌘, ⌥ or ⌃ with a key (or an F key), so it doesn't get in the way of typing."; return nil }
            var mods = 0, label = ""
            if f.contains(.control) { mods |= controlKey; label += "⌃" }
            if f.contains(.option) { mods |= optionKey; label += "⌥" }
            if f.contains(.shift) { mods |= shiftKey; label += "⇧" }
            if f.contains(.command) { mods |= cmdKey; label += "⌘" }
            label += keyName(e)
            if reservedShortcut(code: Int(e.keyCode), mods: mods) { self.hotkeyNote = "\(label) is a shortcut every app uses. Try one with ⌥ or ⌃."; return nil }
            self.stopRecording()
            if self.setHotKey(Int(e.keyCode), mods, label) { self.hotkey = label; self.hotkeyNote = "Saved." }
            else { self.hotkeyNote = "\(label) is already used by another app. Try a different one." }
            return nil
        }
    }
    func stopRecording() {
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        recording = false; pause(false)
    }
    func resetHotKey() {
        if setHotKey(defaultHotKeyCode, optionKey, "⌥Z") { hotkey = "⌥Z"; hotkeyNote = "Back to ⌥Z." }
    }
}

/// How a key is written on a shortcut: letters in capitals, a few named keys spelled out.
/// A shortcut VoiceKey can register: a real key code, only modifier bits, and a modifier unless it's an F key.
func validHotKey(code: Int, mods: Int) -> Bool {
    let allowed = cmdKey | optionKey | controlKey | shiftKey
    let fKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
                 kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    guard (0...127).contains(code), mods >= 0, mods & ~allowed == 0 else { return false }
    if code == kVK_Escape || reservedShortcut(code: code, mods: mods) { return false }
    return mods & (cmdKey | optionKey | controlKey) != 0 || fKeys.contains(code)
}
/// Shortcuts every Mac app or macOS itself relies on: taking one would break it everywhere (copy, paste, quit, Spotlight, screenshots).
func reservedShortcut(code: Int, mods: Int) -> Bool {
    let cmdOnly = [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z, kVK_ANSI_A, kVK_ANSI_S, kVK_ANSI_N,
                   kVK_ANSI_T, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_F, kVK_ANSI_H, kVK_ANSI_M, kVK_ANSI_R, kVK_ANSI_Comma,
                   kVK_Tab, kVK_Space, kVK_ANSI_Grave, kVK_Return, kVK_Delete]
    if mods == cmdKey && cmdOnly.contains(code) { return true }
    if mods == cmdKey | shiftKey && [kVK_ANSI_Z, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_Tab].contains(code) { return true }
    if mods == controlKey && code == kVK_Space { return true }      // input source switching
    if mods == cmdKey | optionKey && [kVK_Escape, kVK_Space].contains(code) { return true }     // Force Quit, Finder search
    return false
}
/// The key that types this letter on the current keyboard layout. On a German or French keyboard the key labelled Z is
/// not where the US one is, and a shortcut is registered by position.
func keyCodeTyping(_ letter: String) -> Int? {
    guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
          let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
    return data.withUnsafeBytes { raw -> Int? in
        guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
        for code in 0..<51 {
            var dead: UInt32 = 0; var len = 0; var chars = [UniChar](repeating: 0, count: 4)
            let st = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
            if st == noErr, len > 0, String(utf16CodeUnits: chars, count: len).lowercased() == letter { return code }
        }
        return nil
    }
}
/// ⌥Z, wherever Z is on this keyboard (the US position when the layout has no Z, as on a Russian or Greek one).
var defaultHotKeyCode: Int { keyCodeTyping("z") ?? kVK_ANSI_Z }

func keyName(_ e: NSEvent) -> String {
    switch Int(e.keyCode) {
    case kVK_Space: return "Space"
    case kVK_Return: return "↩"
    case kVK_Tab: return "⇥"
    case kVK_Delete: return "⌫"
    case kVK_LeftArrow: return "←"
    case kVK_RightArrow: return "→"
    case kVK_UpArrow: return "↑"
    case kVK_DownArrow: return "↓"
    default: break
    }
    if let k = e.specialKey, let i = [NSEvent.SpecialKey.f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11, .f12, .f13, .f14, .f15, .f16, .f17, .f18, .f19].firstIndex(of: k) { return "F\(i + 1)" }
    return (e.charactersIgnoringModifiers ?? "?").uppercased()
}

struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(tf(11, .bold)).foregroundStyle(.secondary).tracking(0.6)
            VStack(alignment: .leading, spacing: 12) { content }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

struct SwitchRow: View {
    let title: String
    var detail = ""
    @Binding var on: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(tf(13, .medium))
                if !detail.isEmpty { Text(detail).font(tf(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $on).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

struct SettingsView: View {
    @ObservedObject var prefs: Prefs
    var flat = false
    var close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 38, height: 38)
                VStack(alignment: .leading, spacing: 1) {
                    Text("VoiceKey Settings").font(tf(18, .bold))
                    Text("Changes save as you make them.").font(tf(12)).foregroundStyle(.secondary)
                }
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).frame(width: 24, height: 24) }
                    .buttonStyle(.plain).background(Color.primary.opacity(0.08), in: Circle()).keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 18) {
                    SettingsSection(title: "Shortcut") {
                        HStack(spacing: 10) {
                            Text("Speak").font(tf(13, .medium))
                            Spacer()
                            if prefs.hotkey != "⌥Z" && !prefs.recording { Button("Reset", action: prefs.resetHotKey).controlSize(.small) }
                            Button(action: prefs.record) {
                                Text(prefs.recording ? "Press keys…" : prefs.hotkey).font(.system(size: 14, weight: .semibold, design: .rounded))
                                    .frame(minWidth: 96).padding(.vertical, 6).padding(.horizontal, 10)
                                    .background(prefs.recording ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(prefs.recording ? Color.accentColor : .clear, lineWidth: 1.5))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                        Text(prefs.hotkeyNote.isEmpty ? "Click the shortcut to change it." : prefs.hotkeyNote).font(tf(12)).foregroundStyle(.secondary)
                        SwitchRow(title: "Hold to speak", detail: "Hold, speak, let go to send. Tapping always works too.", on: $prefs.hold)
                        SwitchRow(title: "Send when I stop speaking", detail: "Off: the mic stays open until you tap again.", on: $prefs.autosend)
                        HStack {                        // always there, so the window never changes size
                            Text("Pause of").font(tf(12)).foregroundStyle(.secondary)
                            Slider(value: $prefs.delay, in: 1.5...8, step: 0.5).controlSize(.small)
                            Text(String(format: "%.1f s", prefs.delay)).font(tf(12, .medium)).monospacedDigit().frame(width: 40, alignment: .trailing)
                        }
                        .disabled(!prefs.autosend).opacity(prefs.autosend ? 1 : 0.4)
                    }
                    SettingsSection(title: "Look and privacy") {
                        SwitchRow(title: "Rounded font in the thread", on: $prefs.rounded)
                        SwitchRow(title: "Keep my words in the log", detail: "For bug reports. Off: only timings and lengths.", on: $prefs.keepWords)
                    }
                }
                .frame(width: 360)
                SettingsSection(title: "Terminals") {
                    ForEach(prefs.terminals) { r in
                        HStack(spacing: 10) {
                            Circle().fill(r.good ? Color.green : (r.state == "Not installed" ? Color.primary.opacity(0.25) : Color.orange)).frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.name).font(tf(13, .medium))
                                Text(r.state).font(tf(12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if prefs.busy == r.name { ProgressView().controlSize(.small) }
                            else if let a = r.action { Button(a) { prefs.act(r) }.controlSize(.small) }
                        }
                    }
                    if !prefs.terminalNote.isEmpty { Text(prefs.terminalNote).font(tf(12)).foregroundStyle(.secondary) }
                    Text("Ghostty, VS Code and Cursor don't let VoiceKey see the screen, so it waits while Claude is in the middle of a step.")
                        .font(tf(11)).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(width: 340)
            }
        }
        .padding(22)
        .fixedSize()
        .modifier(CardSurface(flat: flat))
        .padding(14)
    }
}

// MARK: - app

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSSpeechSynthesizerDelegate {
    var item: NSStatusItem!
    var menu: NSMenu!
    var hotKey: EventHotKeyRef?
    let hud = Hud()
    let mic = Mic()
    var listen: Listen?
    var listening = false
    var busyToggle = false              // a start or stop is in flight; a second press waits for it
    var sessions: [CSession] = []
    var pickedID: String? = UserDefaults.standard.string(forKey: "pickedSession")
    var speak = false                   // read Claude's replies aloud; off at every launch
    var tail: Tail?
    var tailID = ""
    var typedSent: String?              // the message last sent from the typing box, until it is known to have gone through
    var awaiting = false                // words were sent; watching for the reply
    var awaitedID = ""                  // the session those words went to: the reply is only ever read from that one
    var awaitedMissingSince: Date?
    var sawBusy = false
    var sentAt = Date.distantPast
    var lastReply = ""
    var autoSend: DispatchWorkItem?
    var sentSoFar = 0                   // how much of the current listen's settled text has already been sent
    var levelTimer: Timer?

    let stateItem = NSMenuItem(title: "Mic off", action: nil, keyEquivalent: "")
    let talkHeader = NSMenuItem(title: "Which Claude session should hear you?", action: nil, keyEquivalent: "")
    let toggleItem = NSMenuItem(title: "Start listening", action: #selector(toggle), keyEquivalent: "")
    let settingsItem = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ",")
    let speakItem = NSMenuItem(title: "Speak replies out loud", action: #selector(toggleSpeak), keyEquivalent: "")
    let pinItem = NSMenuItem(title: "Keep conversation open", action: #selector(togglePin), keyEquivalent: "")
    let typeItem = NSMenuItem(title: "Type a message…", action: #selector(typeMessage), keyEquivalent: "")
    let setupItem = NSMenuItem(title: "Set up VoiceKey…", action: #selector(showSetup), keyEquivalent: "")
    let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
        } catch {
            vlog("open at login: \(error.localizedDescription)")
            hud.header("VOICEKEY", .secondary)
            hud.note("macOS wouldn't change this: \(error.localizedDescription) Move VoiceKey to Applications and try again.", hideAfter: 8)
        }
        loginItem.state = svc.status == .enabled ? .on : .off
    }
    let setup = Setup()
    var setupWindow: NSWindow?
    var setupTimer: Timer?

    let prefs = Prefs()
    var settingsWindow: NSWindow?
    @objc func showSettings() {
        prefs.setHotKey = { [weak self] c, m, l in self?.setHotKey(code: c, mods: m, label: l) ?? false }
        prefs.pause = { [weak self] p in self?.pauseHotKey(p) }
        prefs.hotkey = hotkeyLabel; prefs.hotkeyNote = ""; prefs.terminalNote = ""; prefs.refresh()
        if let w = settingsWindow { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let host = NSHostingController(rootView: SettingsView(prefs: prefs, close: { [weak self] in self?.closeSettings() }))
        let size = host.sizeThatFits(in: CGSize(width: 2000, height: 2000))
        let w = SetupWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = true; w.isMovableByWindowBackground = true
        w.contentViewController = host; w.center(); w.level = .floating; w.isReleasedWhenClosed = false
        settingsWindow = w
        NSApp.setActivationPolicy(.regular)
        w.setContentSize(size); w.center()
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { w.center() }
    }
    func closeSettings() {
        prefs.stopRecording()
        settingsWindow?.orderOut(nil); settingsWindow = nil
        if setupWindow == nil { NSApp.setActivationPolicy(.accessory) }
        render()
    }

    @objc func showSetup() {
        setup.refresh()
        if let w = setupWindow { w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let host = NSHostingController(rootView: SetupView(setup: setup, finish: { [weak self] in self?.closeSetup() }))
        let size = host.sizeThatFits(in: CGSize(width: 480, height: 2000))
        let w = SetupWindow(contentRect: NSRect(x: 0, y: 0, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = true; w.isMovableByWindowBackground = true
        w.contentViewController = host; w.setContentSize(size); w.center(); w.level = .floating
        w.isReleasedWhenClosed = false
        setupWindow = w
        NSApp.setActivationPolicy(.regular)       // a menu-bar-only app cannot take keyboard focus for a window otherwise
        w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        setupTimer?.invalidate()
        setupTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in self?.setup.refresh() }
    }
    func closeSetup() {
        UserDefaults.standard.set(true, forKey: "setupSeen")
        setupTimer?.invalidate(); setupTimer = nil
        setupWindow?.orderOut(nil); setupWindow = nil
        NSApp.setActivationPolicy(.accessory)
    }

    /// The session the words go to: the one picked in the menu while it is still open, else the most recently active one that can take them.
    var stickyID: String?               // the session last talked to when none was picked: it stays the target while it can take words
    var talkingToID: String?            // fixed from the moment listening starts until the reply is done
    var target: CSession? {
        if let id = talkingToID, let t = sessions.first(where: { $0.id == id }) { return t }
        if let p = sessions.first(where: { $0.id == pickedID }) { return p }
        if let s = sessions.first(where: { $0.id == stickyID && $0.deliverable }) { return s }
        return sessions.first { $0.deliverable }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "VoiceKey"      // remembers its place; it is kept at the right end so a crowded bar never hides it
        menu = NSMenu(); menu.delegate = self; menu.autoenablesItems = false
        stateItem.isEnabled = false; talkHeader.isEnabled = false
        toggleItem.target = self; settingsItem.target = self
        speakItem.target = self; pinItem.target = self; typeItem.target = self
        menu.addItem(stateItem); menu.addItem(.separator())
        menu.addItem(talkHeader); menu.addItem(.separator())
        setupItem.target = self
        menu.addItem(toggleItem); menu.addItem(typeItem); menu.addItem(pinItem); menu.addItem(speakItem); menu.addItem(micItem); menu.addItem(.separator())
        loginItem.target = self
        menu.addItem(settingsItem); menu.addItem(setupItem); menu.addItem(loginItem); menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit VoiceKey", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        installEditMenu()
        hud.chat.onSend = { [weak self] text in self?.sendTyped(text) }
        hud.chat.onClose = { [weak self] in self?.closeCard() }
        hud.chat.onFocus = { [weak self] on in if on { self?.hud.focusBox() } else { self?.hud.dropKeyboard() } }

        registerHotKey()
        let dn = DistributedNotificationCenter.default()
        // Test hooks. Any program on the Mac can post these notifications, so they are off unless switched on:
        //   defaults write com.jeremiahsleman.voicekey devHooks -bool true     (then relaunch; delete the key to turn them off)
        if UserDefaults.standard.bool(forKey: "devHooks") { installDevHooks(dn); vlog("DEV HOOKS ARE ON") }
        dn.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in self?.cancelListening("The screen locked, so the mic was turned off."); self?.stopSpeaking() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in self?.cancelListening("The Mac went to sleep, so the mic was turned off."); self?.stopSpeaking() }
        sessions = scanSessions(); rebuildSessionMenu(); render()
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() }
        Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in self?.pollReply() }
        // load the speech model now, so the first press of the hotkey is not the slow one
        Task.detached(priority: .utility) {
            if let l = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) { speechLocale = l }
            vlog("listening in \(speechLocale.identifier(.bcp47))")
            let t = SpeechTranscriber(locale: speechLocale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
            if let f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) { try? await SpeechAnalyzer(modules: [t]).prepareToAnalyze(in: f); vlog("speech model ready (\(f.sampleRate) Hz)") }
            else { vlog("speech model NOT available") }
        }
        DispatchQueue.global(qos: .utility).async {
            let st = terminalPermission(ask: true)
            vlog("permission to type into Terminal: \(st == noErr ? "allowed" : (st == -1743 ? "REFUSED" : "status \(st)"))")
            if st == -1743 { DispatchQueue.main.async { self.hud.header("VOICEKEY", .red); self.hud.note("VoiceKey can't type into Terminal until you allow it: System Settings → Privacy & Security → Automation → VoiceKey → Terminal.", hideAfter: 15) } }
        }
        // First run, or anything the app needs is still missing: show the setup window once.
        setup.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            if !UserDefaults.standard.bool(forKey: "setupSeen") && !self.setup.allDone { self.showSetup() }
        }
        vlog("VoiceKey 2 started")
    }

    /// Hooks for driving the app without the keyboard or microphone. Only installed when `devHooks` is switched on.
    func installDevHooks(_ dn: DistributedNotificationCenter) {
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.speakon"), object: nil, queue: .main) { [weak self] _ in self?.speak = true; vlog("dev: speak replies -> true") }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.setmic"), object: nil, queue: .main) { [weak self] n in
            guard let self, let want = n.object as? String else { return }
            if let d = inputDevices().first(where: { $0.name.contains(want) }) { self.micUID = d.uid; self.silentUntil = .distantPast; vlog("dev: microphone -> \(d.name)") }
            else { self.micUID = ""; vlog("dev: microphone -> automatic") }
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.toggle"), object: nil, queue: .main) { [weak self] _ in self?.toggle() }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.pick"), object: nil, queue: .main) { [weak self] n in
            guard let self, let want = n.object as? String, let s = self.sessions.first(where: { $0.id.hasPrefix(want) }) else { return }
            self.pick(s)
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.fakeheard"), object: nil, queue: .main) { [weak self] n in
            guard let self, let t = n.object as? String else { return }
            self.showLive(t); self.send(t)
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.demo"), object: nil, queue: .main) { [weak self] n in self?.demo(n.object as? String ?? "") }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.sethotkey"), object: nil, queue: .main) { [weak self] n in
            let f = (n.object as? String ?? "").split(separator: ",").map(String.init)
            guard let self, f.count == 3, let c = Int(f[0]), let m = Int(f[1]) else { return }
            vlog("dev: set hotkey \(f[2]) -> \(self.setHotKey(code: c, mods: m, label: f[2]))")
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.settings"), object: nil, queue: .main) { [weak self] _ in self?.showSettings() }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.pin"), object: nil, queue: .main) { [weak self] _ in self?.togglePin() }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.record"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }; self.showSettings(); if !self.prefs.recording { self.prefs.record() }
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.prefs"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            vlog("dev prefs: hotkey=\(self.prefs.hotkey) recording=\(self.prefs.recording) note=\(self.prefs.hotkeyNote) saved=\(UserDefaults.standard.string(forKey: "hotKeyLabel") ?? "default") ok=\(self.hotKeyOK) key=\(NSApp.keyWindow != nil)")
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.dump"), object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            vlog("dump listening=\(self.listening) mic=\(self.mic.running) speak=\(self.speak) pinned=\(self.hud.chat.pinned) awaiting=\(self.awaiting) target=\(self.target?.name ?? "none") sessions=\(self.sessions.map { "\($0.name)[\($0.state)]" }) msgs=\(self.hud.chat.msgs.count) buffers=\(self.listen?.buffers ?? -1) loudest=\(self.listen?.top ?? -1) panel=\(self.hud.panel.frame)")
            let c = self.hud.chat
            vlog("dump card visible=\(self.hud.visible) dismissed=\(self.hud.dismissed) cardHeight=\(Int(self.hud.cardHeight)) hover=\(c.hover) typing=\(c.typing) key=\(self.hud.panel.isKeyWindow) draft=\(c.draft.count) box=\(c.boxShown) scrollY=\(Int(c.scrollY)) scrollMax=\(Int(c.scrollMax)) atBottom=\(c.atBottom) unseen=\(c.unseen) ignoresMouse=\(self.hud.panel.ignoresMouseEvents) offset=\(self.hud.offset)")
        }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.typebox"), object: nil, queue: .main) { [weak self] _ in self?.typeMessage() }

        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.keydown"), object: nil, queue: .main) { [weak self] _ in self?.keyDown() }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.keyup"), object: nil, queue: .main) { [weak self] _ in self?.keyUp() }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.cancel"), object: nil, queue: .main) { [weak self] _ in self?.cancelListening("Cancelled.") }
        dn.addObserver(forName: .init("com.jeremiahsleman.voicekey.say"), object: nil, queue: .main) { [weak self] n in
            guard let self, self.speak, let t = n.object as? String else { return }      // only if speaking is switched on
            let m = Msg(role: .claude, text: t); self.hud.chat.msgs.append(m); self.say(t, id: m.id)
        }
    }

    // MARK: typing instead of speaking

    /// The menu's "Type a message…": the card comes up with the keyboard in its typing box.
    @objc func typeMessage() {
        guard !listening, !busyToggle else { hud.note("The mic is on. Tap \(hotkeyLabel) to send what you said, then type.", hideAfter: 5); return }
        guard let t = target, t.deliverable else {
            hud.header("VOICEKEY", .secondary)
            hud.note(target.map { "\"\($0.name)\" is \($0.state). Pick another session from the menu bar." } ?? "No Claude session is open. Start one with claude, then type to it here.", hideAfter: 7)
            return
        }
        if hud.chat.msgs.isEmpty { loadRecent(t) }
        if !awaiting { hud.header(t.name.uppercased(), .secondary) }
        render(); hud.focusBox()
    }
    /// What was typed in the card goes exactly where spoken words go, through the same checks.
    func sendTyped(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !listening, !busyToggle else { return }
        guard let t = target, t.deliverable else {
            hud.note(target.map { "\"\($0.name)\" is \($0.state). Pick another session from the menu bar." } ?? "No Claude session is open. Start one with claude, then send this.", hideAfter: 7)
            return
        }
        if let why = typedRefusal(text) { hud.note(why, hideAfter: 7); return }
        // The card can still show another session's thread (the one it followed closed, or can't take words right now).
        // Show where this would go first; the words stay in the box and a second Return sends them.
        if !hud.chat.msgs.isEmpty, !tailID.isEmpty, tailID != t.id {
            vlog("typed: the card showed another session; now showing \(t.name)")
            hud.chat.msgs = []; tail = nil; tailID = ""; awaiting = false; hud.chat.working = false
            loadRecent(t); if tailID.isEmpty { tailID = t.id }
            hud.header("NOW TALKING TO  \(t.name.uppercased())", .secondary)
            hud.note("This will go to \"\(t.name)\". Press Return again to send it there.", hideAfter: 8)
            return
        }
        stopSpeaking()
        hud.wake(); hud.chat.draft = ""
        talkingToID = t.id; stickyID = t.id
        vlog("typed: \(said(text))")
        typedSent = sanitize(text)
        send(text)
    }
    /// The ✕ on the card: out of the way, and quiet.
    func closeCard() {
        vlog("card closed")
        stopSpeaking()
        if listening { cancelListening("Cancelled.") }      // closing it never leaves the microphone on out of sight
        hud.dismiss(); render()
    }
    /// Copy, paste, undo and select-all in the typing box need an Edit menu to exist, even though a menu-bar app never shows it.
    func installEditMenu() {
        let main = NSMenu()
        // The app menu only shows while the Settings or setup window is open. No ⌘Q on purpose: with the keyboard in the
        // typing box, a ⌘Q meant for the app underneath would quit VoiceKey instead.
        let appItem = NSMenuItem(); let appMenu = NSMenu(title: "VoiceKey")
        let settings = NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ","); settings.target = self
        appMenu.addItem(settings); appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit VoiceKey", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        appItem.submenu = appMenu; main.addItem(appItem)
        let editItem = NSMenuItem(); let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit; main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: sessions

    func refresh() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = scanSessions()
            DispatchQueue.main.async {
                guard let self, !self.menuOpen, found != self.sessions else { return }
                self.sessions = found; self.rebuildSessionMenu(); self.render()
            }
        }
    }

    var menuOpen = false
    func menuWillOpen(_ menu: NSMenu) { guard menu === self.menu else { return }; menuOpen = true; loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off; sessions = scanSessions(); rebuildSessionMenu(); rebuildMicMenu(); render() }
    func menuDidClose(_ menu: NSMenu) { if menu === self.menu { menuOpen = false } }

    func rebuildSessionMenu() {
        menu.items.filter { $0.tag == 77 }.forEach { menu.removeItem($0) }
        var at = menu.index(of: talkHeader) + 1
        let current = target
        for s in sessions.prefix(12) {
            let mi = NSMenuItem(title: s.name, action: #selector(pickItem(_:)), keyEquivalent: "")
            mi.target = self; mi.tag = 77; mi.representedObject = s.id
            mi.state = s.id == current?.id ? .on : .off
            mi.subtitle = s.folder.isEmpty ? s.state : "\(s.state)  ·  \(s.folder)"
            mi.isEnabled = s.deliverable
            menu.insertItem(mi, at: at); at += 1
        }
        if sessions.isEmpty {
            let none = NSMenuItem(title: "No Claude session is open", action: nil, keyEquivalent: ""); none.tag = 77; none.isEnabled = false
            menu.insertItem(none, at: at)
        }
    }

    @objc func pickItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let s = sessions.first(where: { $0.id == id }) else { return }
        pick(s)
    }
    func pick(_ s: CSession) {
        pickedID = s.id; UserDefaults.standard.set(s.id, forKey: "pickedSession")
        // the pick wins at once: words being spoken now go to it, and a reply still coming from the old one is let go
        talkingToID = listening ? s.id : nil; stickyID = s.id
        awaitedID = ""; awaitedMissingSince = nil; sentText = ""
        vlog("picked \(s.name) (\(s.id.prefix(8)))")
        hud.wake()
        rebuildSessionMenu(); render()
        hud.chat.msgs = []; tail = nil; tailID = ""; awaiting = false; hud.chat.working = false; hud.chat.note = ""
        loadRecent(s)
        hud.header(listening ? "TO  \(s.name.uppercased())" : "NOW TALKING TO  \(s.name.uppercased())", listening ? .red : .secondary)
        hud.show(hideAfter: listening ? nil : 5)
    }

    /// The last few messages of that session, so the thread is not empty.
    func loadRecent(_ s: CSession) {
        hud.chat.atBottom = true; hud.chat.unseen = 0
        guard let url = transcriptURL(s.id) else { return }
        let t = Tail(url: url, fromEnd: true, back: 400_000)
        var recent: [Msg] = []
        for l in t.read() { switch l { case .me(let x): recent.append(Msg(role: .me, text: plain(x, limit: 600))); case .claude(let x): recent.append(Msg(role: .claude, text: x)); case .tool: break } }
        hud.chat.msgs = Array(recent.suffix(8))
        hud.chat.atBottom = true; hud.chat.unseen = 0; hud.chat.jumpRequest += 1
        tail = t; tailID = s.id
    }

    // MARK: listening

    @objc func toggle() {
        guard !busyToggle else { vlog("toggle ignored (still switching)"); return }
        vlog("toggle listening=\(listening)")
        stopSpeaking(); hud.wake()
        if listening { stopListening() } else { startListening() }
    }

    // Tap Option+Z to start and tap again to send; or hold it, talk, and let go to send.
    var pressedAt = Date.distantPast
    var startedByPress = false
    func keyDown() {
        // while the reply is being read out, the hotkey only stops the voice
        if synthesizer != nil { stopSpeaking(); startedByPress = false; vlog("hotkey: voice stopped"); return }
        pressedAt = Date(); startedByPress = !listening && !busyToggle
        toggle()
    }
    func keyUp() {
        let wasPress = startedByPress; startedByPress = false
        let heldFor = Date().timeIntervalSince(pressedAt)
        vlog("key up after \(String(format: "%.2f", heldFor)) s, listening for \(listening ? String(format: "%.2f", Date().timeIntervalSince(listenStartedAt)) : "-") s")
        // Hold-to-talk only when the key was kept down well after the mic really began (it can take a second or two to start).
        // A tap, a slow tap, or a release while the mic is still starting all just leave it listening.
        guard UserDefaults.standard.object(forKey: "holdToTalk") as? Bool ?? true, wasPress, listening, !busyToggle, Date().timeIntervalSince(listenStartedAt) > 1.5, heldFor > 1.5 else { return }
        stopListening()
    }
    var listenStartedAt = Date.distantPast

    /// Stop the microphone and send nothing. Whatever was heard goes to the clipboard, so it is never lost.
    func cancelListening(_ why: String) {
        guard listening, let l = listen else { return }
        vlog("cancel listening: \(why)")
        listening = false; listen = nil; autoSend?.cancel(); levelTimer?.invalidate(); hud.chat.meter.level = 0; hud.chat.listening = false
        if !awaiting { talkingToID = nil }
        mic.stop(); setEscape(false); render()
        let heard = String(l.text.dropFirst(min(sentSoFar, l.text.count))).trimmingCharacters(in: .whitespaces)
        Task { _ = await l.finish() }
        hud.chat.msgs.removeAll { $0.state == .live }
        if !heard.isEmpty { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(heard, forType: .string) }
        hud.header((target?.name ?? "VoiceKey").uppercased(), .secondary)
        hud.note(heard.isEmpty ? why : "\(why) What you said is on the clipboard.", hideAfter: 3)
    }

    func startListening() {
        guard let t = target, t.deliverable else {
            hud.header("VOICEKEY", .secondary)
            hud.note(target.map { "\"\($0.name)\" is \($0.state). Pick another session from the menu bar." } ?? "No Claude session is open. Start one with claude, then press \(hotkeyLabel).", hideAfter: 7)
            return
        }
        busyToggle = true; talkingToID = t.id; stickyID = t.id
        hud.dropKeyboard()      // the typing box goes away while the mic is on; what was typed in it is kept
        // The mic can need half a second to wake after sitting idle: show that right away, and turn red when it can really hear you.
        hud.chat.note = ""; hud.header("GETTING READY…", .orange); hud.show(hideAfter: 8)
        let begin: (@escaping (Bool) -> Void) -> Void = { done in
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { done(true) }
            else { AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { done(ok) } } }
        }
        begin { [weak self] ok in
            do {
                guard let self else { return }
                guard ok else { self.busyToggle = false; self.talkingToID = nil; self.hud.note("VoiceKey needs the microphone: System Settings → Privacy & Security → Microphone.", hideAfter: 8); return }
                let l = Listen()
                l.onWords = { [weak self, weak l] done, tentative in guard let self, let l, self.listen === l else { return }; self.heard(done: done, tentative: tentative) }
                let t0 = Date(); let dev = self.chosenMic(); let t1 = Date()
                do { try self.mic.start(into: l, device: dev); vlog("mic start: choose device \(Int(t1.timeIntervalSince(t0) * 1000)) ms, engine \(Int(Date().timeIntervalSince(t1) * 1000)) ms") } catch {
                    self.busyToggle = false; self.talkingToID = nil; vlog("mic failed: \(error.localizedDescription)")
                    self.hud.note("The microphone would not start: \(error.localizedDescription)", hideAfter: 6); return
                }
                self.listen = l; self.listening = true; self.sentSoFar = 0; self.busyToggle = false
                self.lastWordAt = Date(); self.listenStartedAt = Date(); self.setEscape(true); self.hud.chat.listening = true
                vlog("listening started \(Int(Date().timeIntervalSince(self.pressedAt) * 1000)) ms after the key press")
                self.restarts = 0; self.lastRestart = .distantPast
                self.mic.onChange = { [weak self, weak l] in
                    guard let self, let l, self.listen === l, self.listening else { return }
                    // Starting a Bluetooth mic makes macOS announce a hardware change while it settles, and the engine usually keeps
                    // running through it. Only act if the engine really stopped, at most once a second, at most three times.
                    guard !self.mic.engineRunning, Date().timeIntervalSince(self.lastRestart) > 1.0 else { return }
                    self.restarts += 1; self.lastRestart = Date()
                    if self.restarts > 3 { self.cancelListening("The microphone keeps switching. Check System Settings → Sound → Input."); return }
                    vlog("audio hardware changed and the engine stopped; restart \(self.restarts)")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak l] in
                        guard let self, let l, self.listen === l, self.listening else { return }
                        do { try self.mic.start(into: l, device: self.chosenMic()) } catch { self.cancelListening("The microphone stopped.") }
                    }
                }
                self.hud.chat.note = ""
                self.hud.header("TO  \(t.name.uppercased())", .red)
                // the mic is live: the card shows it even if it was closed while getting ready, and the keyboard is not left in a hidden box
                self.hud.wake(); self.hud.dropKeyboard()
                self.hud.show(hideAfter: nil); self.render()
                self.levelTimer?.invalidate()
                self.levelTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self, weak l] _ in
                    guard let self else { return }
                    self.hud.chat.meter.level = CGFloat(min(sqrt(Double(l?.peak ?? 0)) * 2.2, 1))
                    // a forgotten open microphone turns itself off
                    if self.listening, Date().timeIntervalSince(self.lastWordAt) > 90 {
                        self.lastWordAt = Date(); self.stopListening()
                        self.hud.note("The mic turned itself off after 90 seconds without words.", hideAfter: 6)
                    }
                }
                self.watchForSilence(l)
                Task {
                    if await l.begin() { return }
                    await MainActor.run {
                        guard self.listen === l else { return }
                        self.mic.stop(); self.listening = false; self.listen = nil; self.talkingToID = nil; self.levelTimer?.invalidate(); self.setEscape(false); self.hud.chat.listening = false; self.render()
                        self.hud.header("VOICEKEY", .secondary)
                        self.hud.note("Speech recognition is not available. Turn on Dictation once in System Settings → Keyboard so macOS downloads it.", hideAfter: 10)
                    }
                }
            }
        }
    }

    // MARK: microphone choice

    var micUID: String = UserDefaults.standard.string(forKey: "micUID") ?? ""    // "" = automatic
    var silentUID = ""                    // a mic that gave pure silence; skipped for a while
    var silentUntil = Date.distantPast
    let micItem = NSMenuItem(title: "Microphone", action: nil, keyEquivalent: "")

    /// The mic to open: the one picked in the menu; on Automatic the system's input, unless that one just proved silent.
    func chosenMic() -> InputDevice? {
        let all = inputDevices()
        if !micUID.isEmpty, let d = all.first(where: { $0.uid == micUID }) { return d }
        if Date() < silentUntil, let d = all.first(where: { $0.builtIn }) { return d }
        return nil
    }

    /// A connected but unused headset (AirPods out of the ears) sends exact silence. If nothing at all arrives in the
    /// first moment, switch to the Mac's own microphone and keep listening.
    func watchForSilence(_ l: Listen) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak l] in
            // healthy = audio is arriving and it is not pure digital silence. Anything else (AirPods that gave nothing at all,
            // or sent exact silence) switches to the Mac's own microphone.
            guard let self, let l, self.listen === l, self.listening, !(l.buffers >= 3 && l.top >= 0.00002) else { return }
            guard (self.mic.device ?? systemInputDevice())?.builtIn != true, let builtIn = inputDevices().first(where: { $0.builtIn }) else {
                self.hud.note("The microphone is sending no sound at all. Check System Settings → Sound → Input.", hideAfter: 8); return
            }
            vlog("mic gave no usable sound (\(l.buffers) buffers), switching to \(builtIn.name)")
            let was = (self.mic.device ?? systemInputDevice())?.name ?? "That mic"      // named before the switch: afterwards the device is the Mac's own
            do {
                l.resetLevels(); try self.mic.start(into: l, device: builtIn)
                self.silentUntil = Date().addingTimeInterval(900)
                self.hud.note("\(was) gave no sound, so I'm using the \(builtIn.name). Go ahead.", hideAfter: 5)
                self.watchForSilence(l)      // and look again: if the Mac's own mic is silent too, say so
            } catch {
                vlog("fallback mic failed: \(error.localizedDescription)")
                self.cancelListening("No microphone would start. Check System Settings → Sound → Input.")
            }
        }
    }

    func rebuildMicMenu() {
        let sub = NSMenu(); sub.autoenablesItems = false
        let auto = NSMenuItem(title: "Automatic", action: #selector(pickMic(_:)), keyEquivalent: ""); auto.target = self; auto.representedObject = ""; auto.state = micUID.isEmpty ? .on : .off
        auto.subtitle = "the Mac's input; the built-in mic if that one is silent"
        sub.addItem(auto); sub.addItem(.separator())
        for d in inputDevices() {
            let mi = NSMenuItem(title: d.name, action: #selector(pickMic(_:)), keyEquivalent: ""); mi.target = self; mi.representedObject = d.uid; mi.state = d.uid == micUID ? .on : .off
            sub.addItem(mi)
        }
        micItem.submenu = sub
    }
    @objc func pickMic(_ sender: NSMenuItem) {
        micUID = (sender.representedObject as? String) ?? ""; UserDefaults.standard.set(micUID, forKey: "micUID"); silentUntil = .distantPast
        vlog("microphone -> \(micUID.isEmpty ? "automatic" : sender.title)")
    }

    /// Words so far. The settled part not yet sent, plus the part still changing, is the live bubble.
    var lastWordAt = Date()
    var stopToken = 0
    var restarts = 0
    var lastRestart = Date.distantPast
    /// Off by default: the mic stays open until you tap again, so you can pause and think. Turn on with
    ///   defaults write com.jeremiahsleman.voicekey autosend -bool true
    var autoSendOn: Bool { UserDefaults.standard.bool(forKey: "autosend") }
    var autoSendDelay: Double { UserDefaults.standard.object(forKey: "autosendDelay") as? Double ?? 3.0 }
    func heard(done: String, tentative: String) {
        lastWordAt = Date()
        let fresh = String(done.dropFirst(min(sentSoFar, done.count))).trimmingCharacters(in: .whitespaces)
        let live = (fresh + " " + tentative).trimmingCharacters(in: .whitespaces)
        if !live.isEmpty { showLive(live) }
        // mic left on: once a sentence has settled and nothing new comes for a moment, send it without a key press
        autoSend?.cancel()
        guard autoSendOn, tentative.isEmpty, !fresh.isEmpty, listening else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.listening, let l = self.listen, l.tentative.isEmpty else { return }
            let now = String(l.done.dropFirst(min(self.sentSoFar, l.done.count))).trimmingCharacters(in: .whitespaces)
            guard !now.isEmpty else { return }
            self.sentSoFar = l.done.count
            if fillerOnly(now) { vlog("auto-send skipped a filler-only result"); self.hud.chat.msgs.removeAll { $0.state == .live }; return }
            self.send(now)
        }
        autoSend = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autoSendDelay, execute: work)
    }

    func showLive(_ text: String) {
        if let i = hud.chat.msgs.lastIndex(where: { $0.state == .live }) { hud.chat.msgs[i].text = text }
        else { hud.chat.msgs.append(Msg(role: .me, text: text, state: .live)); hud.chat.trim() }
        hud.show(hideAfter: listening ? nil : 20)
    }

    func stopListening() {
        guard let l = listen else { mic.stop(); listening = false; hud.chat.listening = false; setEscape(false); render(); return }
        busyToggle = true; listening = false; autoSend?.cancel(); levelTimer?.invalidate(); hud.chat.meter.level = 0; hud.chat.listening = false
        mic.stop(); setEscape(false); render()
        stopToken += 1; let token = stopToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in if let self, self.stopToken == token, self.busyToggle, !self.listening { vlog("stop took too long, unlocking the hotkey"); self.busyToggle = false } }
        hud.header("SENDING…", .orange)
        let already = sentSoFar
        Task {
            let all = await l.finish()
            await MainActor.run {
                guard self.listen === l else { vlog("an old stop finished after a new listen began, ignored"); return }
                self.listen = nil; self.busyToggle = false
                var rest = String(all.dropFirst(min(already, all.count))).trimmingCharacters(in: .whitespaces)
                // under ~0.4 s of audio, or only "uh"/"I": a bumped key or a noise, not something to send
                if !rest.isEmpty, l.buffers < 4 || fillerOnly(rest) { vlog("dropped a stray \(rest.count)-character result (\(l.buffers) buffers)"); rest = "" }
                vlog("heard (\(self.mic.device?.name ?? "system mic"), \(l.buffers) buffers, \(l.inFormat), loudest \(String(format: "%.4f", l.top))): \(said(rest))")
                if rest.isEmpty {
                    if !self.awaiting { self.talkingToID = nil }
                    self.hud.chat.msgs.removeAll { $0.state == .live }
                    if already == 0, self.sentAt < self.listenStartedAt { self.hud.header("VOICEKEY", .secondary); self.hud.note(l.buffers < 3 ? "No sound reached VoiceKey from \(self.mic.device?.name ?? "the mic"). Pick another mic in the menu bar menu." : "I didn't catch any words. Tap \(hotkeyLabel), wait for red, then talk.", hideAfter: 7) }
                    else { self.hud.header((self.target?.name ?? "VoiceKey").uppercased(), self.awaiting ? .green : .secondary); self.hud.show(hideAfter: self.awaiting ? 180 : 4) }
                    return
                }
                self.send(rest)
            }
        }
    }

    // MARK: sending

    func send(_ raw: String) {
        let text = sanitize(raw)
        guard !text.isEmpty else { hud.chat.msgs.removeAll { $0.state == .live }; return }
        let i = hud.chat.msgs.lastIndex(where: { $0.state == .live }) ?? { hud.chat.msgs.append(Msg(role: .me, text: text)); return hud.chat.msgs.count - 1 }()
        hud.chat.msgs[i].text = text; hud.chat.msgs[i].state = .sending
        // Words go to the session they were spoken to, never quietly to another one. If it's missing, look once more
        // (a scan can catch a session file half-written) before giving up.
        var chosen: CSession? = target
        if let id = talkingToID, chosen?.id != id {
            sessions = scanSessions()
            chosen = sessions.first { $0.id == id }
            if chosen == nil { hud.chat.msgs[i].state = .failed; talkingToID = nil; fail("That Claude session isn't open anymore, so nothing was sent.", text); return }
        }
        guard let t = chosen else { hud.chat.msgs[i].state = .failed; fail("No Claude session is open.", text); return }
        // start reading the transcript from where it ends now, so only what comes after these words is shown
        if tailID != t.id || tail == nil { tail = transcriptURL(t.id).map { Tail(url: $0, fromEnd: true) }; tailID = t.id } else { drain() }
        let id = hud.chat.msgs[i].id
        // Watch for these words from now: Claude can answer before the send routine has even returned.
        sentText = text; echoSeen = false; lastReply = ""; replySinceSend = ""; sentAt = Date(); awaitedID = t.id; awaitedMissingSince = nil
        // still not typed after a few seconds: macOS is almost certainly holding it behind its permission question
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.hud.chat.msgs.first(where: { $0.id == id })?.state == .sending, t.host != .vscode, t.host != .cursor else { return }
            let bundle = t.host == .terminal ? "com.apple.Terminal" : t.host == .iterm ? "com.googlecode.iterm2" : "com.mitchellh.ghostty"
            guard automationPermission(bundle, ask: false) == -1744 else { return }
            self.hud.note("Waiting for macOS: click Allow on \"VoiceKey wants to control \(t.host.name)\". Your words will go through right after.", hideAfter: 60)
        }
        deliverAsync(text, to: t) { [weak self] result, ms in
            guard let self else { return }
            vlog("deliver to \(t.name) -> \(result) in \(ms) ms: \(said(text))")
            func mark(_ st: Msg.State) { if let k = self.hud.chat.msgs.firstIndex(where: { $0.id == id }) { self.hud.chat.msgs[k].state = st } }
            if result != .sent, self.sentText == text { self.sentText = "" }
            switch result {
            case .sent:
                mark(.sent); self.hud.chat.sentPulse += 1
                if self.typedSent == text { self.typedSent = nil }
                self.awaiting = true; self.sawBusy = false
                self.hud.chat.working = true; self.hud.chat.activity = ""
                if !self.listening { self.hud.header(t.name.uppercased(), .green) }
                self.hud.show(hideAfter: self.listening ? nil : 180)
            case .paused: mark(.failed); self.fail("\"\(t.name)\" is paused. Type fg in its \(t.host.name) tab, then send it again.", text)
            case .asking: mark(.failed); self.fail("Claude is asking a question in \"\(t.name)\". Answer it in \(t.host.name) first, then send it again.", text)
            case .inCommand: mark(.failed); self.fail("The prompt in \"\(t.name)\" has a command started (it begins with ! or /). Clear it in \(t.host.name) first, then send this again.", text)
            case .midStep: mark(.failed); self.fail("Claude is in the middle of a step in \(t.host.name), and VoiceKey can't see that screen to know whether it's asking you something. Try again when it's done.", text)
            case .gone: mark(.failed); self.fail("That Claude session has closed. Pick another from the menu bar.", text)
            case .noTab: mark(.failed); self.fail(t.host.supported ? "VoiceKey couldn't find the \(t.host.name) tab for \"\(t.name)\"." : "\"\(t.name)\" runs in \(t.host.name), which VoiceKey can't type into. It works with Terminal, iTerm2, Ghostty, VS Code and Cursor.", text)
            case .ambiguous: mark(.failed); self.fail("Several Ghostty tabs are in the same folder as \"\(t.name)\", and VoiceKey can't tell which one is Claude.", text)
            case .noBridge: mark(.failed); self.fail("To type into \(t.host.name), VoiceKey needs its small bridge extension. Install it from VoiceKey Settings → Terminals, then try again.", text)
            case .notAllowed: mark(.failed); self.fail("VoiceKey isn't allowed to type into \(t.host.name) yet. Click Allow on the macOS question, or switch it on in System Settings → Privacy & Security → Automation → VoiceKey.", text)
            case .failed(let why): mark(.failed); self.fail("Could not send: \(why)", text)
            }
        }
    }

    func fail(_ why: String, _ text: String) {
        vlog("send failed: \(why)")
        if !listening && !awaiting { talkingToID = nil }
        if !listening { hud.header("NOT SENT", .red) }
        if typedSent == text, hud.chat.draft.isEmpty {       // it was typed: back in the box, and the clipboard is left alone
            typedSent = nil; hud.chat.draft = text
            hud.note(why + " Your words are back in the box.", hideAfter: 10); return
        }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
        hud.note(why + " Your words are on the clipboard.", hideAfter: 10)
    }

    // MARK: Claude's reply

    var lastLineAt = Date.distantPast   // when the transcript last gained a line
    var echoSeen = false                // the sent words have shown up in the transcript: what follows answers them
    var sentText = ""
    var lastReplyID: UUID?
    var replySinceSend = ""             // Claude's latest text since the words went out, whether or not the words were seen coming back
    var replySinceSendID: UUID?

    /// New transcript lines into the thread.
    func drain() {
        let fresh = tail?.read() ?? []
        if !fresh.isEmpty { lastLineAt = Date() }
        for line in fresh {
            switch line {
            case .claude(let text):
                let m = Msg(role: .claude, text: text)
                hud.chat.msgs.append(m); hud.chat.trim(); hud.chat.activity = ""
                replySinceSend = text; replySinceSendID = m.id
                if echoSeen || !awaiting { lastReply = text; lastReplyID = m.id }
                if !hud.chat.pinned || awaiting { hud.show(hideAfter: awaiting ? 180 : 12) }
            case .tool(let name):
                if awaiting { hud.chat.activity = name.hasPrefix("mcp__") ? "using a tool" : name }
            case .me(let text):
                // the user's own words coming back from the transcript: already shown when they were sent
                let clean = plain(text, limit: 600)
                if !sentText.isEmpty, echoMatches(clean, sent: sentText) { echoSeen = true; lastReply = ""; replySinceSend = "" }
                if !hud.chat.msgs.suffix(6).contains(where: { $0.role == .me && (clean.hasPrefix($0.text.prefix(40)) || $0.text.hasPrefix(clean.prefix(40))) }) {
                    hud.chat.msgs.append(Msg(role: .me, text: clean)); hud.chat.trim()
                }
            }
        }
    }

    func pollReply() {
        guard awaiting || hud.chat.pinned else { return }
        // While a reply is awaited, only the session the words went to counts. If it closes, stop: never fall through
        // to another session and show (or read aloud) its messages as the answer.
        let found = awaiting ? sessions.first(where: { $0.id == awaitedID }) : target
        if awaiting, found == nil {
            if awaitedMissingSince == nil { awaitedMissingSince = Date() }
            if Date().timeIntervalSince(awaitedMissingSince!) > 4 {
                awaiting = false; hud.chat.working = false; hud.chat.activity = ""; talkingToID = nil; awaitedMissingSince = nil
                vlog("the session closed before its reply was done")
                hud.note("That Claude session closed before it finished answering.", hideAfter: 7)
            }
            return
        }
        awaitedMissingSince = nil
        guard let t = found else { return }
        if tailID != t.id || tail == nil {
            guard let url = transcriptURL(t.id) else { return }      // a brand-new session has no transcript until its first prompt
            // from the start only for a new transcript (it appeared after the words were sent); never re-read a long one
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
            tail = Tail(url: url, fromEnd: !awaiting || size > 2_000_000); tailID = t.id
        }
        drain()
        guard awaiting else { return }
        if t.status == "busy" { sawBusy = true }
        let waited = Date().timeIntervalSince(sentAt)
        if !echoSeen && waited > 45 {     // never saw the words come back (transcript format changed?): stop insisting
            echoSeen = true
            if lastReply.isEmpty { lastReply = replySinceSend; lastReplyID = replySinceSendID }
        }
        // Done when the reply is in and the transcript has been quiet while Claude is not working. Replies can finish in under a
        // second, faster than the status file can show "busy", so busy is not required. A long job keeps writing lines or stays busy.
        let quiet = Date().timeIntervalSince(lastLineAt)
        // No text at all after half a minute of quiet (Claude only ran a tool, or the words never took): stop waiting.
        let finished = echoSeen && t.status != "busy" && ((!lastReply.isEmpty && quiet > (sawBusy ? 1.0 : 2.0)) || (quiet > 30 && waited > 30))
        if finished || waited > 1800 {
            awaiting = false; hud.chat.working = false; hud.chat.activity = ""; if !listening { talkingToID = nil }
            vlog("reply done after \(String(format: "%.1f", waited)) s (\(lastReply.count) chars)")
            if !listening { hud.wake(); hud.header(t.name.uppercased(), .secondary); hud.show(hideAfter: 14) }
            if speak, !lastReply.isEmpty, !listening { say(lastReply, id: lastReplyID) }
        }
    }

    // MARK: speaking (only when switched on in the menu)

    @objc func toggleSpeak() {
        speak.toggle(); vlog("speak replies -> \(speak)")
        if !speak { stopSpeaking() }
        render()
        if !listening { hud.header("VOICEKEY", .secondary) }
        hud.note(speak ? "Claude's replies will be read out loud. \(hotkeyLabel) or Esc stops the voice." : "Replies are text only.")
    }
    /// Reads a reply aloud in the Mac's own voice (System Settings → Accessibility → Spoken Content), lighting up the words as they are said.
    func say(_ text: String, id: UUID?) {
        stopSpeaking()
        guard !listening else { return }      // the mic would hear it and send Claude's own words back
        let spoken = speechText(text)
        let synth = NSSpeechSynthesizer(); synth.delegate = self
        hud.chat.speakingID = id; hud.chat.spokenUpTo = 0
        // Bluetooth headphones sleep between sounds and need about half a second to wake: without this lead-in of
        // silence the first words ("A cl…") are lost. The read-along subtracts it again.
        if synth.startSpeaking(speechLead + spoken) { synthesizer = synth; setEscape(true); hud.show(hideAfter: nil) } else { hud.chat.speakingID = nil; vlog("speech would not start") }
    }
    func stopSpeaking() {
        synthesizer?.stopSpeaking(); synthesizer = nil
        if hud.chat.speakingID != nil { hud.chat.speakingID = nil }
        if !listening { setEscape(false) }
    }
    var synthesizer: NSSpeechSynthesizer?
    let speechLead = "[[slnc 600]] "
    func speechSynthesizer(_ sender: NSSpeechSynthesizer, willSpeakWord characterRange: NSRange, of string: String) {
        guard sender === synthesizer else { return }
        let ns = string as NSString, lead = (speechLead as NSString).length
        let end = min(NSMaxRange(characterRange), ns.length)
        guard end > lead else { return }
        hud.chat.spokenUpTo = ns.substring(with: NSRange(location: lead, length: end - lead)).count
    }
    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedSpeaking: Bool) {
        guard sender === synthesizer else { return }
        synthesizer = nil; hud.chat.speakingID = nil
        if !listening { setEscape(false) }
        if !listening, !awaiting { hud.show(hideAfter: 6) }
    }

    @objc func togglePin() {
        hud.setPinned(!hud.chat.pinned)
        if hud.chat.pinned, hud.chat.msgs.isEmpty, let t = target { loadRecent(t) }
        if hud.chat.pinned, !listening, !awaiting { hud.header((target?.name ?? "VoiceKey").uppercased(), .secondary) }
        render()
    }

    // MARK: menu bar

    func render() {
        guard item != nil else { return }
        item.button?.image = menuGlyph(listening: listening)
        let name = target?.name
        stateItem.title = !hotKeyOK ? "\(hotkeyLabel) is taken by another app. Pick another in Settings." : (listening ? "Listening → \(name ?? "")  (Esc cancels)" : (name.map { "Mic off. \(hotkeyLabel) talks to \($0)" } ?? "Mic off. No Claude session open"))
        toggleItem.title = listening ? "Stop and send  (\(hotkeyLabel))" : "Start listening  (\(hotkeyLabel))"
        speakItem.state = speak ? .on : .off
        pinItem.state = hud.chat.pinned ? .on : .off
        typeItem.isEnabled = !listening
        let can = target?.deliverable == true
        if hud.chat.canType != can { hud.chat.canType = can }
        let to = can ? (target?.name ?? "") : ""
        if hud.chat.toName != to { hud.chat.toName = to }
    }

    // MARK: hotkey (Option+Z). Carbon hotkeys need no Accessibility permission.

    var escapeKey: EventHotKeyRef?
    var hotKeyOK = true
    var handlerInstalled = false
    func registerHotKey() {
        if !handlerInstalled { handlerInstalled = true; installHotKeyHandler() }
        if let k = hotKey { UnregisterEventHotKey(k); hotKey = nil }
        let d = UserDefaults.standard
        var code = d.object(forKey: "hotKeyCode") as? Int ?? defaultHotKeyCode
        var mods = d.object(forKey: "hotKeyMods") as? Int ?? optionKey
        if !validHotKey(code: code, mods: mods) {      // a hand-edited or broken setting: fall back to ⌥Z
            vlog("saved shortcut \(code)/\(mods) is not usable, using ⌥Z")
            code = defaultHotKeyCode; mods = optionKey
            for k in ["hotKeyCode", "hotKeyMods", "hotKeyLabel"] { d.removeObject(forKey: k) }
        }
        let id = EventHotKeyID(signature: OSType(0x564B_4559), id: 1)   // 'VKEY'
        let status = RegisterEventHotKey(UInt32(code), UInt32(mods), id, GetApplicationEventTarget(), 0, &hotKey)
        hotKeyOK = status == noErr
        vlog(status == noErr ? "\(hotkeyLabel) registered" : "\(hotkeyLabel) could NOT be registered (\(status))")
    }
    func pauseHotKey(_ paused: Bool) {
        if paused { if let k = hotKey { UnregisterEventHotKey(k); hotKey = nil } } else { registerHotKey() }
    }
    /// Switch to a new hotkey; if another app already has it, keep the old one and say no.
    func setHotKey(code: Int, mods: Int, label: String) -> Bool {
        let d = UserDefaults.standard
        let old = (d.object(forKey: "hotKeyCode"), d.object(forKey: "hotKeyMods"), d.object(forKey: "hotKeyLabel"))
        d.set(code, forKey: "hotKeyCode"); d.set(mods, forKey: "hotKeyMods"); d.set(label, forKey: "hotKeyLabel")
        registerHotKey()
        if !hotKeyOK {
            for (k, v) in [("hotKeyCode", old.0), ("hotKeyMods", old.1), ("hotKeyLabel", old.2)] { if let v { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
            registerHotKey(); render(); return false
        }
        render(); setup.objectWillChange.send(); return true
    }
    func installHotKeyHandler() {
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            let me = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed); let which = id.id
            DispatchQueue.main.async {
                if which == 2 { if down { if me.synthesizer != nil { me.stopSpeaking() } else { me.cancelListening("Cancelled.") } } }
                else if down { me.keyDown() } else { me.keyUp() }
            }
            return noErr
        }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), nil)
    }
    /// Escape cancels, but only while the mic is on: the key belongs to every other app the rest of the time.
    func setEscape(_ on: Bool) {
        if on, escapeKey == nil { RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: OSType(0x564B_4559), id: 2), GetApplicationEventTarget(), 0, &escapeKey) }
        else if !on, let k = escapeKey { UnregisterEventHotKey(k); escapeKey = nil }
    }

    // MARK: demo (for looking at the thread without talking)

    func demo(_ what: String) {
        switch what {
        case "clear": hud.chat.msgs = []; hud.chat.working = false; hud.chat.note = ""; hud.hide()
        case "listen": hud.header("LISTENING  →  FIX THE FLAKY DEPLOY", .red); hud.chat.msgs.append(Msg(role: .me, text: "Can you check why the deploy", state: .live)); hud.show(hideAfter: nil)
        case "sent":
            if let i = hud.chat.msgs.lastIndex(where: { $0.state == .live }) { hud.chat.msgs[i].text = "Can you check why the deploy failed last night?"; hud.chat.msgs[i].state = .sent }
            hud.header("FIX THE FLAKY DEPLOY", .green); hud.chat.working = true; hud.chat.activity = "Bash"; hud.show(hideAfter: nil)
        case "reply":
            hud.chat.working = false
            hud.chat.msgs.append(Msg(role: .claude, text: "The deploy failed because the **build step ran out of memory**. I raised the limit in `wrangler.toml` and re-ran it.\n\nIt's live now, and the site check passed."))
            hud.header("FIX THE FLAKY DEPLOY", .secondary); hud.show(hideAfter: nil)
        case "long":      // a thread taller than the card, to scroll
            hud.wake(); hud.chat.working = false
            hud.chat.msgs = (1...24).map { i in i % 2 == 1 ? Msg(role: .me, text: "Question number \(i): what does line \(i * 7) do?") : Msg(role: .claude, text: "Answer \(i). " + String(repeating: "This line explains the code in plain words. ", count: 3 + i % 4)) }
            hud.header("FIX THE FLAKY DEPLOY", .secondary); hud.show(hideAfter: nil)
        case "more": hud.chat.msgs.append(Msg(role: .claude, text: "One more reply, number \(hud.chat.msgs.count + 1). It arrived while you were reading further up.")); hud.show(hideAfter: nil)
        case "mine": hud.chat.msgs.append(Msg(role: .me, text: "And one more from me.")); hud.show(hideAfter: nil)
        case "note": hud.note("\"Docs cleanup\" is paused. Type fg in its Terminal tab, or pick another session from the mic menu.", hideAfter: 30)
        default: break
        }
    }
}

// MARK: - self-test from the command line (no window, no microphone)

func selfTest() -> Int32 {
    var failed = 0
    func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : "  [\(detail)]")"); if !ok { failed += 1 } }
    // sanitize: nothing that Claude Code or a shell would treat as a command can lead the line
    check("sanitize plain", sanitize("  hello   there \n") == "hello there")
    check("sanitize bang", sanitize("!rm -rf ~") == "rm -rf ~")
    check("sanitize slash", sanitize("/clear") == "clear")
    check("sanitize mixed lead", sanitize(" #!/ @ hello") == "hello")
    check("sanitize newlines and escapes", !sanitize("one\ntwo\r\nthree\u{1b}[A\u{03}").unicodeScalars.contains { $0.value < 32 || $0.value == 127 })
    check("sanitize only symbols", sanitize("!!! ///") == "")
    check("sanitize long", sanitize(String(repeating: "word ", count: 5000)).count <= 4000)
    check("sanitize keeps inner symbols", sanitize("what does a/b mean? it's 50% - right!") == "what does a/b mean? it's 50% - right!")
    // asking: a past prompt that began with "1." is not a question
    check("past numbered prompt is not asking", !tabIsAsking("❯ 1. fix the login page\n\n⏺ Done.\n\n❯ "))
    check("real choice list is asking", tabIsAsking(" Do you want to proceed?\n ❯ 1. Yes\n   2. No, and tell Claude what to do differently"))
    let realAsk = "  ⎿  $ touch /tmp/x/asked.txt\n────────\n Bash command\n Create a marker file\n╌╌╌╌╌╌╌╌\n touch /tmp/x/asked.txt\n╌╌╌╌╌╌╌╌\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, and always allow access to /tmp/x from this project\n   3. No\n tab to amend · ctrl+x r to report unwanted prompt · esc to cancel"
    check("real permission screen is asking", tabIsAsking(realAsk))
    check("permission screen that repeats the words is NOT pending", !inputStillPending(realAsk, "Use the Bash tool to run exactly this command: touch /tmp/x/asked.txt"))
    check("lowercase esc to cancel is asking", tabIsAsking("Pick a model\n  sonnet\n  opus\n esc to cancel"))
    // typed messages
    check("typed: a plain message goes", typedRefusal("fix the login page") == nil)
    check("typed: a slash command is refused, and named", typedRefusal("  /clear now")?.contains("/clear") == true)
    check("typed: a shell line is refused", typedRefusal("!rm -rf ~") != nil)
    check("typed: only symbols is refused", typedRefusal("  @@ ## ") != nil)
    check("typed: a slash inside is fine", typedRefusal("what does a/b mean?") == nil)
    // the typing box: there on hover or while in use, never while the mic is on
    do {
        let c = Chat()
        check("box: hidden by default", !c.boxShown)
        c.hover = true; check("box: shown on hover", c.boxShown)
        c.listening = true; check("box: never while listening", !c.boxShown)
        c.hover = false; c.draft = "half a thought"; check("box: hidden while listening even with a draft", !c.boxShown)
        c.listening = false; check("box: a draft alone does not bring it up", !c.boxShown)
        c.hover = true; check("box: the pointer brings it back with the draft", c.boxShown && c.draft == "half a thought"); c.hover = false
        c.draft = ""; c.typing = true; check("box: stays while it has the keyboard", c.boxShown)
    }
    // where the card may sit
    do {
        let v = NSRect(x: 0, y: 70, width: 1512, height: 879)
        let homeAt = NSPoint(x: v.maxX - Hud.size.width + 4, y: v.maxY - Hud.size.height - 2)
        check("card: the corner is a legal place", Hud.clamp(homeAt, in: v) == homeAt)
        let far = Hud.clamp(NSPoint(x: -5000, y: -5000), in: v, card: 500)
        check("card: dragged off the bottom left comes back on", far.x >= v.minX - 14 && far.y + Hud.size.height >= v.minY + 500, "\(far)")
        let up = Hud.clamp(NSPoint(x: 9000, y: 9000), in: v)
        check("card: dragged off the top right comes back on", up.x + Hud.size.width <= v.maxX + 14 && up.y + Hud.size.height <= v.maxY, "\(up)")
        let tiny = NSRect(x: 0, y: 0, width: 800, height: 240)
        check("card: a screen shorter than the card still gets a sane place", Hud.clamp(NSPoint(x: 100, y: -900), in: tiny, card: 600).y + Hud.size.height <= tiny.maxY)
        check("scroll: room is never negative", ScrollSpot(y: 0, content: 100, box: 300).room == 0 && ScrollSpot(y: 0, content: 900, box: 300).room == 600)
    }
    // probe matches the transcript's escaping
    check("probe escapes quotes", probe(#"say "hi" to C:\temp"#) == #"say \"hi\" to C:\\temp"#)
    let jsonLine = String(data: try! JSONSerialization.data(withJSONObject: ["content": #""Quoted" start, then more words"#]), encoding: .utf8)!
    check("probe found in a JSON line", jsonLine.contains(probe(#""Quoted" start, then more words"#)))
    check("probe of emoji and accents", #"{"content":"café 🎉 ok"}"#.contains(probe("café 🎉 ok")))
    // broken session files never crash or pass
    for (label, raw) in [("not json", "{oops"), ("empty", ""), ("pid as text", #"{"pid":"12","sessionId":"x"}"#), ("no id", #"{"pid":12}"#), ("array", "[1,2]"), ("huge pid", #"{"pid":99999999999,"sessionId":"x"}"#)] {
        check("session file \(label) is ignored", parseSession(Data(raw.utf8), states: [12: PState(tty: "ttys001", stat: "S+", comm: "claude", args: "claude")]) == nil)
    }
    // sending to a session that is gone, or to a pid that isn't Claude
    let ghost = CSession(pid: 999_999, id: "x", name: "ghost", cwd: "/", status: "idle", tty: "/dev/ttys099", foreground: true, stopped: false, updated: 0)
    check("dead session is gone", deliver("hello", to: ghost) == .gone)
    var me = ghost; me.pid = getpid()
    check("non-Claude pid is gone", deliver("hello", to: me) == .gone)
    check("chat session: cli is a chat", chatSession(kind: "interactive", entrypoint: "cli", args: { "" }))
    check("chat session: claude -p is not", !chatSession(kind: "interactive", entrypoint: "sdk-cli", args: { "claude" }))
    check("chat session: other kinds are not", !chatSession(kind: "background", entrypoint: "cli", args: { "claude" }))
    check("chat session: old version, plain claude", chatSession(kind: nil, entrypoint: nil, args: { "claude --model opus" }))
    check("chat session: old version, -p", !chatSession(kind: nil, entrypoint: nil, args: { "claude -p hello" }))
    check("chat session: old version, --print", !chatSession(kind: nil, entrypoint: nil, args: { "/usr/local/bin/claude --print --output-format json" }))
    check("chat session: a prompt that mentions -p inside quotes is one word to ps, still refused (safe side)", !chatSession(kind: nil, entrypoint: nil, args: { "claude -p" }))
    let oneShot = #"{"pid":12,"sessionId":"x","kind":"interactive","entrypoint":"sdk-cli"}"#
    check("claude -p session file is ignored", parseSession(Data(oneShot.utf8), states: [12: PState(tty: "ttys001", stat: "S+", comm: "claude", args: "claude -p hi")]) == nil)
    let chat = #"{"pid":12,"sessionId":"x","kind":"interactive","entrypoint":"cli"}"#
    check("chat session file is kept", parseSession(Data(chat.utf8), states: [12: PState(tty: "ttys001", stat: "S+", comm: "claude", args: "claude")]) != nil)
    let scr: PTree = [50: (49, "claude"), 49: (48, "zsh"), 48: (47, "SCREEN"), 47: (46, "screen"), 46: (45, "-bash"), 45: (44, "login"), 44: (1, "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal")]
    check("claude inside screen is not typed into", hostOf(50, scr) == .other("screen") && !Host.other("screen").supported)
    let tmx: PTree = [60: (59, "claude"), 59: (58, "-zsh"), 58: (1, "tmux: server")]
    check("claude inside tmux is not typed into", hostOf(60, tmx) == .other("tmux"))
    check("name: line breaks and tabs flattened", displayName("Fix\nthe\tlogin") == "Fix the login")
    check("name: direction override removed", !displayName("abc\u{202E}def").unicodeScalars.contains { $0.value == 0x202E })
    check("name: long name cut to 60", displayName(String(repeating: "word ", count: 50)).count == 60)
    check("name: only spaces becomes New session", parseSession(Data(#"{"pid":12,"sessionId":"x","name":" \n "}"#.utf8), states: [12: PState(tty: "ttys001", stat: "S+", comm: "claude", args: "claude")])?.name == "New session")
    check("ghostty: a shell in the same folder is never picked", pickGhosttyTerminal([["sh", "ttys002", "/x/api", "~/x/api"], ["cl", "ttys003", "/x/api", "✳ api"]], tty: "/dev/ttys003", cwd: "/x/api", name: "api") == "cl")
    check("unreadable session file counts as asking", sessionWaiting(999_999_999 as Int32))
    check("filler: lone I", fillerOnly("I")); check("filler: uh um", fillerOnly("Uh, um.")); check("filler: hmm", fillerOnly("Hmm?"))
    check("filler: punctuation only", fillerOnly(" . "))
    check("not filler: yes", !fillerOnly("yes")); check("not filler: hi", !fillerOnly("Hi")); check("not filler: continue", !fillerOnly("continue"))
    check("not filler: I agree", !fillerOnly("I agree")); check("not filler: a short ask", !fillerOnly("run the tests"))
    check("claude is Claude", isClaude("claude") && isClaude("/Users/x/.local/bin/claude") && isClaude("node"))
    check("padded ps name is Claude", isClaude("   claude"))
    check("live sessions are found", processStates([getpid()])[getpid()]?.comm.first?.isWhitespace == false)
    check("versioned claude is Claude", isClaude("/Users/x/.local/share/claude/versions/2.1.40"))
    check("desktop app helper is not Claude", !isClaude("/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper"))
    check("path with claude in a folder is not Claude", !isClaude("/private/tmp/claude-501/VoiceKey"))
    // bridge: nothing listening
    check("bridge with no socket answers nil", bridgeCall("/tmp/voicekey-no-such-\(getpid()).sock", ["op": "find"], timeout: 1) == nil)
    check("bridge missing", bridgeState(["ms-python.python-2024.1.0"]) == .missing)
    check("bridge old", bridgeState(["jeremiahsleman.voicekey-bridge-1.0.0"]) == .old)
    check("bridge current", bridgeState(["jeremiahsleman.voicekey-bridge-" + bridgeVersion]) == .current)
    check("bridge current beside an old copy", bridgeState(["jeremiahsleman.voicekey-bridge-1.0.0", "jeremiahsleman.voicekey-bridge-" + bridgeVersion + "-universal"]) == .current)
    check("hotkey ⌥Z valid", validHotKey(code: kVK_ANSI_Z, mods: optionKey))
    check("hotkey F5 alone valid", validHotKey(code: kVK_F5, mods: 0))
    check("hotkey plain letter refused", !validHotKey(code: kVK_ANSI_Z, mods: 0))
    check("hotkey shift-only letter refused", !validHotKey(code: kVK_ANSI_Z, mods: shiftKey))
    check("hotkey negative code refused", !validHotKey(code: -1, mods: optionKey))
    check("hotkey huge code refused", !validHotKey(code: 70_000, mods: optionKey))
    check("hotkey junk modifier bits refused", !validHotKey(code: kVK_ANSI_Z, mods: -5))
    check("hotkey Esc refused", !validHotKey(code: kVK_Escape, mods: optionKey))
    check("hotkey ⌘C refused", !validHotKey(code: kVK_ANSI_C, mods: cmdKey))
    check("hotkey ⌘V refused", !validHotKey(code: kVK_ANSI_V, mods: cmdKey))
    check("hotkey ⌘⇧4 refused", !validHotKey(code: kVK_ANSI_4, mods: cmdKey | shiftKey))
    check("hotkey ⌘Space refused", !validHotKey(code: kVK_Space, mods: cmdKey))
    check("hotkey ⌘K allowed", validHotKey(code: kVK_ANSI_K, mods: cmdKey))
    check("hotkey ⌃⌥V allowed", validHotKey(code: kVK_ANSI_V, mods: controlKey | optionKey))
    check("sanitize keeps accents and emoji", sanitize("café 👍 naïve") == "café 👍 naïve")
    check("applescript quoting", appleScriptString("say \"hi\" \\ there") == "\"say \\\"hi\\\" \\\\ there\"")
    // sessions
    let states: [Int32: PState] = [10: ("ttys001", "S+", "claude", "claude"), 11: ("ttys002", "T", "claude", "claude"), 12: ("??", "S", "claude", "claude"), 13: ("ttys003", "S+", "-zsh", "claude"), 14: ("ttys004", "S", "claude", "claude")]
    func js(_ pid: Int, _ extra: String = "") -> Data { Data("{\"pid\":\(pid),\"sessionId\":\"id\(pid)\",\"cwd\":\"/x/proj\",\"name\":\"N\(pid)\",\"status\":\"busy\",\"updatedAt\":5\(extra)}".utf8) }
    check("session foreground deliverable", parseSession(js(10), states: states)?.deliverable == true)
    check("session paused not deliverable", parseSession(js(11), states: states).map { !$0.deliverable && $0.stopped } == true)
    check("session without tty not deliverable", parseSession(js(12), states: states)?.deliverable == false)
    check("pid reused by a shell is dropped", parseSession(js(13), states: states) == nil)
    check("claude in background of its tab not deliverable", parseSession(js(14), states: states)?.deliverable == false)
    check("dead pid dropped", parseSession(js(99), states: states) == nil)
    check("derived name replaced", parseSession(js(10, ",\"nameSource\":\"derived\""), states: states)?.name == "New session")
    check("garbage json dropped", parseSession(Data("{not json".utf8), states: states) == nil)
    check("folder", parseSession(js(10), states: states)?.folder == "proj")
    // which app a session runs in
    check("host Terminal", Host.from("/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal") == .terminal)
    check("host iTerm2", Host.from("/Applications/iTerm.app/Contents/MacOS/iTerm2") == .iterm)
    check("host Ghostty", Host.from("/Applications/Ghostty.app/Contents/MacOS/ghostty") == .ghostty)
    check("host VS Code helper", Host.from("/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper") == .vscode)
    check("host Cursor", Host.from("/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper") == .cursor)
    check("host other app", Host.from("/Applications/Warp.app/Contents/MacOS/stable") == .other("Warp"))
    check("plain shell is not a host", Host.from("-zsh") == nil && Host.from("/bin/zsh") == nil)
    let tree: PTree = [500: (400, "claude"), 400: (300, "-zsh"), 300: (200, "/usr/bin/login"), 200: (1, "/Applications/iTerm.app/Contents/MacOS/iTerm2"),
                       600: (550, "claude"), 550: (540, "/bin/zsh"), 540: (1, "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"),
                       700: (650, "claude"), 650: (1, "/bin/zsh")]
    check("walks up to iTerm2", hostOf(500, tree) == .iterm)
    check("walks up to VS Code", hostOf(600, tree) == .vscode)
    check("no app found is unsupported", !hostOf(700, tree).supported)
    check("unsupported host not deliverable", parseSession(js(10), states: states, tree: [10: (9, "zsh"), 9: (1, "/Applications/Warp.app/Contents/MacOS/stable")])?.deliverable == false)
    check("shell pid recorded", parseSession(js(10), states: states, tree: [10: (9, "zsh"), 9: (1, "/Applications/Ghostty.app/Contents/MacOS/ghostty")])?.shellPid == 9)
    // Ghostty: one terminal per folder, or the one whose title has the session name
    let rows = [["1", "", "/x/proj", "zsh"], ["2", "", "/x/other", "zsh"], ["3", "", "/x/two", "✳ Fix login"], ["4", "", "/x/two", "zsh"], ["5", "", "/x/three", "a"], ["6", "", "/x/three/", "b"]]
    check("ghostty without ttys never guesses by folder", pickGhosttyTerminal(rows, tty: "/dev/ttys009", cwd: "/x/proj", name: "N") == nil)
    check("ghostty without ttys never guesses by title", pickGhosttyTerminal(rows, tty: "", cwd: "/x/two", name: "Fix login") == nil)
    check("ghostty unresolved tie refuses", pickGhosttyTerminal(rows, tty: "", cwd: "/x/three", name: "Q") == nil)
    check("ghostty no match", pickGhosttyTerminal(rows, tty: "", cwd: "/nope", name: "N") == nil)
    let trows = [["A", "/dev/ttys004", "/x/two", "zsh"], ["B", "/dev/ttys007", "/x/two", "zsh"]]
    check("ghostty tty picks the exact tab", pickGhosttyTerminal(trows, tty: "/dev/ttys007", cwd: "/x/two", name: "") == "B")
    check("ghostty known ttys but none match refuses", pickGhosttyTerminal(trows, tty: "/dev/ttys001", cwd: "/x/two", name: "") == nil)
    // mid-step: a tool_use without its result
    let useLine = #"{"message":{"content":[{"type":"tool_use","id":"t1","name":"Bash"}]}}"#
    let resLine = #"{"message":{"content":[{"type":"tool_result","tool_use_id":"t1"}]}}"#
    check("open tool use is mid-step", openToolUses(useLine))
    check("answered tool use is not mid-step", !openToolUses(useLine + "\n" + resLine))
    check("plain text is not mid-step", !openToolUses(#"{"message":{"content":[{"type":"text","text":"hi"}]}}"#))
    let replay = #"{"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t9"}]}}"# + "\n"
        + #"{"message":{"role":"assistant","content":[{"type":"tool_use","id":"t9"}],"stop_reason":"tool_use"}}"# + "\n"
        + #"{"message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stop_reason":"end_turn"}}"#
    check("replayed old tool call after a finished turn is not mid-step", !openToolUses(replay))
    let replay2 = #"{"message":{"role":"assistant","content":[{"type":"tool_use","id":"t8"}]}}"# + "\n" + #"{"message":{"role":"user","content":"next question"}}"#
    check("open call before a typed prompt is not mid-step", !openToolUses(replay2))
    let liveCall = #"{"message":{"role":"user","content":"do it"}}"# + "\n" + #"{"message":{"role":"assistant","content":[{"type":"tool_use","id":"t7"}],"stop_reason":"tool_use"}}"#
    check("open call after the prompt is mid-step", openToolUses(liveCall))
    let par = liveCall + "\n" + #"{"message":{"role":"assistant","content":[{"type":"tool_use","id":"t6"}]}}"# + "\n" + #"{"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t7"}]}}"#
    check("one of two parallel calls still open is mid-step", openToolUses(par))
    check("probe short falls back", probe("Hi, there") == "Hi, there")
    check("deliver refuses a dead pid", deliver("x", to: CSession(pid: 999_999, id: "x", name: "x", cwd: "", status: "idle", tty: "/dev/ttys999", foreground: true, stopped: false, updated: 0)) == .gone)
    // a tab that is asking a question must not be typed into
    check("asking: permission prompt", tabIsAsking("Bash command\n  rm -rf build\nDo you want to proceed?\n❯ 1. Yes\n  2. No\n\nEsc to cancel"))
    check("asking: numbered choice only", tabIsAsking("Pick one\n❯ 2. Option B\n  3. Option C"))
    check("asking: (y/n) typed into the box is the person's own words", !tabIsAsking("● Done.\n────────\n❯ should the script ask (y/n) or [y/n]? esc to cancel works?\n────────\n  ? for shortcuts"))
    check("asking: a two-line message in the box that says enter to confirm", !tabIsAsking("────────\n❯ make the dialog say\n  press enter to confirm\n────────\n  ⏵⏵ auto mode on"))
    check("command: shell mode holds a command", promptHoldsCommand("⏺ fig\n────────\n! \n────────\n  ! for shell mode"))
    check("command: shell mode with a command typed", promptHoldsCommand("⏺ fig\n────────\n! ls -la\n────────\n  ! for shell mode"))
    check("command: a slash already typed", promptHoldsCommand("  ❯ /clear   Clear the conversation\n────────\n❯ /\n────────\n  ⏵⏵ auto mode on"))
    check("command: an empty prompt holds none", !promptHoldsCommand("⏺ fig\n────────\n❯ \n────────\n  ⏵⏵ auto mode on"))
    check("command: a suggested message holds none", !promptHoldsCommand("⏺ fig\n────────\n❯ Reply with just the word pear.\n────────\n  ⏵⏵ auto mode on"))
    check("command: a draft with a path in it holds none", !promptHoldsCommand("────────\n❯ look at src/main.swift please\n────────"))
    check("command: no prompt box at all holds none", !promptHoldsCommand("Do you want to proceed?\n❯ 1. Yes\n  2. No"))
    check("typed: a file path is not called a slash command", typedRefusal("/Users/me/a.txt has a typo")?.contains("Slash commands") == false)
    check("typed: a file path is still not sent changed", typedRefusal("/Users/me/a.txt has a typo") != nil)
    check("typed: ~ in front is refused, not stripped", typedRefusal("~/.zshrc is broken") != nil)
    check("typed: a leading minus is refused, not stripped", typedRefusal("-1 should be 1") != nil)
    check("typed: a symbol later in the message is fine", typedRefusal("why is ~/.zshrc broken, and what is #123?") == nil)
    check("typed: over 4,000 characters is refused, not cut", typedRefusal(String(repeating: "word ", count: 900)) != nil)
    check("typed: 4,000 characters is fine", typedRefusal(String(repeating: "a", count: 4000)) == nil)
    check("typed: what passes is sent exactly as typed", ["Explain Python classes.", "why is ~/.zshrc broken?", "2 + 2", "\"quoted\" words"].allSatisfy { typedRefusal($0) == nil && sanitize($0) == $0 })
    check("box: a draft of only spaces does not hold the box open", { let c = Chat(); c.draft = "   \n"; return !c.boxShown }())
    check("reveal: the box's motion starts hidden and ends plain", BoxReveal(p: 0).hiddenAtStart && BoxReveal(p: 1).plainAtEnd)
    check("hotkey: the default is a usable shortcut on this keyboard", validHotKey(code: defaultHotKeyCode, mods: optionKey))
    check("asking: normal prompt is fine", !tabIsAsking("● Done. It is live.\n\n────────\n❯ \n────────\n  ⏵⏵ auto mode on (shift+tab to cycle) · esc to interrupt"))
    check("asking: old question scrolled away", !tabIsAsking("Esc to cancel\n" + String(repeating: "line\n", count: 30) + "❯ "))
    // a question answered a moment ago is still in the scrollback, right above a fresh session's prompt box
    let staleAsk = " ❯ No, exit\n   Yes, I trust this folder\n\n enter to confirm · esc to cancel\nClaude Code didn't start because this folder isn't trusted.\n$ claude\n Claude Code v2.1\n────────\n❯ Try \"how does <filepath> work?\"\n────────\n  ⏵⏵ auto mode on (shift+tab to cycle)"
    check("asking: old question above the prompt box is history", !tabIsAsking(staleAsk))
    check("asking: printed (y/n) above the prompt box is history", !tabIsAsking("● The script asks: Overwrite? (y/n)\n\n────────\n❯ \n────────\n  ? for shortcuts"))
    check("asking: a question below an old prompt box still counts", tabIsAsking("────────\n❯ run it\n────────\n● Running…\n Bash command\n   rm -rf build\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n Esc to cancel"))
    check("asking: a choice list drawn between dividers still counts", tabIsAsking("────────\n ❯ 1. Yes\n   2. No\n────────\n Esc to cancel"))
    check("asking: words typed into the box are not hidden by it", inputStillPending("● Done.\n────────\n❯ deploy it now please\n────────\n  ? for shortcuts", "deploy it now please"))
    // the words still in the prompt after a paste-like burst
    check("pending: text left in the box", inputStillPending("⏺ ok\n────\n❯ Hello What are you talking about? Hello.\n────\n  ⏵⏵ auto mode on", "Hello What are you talking about? Hello. more"))
    check("pending: submitted echo is not pending", !inputStillPending("❯ Hello What are you talking about?\n⏺ Hi there\n────\n❯ \n────\n  ⏵⏵ auto mode on", "Hello What are you talking about?"))
    check("pending: empty prompt", !inputStillPending("────\n❯ \n────", "anything"))
    let pasted = #"{"type":"user","message":{"role":"user","content":"\n\n<pasted_content id=\"32a5\">\nLong message test. word1 is here.\nFirst of two."}}"#
    check("pasted long message is the user's words", parseTranscriptLine(Substring(pasted)) == [.me("Long message test. word1 is here.\nFirst of two.")])
    check("hook output is still skipped", parseTranscriptLine(Substring(#"{"type":"user","message":{"role":"user","content":"<system-reminder>x</system-reminder>"}}"#)).isEmpty)
    check("echo matches across line breaks", echoMatches("Long message test. word1 is\nhere. word2", sent: "Long message test. word1 is here. word2 is here. word3"))
    check("echo of other words does not match", !echoMatches("Something else entirely", sent: "Long message test."))
    check("echo of nothing does not match", !echoMatches("anything", sent: "   "))
    check("pending: long paste placeholder", inputStillPending("⏺ two\n────\n❯ [Pasted text #2]item79 fine. item80 fine.\n  just the word done.\n────\n  paste again to expand", "Paste check two. item1 fine. … Reply with just the word done."))
    let tall = "  word31 is here. word32 is\n  here. Reply with just the word plum.\n────\n  ⏵⏵ auto mode on"
    check("pending: box taller than what was read", inputStillPending(tall, "Long message test. word1 … word32 is here. Reply with just the word plum."))
    check("pending: past long message, empty box", !inputStillPending("  here. Reply with just the word plum.\n⏺ plum\n────\n❯ \n────\n  ⏵⏵ auto mode on", "Long … Reply with just the word plum."))
    check("pending: someone else's draft is not ours", !inputStillPending("────\n❯ my own draft\n────", "Different words entirely here"))
    // transcript lines
    check("assistant text", parseTranscriptLine("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"thinking\",\"thinking\":\"x\"},{\"type\":\"text\",\"text\":\"Hello\"},{\"type\":\"tool_use\",\"name\":\"Bash\"}]}}") == [.claude("Hello"), .tool("Bash")])
    check("user string", parseTranscriptLine("{\"type\":\"user\",\"message\":{\"content\":\"hey\"}}") == [.me("hey")])
    check("tool result skipped", parseTranscriptLine("{\"type\":\"user\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"content\":\"x\"}]}}").isEmpty)
    check("hook text skipped", parseTranscriptLine("{\"type\":\"user\",\"message\":{\"content\":\"Stop hook feedback: x\"}}").isEmpty)
    check("sidechain skipped", parseTranscriptLine("{\"type\":\"assistant\",\"isSidechain\":true,\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"sub\"}]}}").isEmpty)
    check("broken line skipped", parseTranscriptLine("{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"te").isEmpty)
    check("other types skipped", parseTranscriptLine("{\"type\":\"ai-title\",\"aiTitle\":\"x\"}").isEmpty)
    // tail: lines split across reads, and a file started mid-line
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("vk-selftest-\(getpid()).jsonl")
    let a = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"one\"}]}}\n", b = "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"two\"}]}}\n"
    try? Data().write(to: tmp)
    let tl = Tail(url: tmp, fromEnd: true)
    func append(_ s: String) { let h = try! FileHandle(forWritingTo: tmp); h.seekToEndOfFile(); h.write(Data(s.utf8)); try! h.close() }
    append(String(a.prefix(30))); check("tail half line gives nothing", tl.read().isEmpty)
    append(String(a.dropFirst(30)) + String(b.prefix(10))); check("tail completes first line", tl.read() == [.claude("one")])
    append(String(b.dropFirst(10))); check("tail completes second line", tl.read() == [.claude("two")])
    check("tail nothing new", tl.read().isEmpty)
    let mid = Tail(url: tmp, fromEnd: true, back: UInt64(b.utf8.count + 20)); check("tail from mid-line drops the cut line", mid.read() == [.claude("two")])
    var big = ""; for i in 0..<20000 { big += "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"m\(i)\"}]}}\n" }
    append(big); let t0 = Date(); let got = tl.read(); let ms = Int(Date().timeIntervalSince(t0) * 1000)
    check("tail 20,000 lines at once", got.count == 20000 && got.last == .claude("m19999"), "\(ms) ms")
    try? Data(a.utf8).write(to: tmp); check("tail survives the file being replaced", tl.read() == [.claude("one")])
    try? FileManager.default.removeItem(at: tmp)
    check("tail missing file", Tail(url: tmp, fromEnd: true).read().isEmpty)
    // plain text for the small bubble / the voice
    check("plain strips code and headings", plain("## Title\nText **bold**\n```\ncode\n```\n| a | b |\nend", limit: 500) == "Title\nText **bold**\nend")
    check("plain limit", plain(String(repeating: "a", count: 900), limit: 100).count == 101)
    // real data on this Mac
    let live = scanSessions(); check("live session scan runs", true, "\(live.count) sessions: \(live.map { "\($0.name) [\($0.state)]" }.joined(separator: ", "))")
    // fuzz: random nasty strings through everything that handles text. Nothing may crash, and what is typed must stay safe.
    var seed: UInt64 = 0x5EED_1234
    func rnd(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
    let bits = ["!", "/", "#", "@", "\\", "\"", "'", "`", "$(", "\n", "\r\n", "\t", "\u{0}", "\u{1b}[2J", "\u{7f}", "\u{200B}", "\u{FEFF}", "\u{202E}", "\u{2028}", "\u{00A0}",
                "❯ 1. ", "  2. ", "────", "[Pasted text #3]", "Esc to cancel", "(y/n)", "```", "| a | b |", "# ", "**", "[x](", "🎉", "👨‍👩‍👧‍👦", "é", "ع", "日本",
                "{\"type\":\"user\",\"message\":{\"role\":\"user\",\"content\":\"", "{\"type\":\"assistant\",\"message\":{\"content\":[{\"type\":\"tool_use\",\"id\":\"", "\"tool_use_id\":\"", "\"stop_reason\":\"end_turn\"",
                "\"}}", "]}", "<pasted_content id=\"1\">", "hello", " ", "word ", "clear", "rm -rf ~", "0", "-", "~", "|", ";", "&", ">", "<"]
    var unsafe = 0, tooLong = 0
    for _ in 0..<4000 {
        var t = ""
        for _ in 0..<(1 + rnd(40)) { t += bits[rnd(bits.count)] }
        let clean = sanitize(t)
        if clean.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 || ($0.properties.generalCategory == .format && $0.value != 0x200D) || CharacterSet.newlines.contains($0) || ($0.properties.isWhitespace && $0 != " ") }) { unsafe += 1 }
        if let f = clean.unicodeScalars.first, "!/#@&$\\-~`|;<> ".unicodeScalars.contains(f) || f.properties.isWhitespace { unsafe += 1 }
        if clean.count > 4000 { tooLong += 1 }
        _ = appleScriptString(clean); _ = probe(clean); _ = tabIsAsking(t); _ = inputStillPending(t, clean); _ = openToolUses(t)
        _ = parseTranscriptLine(Substring(t)); _ = plain(t, limit: 1 + rnd(200)); _ = speechText(t); _ = echoMatches(t, sent: clean)
        _ = parseSession(Data(t.utf8), states: [:]); _ = pickGhosttyTerminal([[t, t, t, t]], tty: t, cwd: t, name: t); _ = isClaude(t); _ = Host.from(t)
    }
    check("fuzz: 4000 random strings, typed text always safe", unsafe == 0, "\(unsafe) unsafe")
    check("fuzz: typed text never over 4000", tooLong == 0)
    check("sanitize: invisible mark before a slash", sanitize("\u{FEFF}/clear") == "clear" && sanitize("\u{200B} !ls") == "ls")
    check("sanitize: no-break space before a bang", sanitize("\u{00A0}!ls") == "ls")
    check("sanitize: stacked bang, no-break space, slash", sanitize("!\u{00A0}/clear") == "clear")
    check("sanitize: family emoji kept whole", sanitize("hi 👨‍👩‍👧‍👦 there") == "hi 👨‍👩‍👧‍👦 there")
    check("sanitize: direction override removed", !sanitize("abc\u{202E}def").unicodeScalars.contains { $0.value == 0x202E })
    print(failed == 0 ? "ALL PASSED" : "\(failed) FAILED")
    return failed == 0 ? 0 : 1
}

/// `VoiceKey --transcribe file.wav`: runs an audio file through the same recognizer path the microphone uses.
func transcribeFile(_ path: String) -> Int32 {
    let sem = DispatchSemaphore(value: 0); var code: Int32 = 1
    Task.detached {
        do {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
            let l = Listen(); let t0 = Date()
            guard await l.begin() else { print("recognizer unavailable"); sem.signal(); return }
            let ready = Date().timeIntervalSince(t0)
            while file.framePosition < file.length {
                guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 2048) else { break }
                try file.read(into: buf); if buf.frameLength == 0 { break }
                l.feed(buf)
            }
            let t1 = Date(); let text = await l.finish()
            print("ready in \(Int(ready * 1000)) ms, settled in \(Int(Date().timeIntervalSince(t1) * 1000)) ms after the audio ended")
            print("TEXT: \(text)"); code = text.isEmpty ? 1 : 0
        } catch { print("error: \(error.localizedDescription)") }
        sem.signal()
    }
    // results are handed over on the main thread, so keep it turning while waiting
    while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return code
}

let args = CommandLine.arguments
if args.contains("--selftest") { exit(selfTest()) }
if let i = args.firstIndex(of: "--check-screen"), i + 2 < args.count {     // tests: what VoiceKey makes of a saved screen
    let shown = (try? String(contentsOfFile: args[i + 1], encoding: .utf8)) ?? ""
    print("asking:", tabIsAsking(shown), " pending:", inputStillPending(shown, args[i + 2])); exit(0)
}
if let i = args.firstIndex(of: "--install-bridge"), i + 1 < args.count {     // the same install the Settings button runs
    print(installBridge(args[i + 1] == "cursor" ? .cursor : .vscode)); exit(0)
}
if args.contains("--sessions") { for x in scanSessions() { print(x.pid, x.name, x.state, x.host.name) }; print("count", scanSessions().count); exit(0) }
if let i = args.firstIndex(of: "--midstep"), i + 1 < args.count { print(transcriptMidStep(args[i + 1])); exit(0) }
if let i = args.firstIndex(of: "--bridge-at"), i + 2 < args.count {      // error tests: one socket path
    let req = (try? JSONSerialization.jsonObject(with: Data(args[i + 2].utf8)) as? [String: Any]) ?? [:]
    let t0 = Date(); let r = bridgeCall(args[i + 1], req, timeout: 1)
    print(r.map { String(describing: $0) } ?? "no answer", String(format: "%.1fs", Date().timeIntervalSince(t0))); exit(0)
}
if let i = args.firstIndex(of: "--bridge"), i + 1 < args.count {      // talk to a running VoiceKey Bridge: --bridge '{"op":"find","pids":[123]}'
    let req = (try? JSONSerialization.jsonObject(with: Data(args[i + 1].utf8)) as? [String: Any]) ?? [:]
    for sk in bridgeSockets() { print(sk, bridgeCall(sk, req).map { String(describing: $0) } ?? "no answer") }
    exit(0)
}
if let i = args.firstIndex(of: "--render-glyph"), i + 1 < args.count {
    _ = NSApplication.shared
    let out = NSImage(size: NSSize(width: 72, height: 36)); out.lockFocus()
    NSColor.white.setFill(); NSRect(x: 0, y: 0, width: 36, height: 36).fill()
    menuGlyph(listening: false).draw(in: NSRect(x: 0, y: 0, width: 36, height: 36))
    menuGlyph(listening: true).draw(in: NSRect(x: 36, y: 0, width: 36, height: 36)); out.unlockFocus()
    let rep = NSBitmapImageRep(data: out.tiffRepresentation!)!
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[i + 1])); exit(0)
}
if let i = args.firstIndex(of: "--render-settings"), i + 1 < args.count {
    _ = NSApplication.shared
    let code: Int32 = MainActor.assumeIsolated {
        let p = Prefs(); p.autosend = true
        p.terminals = [TermRow(name: "Terminal", state: "Allowed", good: true), TermRow(name: "iTerm2", state: "Not installed", good: false),
                       TermRow(name: "Ghostty", state: "Allowed. Tabs are matched by folder.", good: true), TermRow(name: "VS Code", state: "Bridge installed", good: true, action: "Reinstall"),
                       TermRow(name: "Cursor", state: "Needs the VoiceKey Bridge extension", good: false, action: "Install")]
        let r = ImageRenderer(content: SettingsView(prefs: p, flat: true, close: {}).background(Color(white: 0.05)).environment(\.colorScheme, .dark)); r.scale = 2
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: args[i + 1])); return 0 } catch { return 1 }
    }
    exit(code)
}
if let i = args.firstIndex(of: "--render-setup"), i + 1 < args.count {
    _ = NSApplication.shared
    let code: Int32 = MainActor.assumeIsolated {
        let st = Setup(); st.flat = true; st.mic = .ok; st.speech = .busy; st.terminal = .todo; st.claudeOpen = 3
        let r = ImageRenderer(content: SetupView(setup: st, finish: {}).background(Color(white: 0.05)).environment(\.colorScheme, .dark)); r.scale = 2
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: args[i + 1])); return 0 } catch { return 1 }
    }
    exit(code)
}
if let i = args.firstIndex(of: "--render"), i + 2 < args.count { _ = NSApplication.shared; if i + 3 < args.count { threadFont = args[i + 3] }; exit(MainActor.assumeIsolated { renderThread(args[i + 1], args[i + 2]) }) }
if let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count { exit(transcribeFile(args[i + 1])) }

// one VoiceKey at a time
if NSRunningApplication.runningApplications(withBundleIdentifier: "com.jeremiahsleman.voicekey").contains(where: { $0.processIdentifier != getpid() }) { exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

// VoiceKey Bridge: a socket only your Mac user can open, in VoiceKey's folder.
// VoiceKey sends one JSON line, {"op": "find" | "type" | "enter", "pids": [...], "text": "..."},
// and the bridge types into the terminal whose shell has one of those process ids. Nothing else.
const vscode = require('vscode');
const net = require('net');
const fs = require('fs');
const path = require('path');
const os = require('os');

let server;
let sock;

// A terminal that hasn't started (held behind a trust question, or failed to launch) never reports its process id:
// give each one a moment, all at once, and skip the ones that stay silent.
async function terminalFor(pids) {
  const quiet = new Promise(resolve => setTimeout(() => resolve(undefined), 400));
  const found = await Promise.all(vscode.window.terminals.map(t =>
    Promise.race([Promise.resolve(t.processId).catch(() => undefined), quiet]).then(p => (p && pids.includes(p) ? t : null))));
  return found.find(Boolean) || null;
}

async function handle(req) {
  // In a remote window (SSH, container, WSL) terminal process ids belong to another machine: a match would be a coincidence.
  if (vscode.env.remoteName) return { ok: false, why: 'remote' };
  const pids = Array.isArray(req.pids) ? req.pids.filter(n => Number.isInteger(n)) : [];
  const t = await terminalFor(pids);
  if (!t) return { ok: false, why: 'not-here' };
  if (req.op === 'find') return { ok: true, name: t.name };
  if (req.op === 'type' && typeof req.text === 'string') { t.sendText(req.text, false); return { ok: true }; }
  if (req.op === 'enter') { t.sendText('\r', false); return { ok: true }; }
  return { ok: false, why: 'unknown-op' };
}

function activate(context) {
  const dir = path.join(os.homedir(), 'Library', 'Application Support', 'VoiceKey', 'bridge');
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  sock = path.join(dir, `${process.pid}.sock`);
  try { fs.unlinkSync(sock); } catch (_) {}
  server = net.createServer(conn => {
    let buf = '';
    conn.setEncoding('utf8');      // whole characters only: a long message can arrive in pieces that split an emoji
    conn.setTimeout(3000, () => conn.destroy());
    conn.on('data', chunk => {
      buf += chunk;
      if (buf.length > 64000) { conn.destroy(); return; }
      const nl = buf.indexOf('\n');
      if (nl < 0) return;
      let req;
      try { req = JSON.parse(buf.slice(0, nl)); } catch (_) { conn.end('{"ok":false,"why":"bad-json"}\n'); return; }
      handle(req).then(r => conn.end(JSON.stringify(r) + '\n'), e => conn.end(JSON.stringify({ ok: false, why: String(e) }) + '\n'));
    });
    conn.on('error', () => {});
  });
  server.on('error', e => console.error('VoiceKey Bridge could not open its socket at ' + sock + ': ' + e.message));
  server.listen(sock, () => { try { fs.chmodSync(sock, 0o600); } catch (_) {} });
  context.subscriptions.push({ dispose: deactivate });
}

function deactivate() {
  if (server) { server.close(); server = undefined; }
  if (sock) { try { fs.unlinkSync(sock); } catch (_) {} }
}

module.exports = { activate, deactivate };

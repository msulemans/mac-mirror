// Runs the capture program, packs its output for the TV and serves it over Wi-Fi.
// Usage: TV=<tv address> node server.mjs [--keep-sound] [--wait]
//   --keep-sound  do not mute the Mac while the TV plays the sound
//   --wait        do not open the TV app, wait for it to connect
import { WebSocketServer } from "ws";
import http from "node:http";
import fs from "node:fs";
import { spawn, execFile, execFileSync } from "node:child_process";
import { videoInit, audioInit, fragment } from "./fmp4.mjs";

const here = import.meta.dirname, port = 8788;
const tv = process.env.TV;
if (!tv) { console.error("Set TV to the address of your TV"); process.exit(2); }
const ip = process.env.MAC_IP || execFileSync("ipconfig", ["getifaddr", "en0"], { encoding: "utf8" }).trim();

let capture = null, screen = null, last = Date.now();

// Sound: the TV plays it, so the Mac is muted and its volume keys set the TV's level.
const keepSound = process.argv.includes("--keep-sound");
let soundOnTv = false, unmuteLater = false, macVolume, checking = false;
const apple = (command) => execFileSync("osascript", ["-e", command], { encoding: "utf8" }).trim();
function mute() {
  try {
    if (apple("output muted of (get volume settings)") !== "false") return;
    apple("set volume with output muted");
    unmuteLater = true;
  } catch { console.warn("Could not mute the Mac"); }
}
function restoreSound() {
  soundOnTv = false;
  if (!unmuteLater) return;
  try { apple("set volume without output muted"); unmuteLater = false; }
  catch { console.warn("Unmute the Mac manually"); }
}
// The volume keys unmute the Mac. Mute it again and pass the new level to the TV.
if (!keepSound) setInterval(() => {
  if (!soundOnTv || checking) return;
  checking = true;
  execFile("osascript", ["-e", "set v to get volume settings", "-e", 'return ((output volume of v) as text) & " " & ((output muted of v) as text)'], (error, out) => {
    checking = false;
    if (error || !soundOnTv) return;
    const [level, muted] = out.trim().split(" ");
    if (muted === "false") mute();
    if (macVolume !== undefined && macVolume !== level && screen?.readyState === 1) screen.send("volume " + Number(level) / 100);
    macVolume = level;
  });
}, 400);

// One capture process serves every reconnection, so a restart on the TV recovers quickly.
function startCapture() {
  const own = spawn(here + "/live-capture", [], { stdio: ["pipe", "pipe", "inherit"] });
  capture = own;
  own.stdin.on("error", () => {});
  own.on("error", (e) => console.error("Capture:", e.message));
  let bytes = Buffer.alloc(0);
  own.stdout.on("data", (b) => {
    bytes = bytes.length ? Buffer.concat([bytes, b]) : b;
    while (bytes.length >= 4) {
      const n = bytes.readUInt32BE();
      if (bytes.length < 4 + n) return;
      const p = bytes.subarray(4, 4 + n);
      bytes = bytes.subarray(4 + n);
      own.deliver?.(p[0], p.readUInt32BE(1), p.readUInt32BE(5), p.subarray(9));
    }
  });
  own.once("exit", (code) => {
    if (capture !== own) return;
    capture = null;
    console.log("Capture restart", code);
    setTimeout(() => screen?.terminate(), 800);
  });
}

// Packet types are listed at the top of mac/LiveCapture.swift.
function deliverTo(ws) {
  let ready = false, sound = null;
  const track = (n, data) => ws.send(Buffer.concat([Buffer.from([n]), data]));
  return (type, a, b, data) => {
    if (ws.readyState !== 1) return;
    // A TV this far behind is quicker to restart than to catch up.
    if (ws.bufferedAmount > 8e6) return ws.terminate();
    if (type === 3) return ws.send(`pointer ${a} ${b}`);
    if (type === 4) return ws.send(`shape ${a} ${b} ${data.toString("base64")}`);
    if (type === 5) {
      const head = Buffer.alloc(9);
      head[0] = 5;
      head.writeUInt32BE(a, 1);
      head.writeUInt32BE(b, 5);
      return ws.send(Buffer.concat([head, data]));
    }
    if (type === 0) {
      ready = true;
      sound = null;
      track(0, videoInit(data));
      track(1, audioInit());
    } else if (!ready) return;
    else if (type === 1) track(0, fragment(a, b, data));
    else if (!sound) sound = { time: a, data };
    else {
      track(1, fragment(sound.time, b, sound.data, data));  // sound goes in pairs
      sound = null;
    }
  };
}

function connect(ws) {
  let started = false, live = false;
  screen = ws;
  if (!keepSound) { soundOnTv = true; mute(); }
  ws.on("message", (data) => {
    last = Date.now();
    const text = data.toString().slice(0, 400);
    if (screen !== ws) return;
    if (text === "start" && !live) started = true;
    else if (/^(start|drawn|(play|lead) [\d.-]+)$/.test(text)) capture?.stdin.write(text + "\n");
    else console.log("TV", text);
  });
  // A relaunch can open two sockets before the old one closes. Serve the last one.
  setTimeout(() => {
    if (screen !== ws || ws.readyState !== 1) return;
    if (!capture) startCapture();
    capture.deliver = deliverTo(ws);
    live = true;
    if (started) capture.stdin.write("start\n");
  }, 350);
  ws.on("close", () => setTimeout(() => { if (screen === ws) process.exit(); }, 4500));
}

// Only the TV may connect.
const server = http.createServer((q, r) => {
  if (q.socket.remoteAddress !== tv || !q.url.startsWith("/local/receiver.js")) { r.writeHead(403); return r.end(); }
  last = Date.now();
  r.writeHead(200, { "Content-Type": "application/javascript", "Cache-Control": "no-store" });
  r.end(fs.readFileSync(here + "/receiver.js"));
});
const sockets = new WebSocketServer({
  server,
  verifyClient: ({ req }) => req.socket.remoteAddress === tv && ["/local/mode2", "/local/live"].includes(req.url),
});
sockets.on("connection", (ws, req) => {
  last = Date.now();
  ws.on("error", () => ws.terminate());
  if (req.url === "/local/mode2") return ws.send("live");
  console.log("TV connected");
  connect(ws);
});
server.listen(port, ip, () => {
  console.log(`Mac Mirror on ${ip}, Control-C to stop`);
  if (!process.argv.includes("--wait")) spawn(process.execPath, [here + "/lg.mjs", "open"], { stdio: "inherit" });
});

// The Mac app sends its Response setting here.
if (process.env.CONTROL) process.stdin.on("data", (b) => {
  const wanted = /feel (auto|quick|smooth)\n/.exec(b.toString())?.[1];
  if (!wanted) return;
  process.env.FEEL = wanted;
  capture?.stdin.write("feel " + wanted + "\n");
});
setInterval(() => { if (Date.now() - last > (capture ? 60_000 : 600_000)) process.exit(); }, 2000);
process.on("exit", () => { capture?.kill(); restoreSound(); });
for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"]) process.on(signal, () => process.exit());

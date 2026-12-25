// Plays the part of the TV on this Mac and checks the stream. Nothing leaves the Mac.
// Build the app first. Needs FFmpeg and Screen Recording permission for your terminal.
import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import { WebSocket } from "ws";
const home = new URL("../Mac Mirror.app/Contents/Resources/mirror/", import.meta.url);
const local = "127.0.0.1", tracks = [[], []], seconds = 10;
const env = { ...process.env, TV: local, MAC_IP: local };
delete env.SECOND_SCREEN;
const server = spawn("./node", ["server.mjs", "--wait", "--keep-sound"], { cwd: home, env, stdio: ["ignore", "pipe", "inherit"] });
process.on("exit", () => server.kill());
await new Promise((ok) => server.stdout.once("data", ok));
const open = (path) => new WebSocket(`ws://${local}:8788/local/${path}`);
const mode = await new Promise((ok) => open("mode2").once("message", (d) => ok(d.toString())));
const script = await (await fetch(`http://${local}:8788/local/receiver.js`)).text();
const refused = (await fetch(`http://${local}:8788/`)).status;
const tv = open("live");
let playAt = 0;
tv.on("open", () => tv.send("start"));
tv.on("message", (d, binary) => {
  if (!binary || d[0] > 1) return;
  tracks[d[0]].push(d.subarray(1));
  if (!playAt && tracks[0].length > 170) { playAt = performance.now(); tv.send("play 0"); }
});
await new Promise((ok) => setTimeout(ok, seconds * 1000));
const dir = fs.mkdtempSync(os.tmpdir() + "/mirror-test-");
let ok = mode === "live" && script.includes("MediaSource") && refused === 403 && playAt > 0;
for (const [i, want] of [/h264.*1920.*1080/, /aac.*48000.*2/].entries()) {
  const f = `${dir}/${i}.mp4`;
  fs.writeFileSync(f, Buffer.concat(tracks[i]), { mode: 0o600 });
  try {
    const info = execFileSync("ffprobe", ["-v", "error", "-count_frames", "-show_entries", "stream=codec_name,width,height,sample_rate,channels,nb_read_frames", "-of", "compact", f], { encoding: "utf8" }).trim();
    console.log(info);
    execFileSync("ffmpeg", ["-v", "error", "-xerror", "-i", f, "-f", "null", "-"], { stdio: "inherit" });
    ok &&= want.test(info);
  } catch { ok = false; }
}
fs.rmSync(dir, { recursive: true });
console.log(ok ? "PASS" : "FAIL");
process.exit(ok ? 0 : 1);

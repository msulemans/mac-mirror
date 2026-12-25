// Offers dist/a.ipk to the TV for 30 minutes. Usage: TV=<tv address> node scripts/serve-tv-app.mjs
import http from "node:http";
import fs from "node:fs";
import { execFileSync } from "node:child_process";
const tv = process.env.TV;
if (!tv) { console.error("Set TV to the address of your TV"); process.exit(2); }
const ip = process.env.MAC_IP || execFileSync("ipconfig", ["getifaddr", "en0"], { encoding: "utf8" }).trim();
const data = fs.readFileSync(new URL("../dist/a.ipk", import.meta.url));
http.createServer((q, r) => {
  if (![tv, ip].includes(q.socket.remoteAddress) || q.url !== "/a.ipk") { r.writeHead(403); return r.end(); }
  console.log(q.method, q.socket.remoteAddress === tv ? "from the TV" : "from this Mac");
  r.writeHead(200, { "Content-Type": "application/octet-stream", "Content-Length": data.length });
  r.end(data);
}).listen(8791, ip, () => console.log(`Enter this on the TV: http://${ip}:8791/a.ipk`));
setTimeout(() => process.exit(), 1_800_000);

// Talks to the TV's own control service. The TV asks for permission the first time.
// Usage: TV=<tv address> node lg.mjs open | settings
import fs from "node:fs";
import os from "node:os";
const tv = process.env.TV, app = { open: "com.lg.app.signage", settings: "com.webos.app.siappsetting" }[process.argv[2]];
if (!tv || !app) { console.error("Usage: TV=<tv address> node lg.mjs open | settings"); process.exit(2); }
const file = `${os.homedir()}/.mac-mirror-${tv}`;  // pairing key, readable only by you
const key = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : undefined;
const s = new WebSocket(`ws://${tv}:3000`);
s.onopen = () => s.send(JSON.stringify({
  type: "register", id: "pair",
  payload: {
    pairingType: "PROMPT", "client-key": key,
    manifest: { manifestVersion: 1, appVersion: "1.0", localizedAppNames: { "": "Mac Mirror" }, permissions: ["LAUNCH", "LAUNCH_WEBAPP", "READ_INSTALLED_APPS"] },
  },
}));
s.onmessage = (e) => {
  const { type, id, payload, error } = JSON.parse(e.data);
  if (type === "registered") {
    if (payload["client-key"]) fs.writeFileSync(file, payload["client-key"], { mode: 0o600 });
    s.send(JSON.stringify({ type: "request", id: "app", uri: "ssap://system.launcher/launch", payload: { id: app } }));
  } else if (error) {
    console.error("TV:", error);
    process.exit(1);
  } else if (id === "app") process.exit();
  else console.log("Accept the request on the TV");
};
s.onerror = () => { console.error("Could not reach the TV at " + tv); process.exit(1); };
setTimeout(() => process.exit(1), 60_000);

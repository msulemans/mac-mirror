// Runs inside the installed LG app. ES5 for Chrome 38. Served by the Mac, so
// changes here need no reinstall. Plays H.264 and AAC through MediaSource.
(function () {
  var video = document.createElement("video"), media = new MediaSource(), buffers = [], queues = [[], []];
  var msg = document.getElementById("msg"), old = document.querySelector("img");
  var ws, playing = false, leads = [], events = [], last = -1, lastMove = performance.now(), decoded = 0, dropped = 0, over = false, cleaned = 0;
  var steps = [], stepAt = 0, stepTime = -1;
  function note(t) { if (events.length < 12) events.push(t); }
  function say(t) { if (ws && ws.readyState === 1) ws.send(t); }
  function restart(why) {
    if (over) return;
    over = true; note(why); say("status restart " + events.join(","));
    setTimeout(function () { location.reload(); }, 300);
  }
  window.onerror = function (t, u, l) { restart("script " + t + " " + l); };
  if (old) old.style.display = "none";
  video.style.cssText = "position:absolute;left:0;top:0;width:100vw;height:100vh;background:black";
  video.autoplay = true;
  ["waiting", "stalled", "ended"].forEach(function (n) { video.addEventListener(n, function () { note(n + "@" + video.currentTime.toFixed(1)); }); });
  video.addEventListener("error", function () { restart("video error " + (video.error && video.error.code)); });
  video.addEventListener("playing", function () {
    note("playing");
    if (msg) msg.style.display = "none";
    if (!playing) { playing = true; say("play " + video.currentTime.toFixed(3)); }
  });
  // How far the film clock has moved against the LG's own clock since it settled.
  var driftFrom = 0;
  function drift() {
    var d = video.currentTime * 1000 - performance.now();
    if (!driftFrom && video.currentTime > 4) driftFrom = d;
    return driftFrom ? Math.round(d - driftFrom) : 0;
  }
  function ends() {
    return [0, 1].map(function (i) { var b = buffers[i].buffered; return b.length ? (b.end(b.length - 1) - video.currentTime).toFixed(2) + (b.length > 1 ? "x" + b.length : "") : "-"; }).join("/");
  }
  // The pointer is drawn here, ahead of the buffered picture. It hides when idle, as in films.
  var arrow = document.createElement("img"), spot = [0, 0], at = [65535, 0], moved = 0;
  arrow.style.cssText = "position:absolute;left:0;top:0;z-index:5;display:none";
  document.body.appendChild(arrow);
  function movePointer() {
    var show = at[0] < 65535 && performance.now() - moved < 3000;
    arrow.style.display = show ? "block" : "none";
    if (show) arrow.style.webkitTransform = "translate3d(" + (at[0] - spot[0]) + "px," + (at[1] - spot[1]) + "px,0)";
  }
  setInterval(movePointer, 500);
  // Small changed areas arrive ahead of the video and stay until it shows the same thing.
  // The LG shows video later than its clock says, so hold each area a little longer.
  var shownPatches = [], hold = 0.6;
  function patch(data) {
    var v = new DataView(data), until = v.getUint32(1) / 60 + hold, x = v.getUint16(5), y = v.getUint16(7), w = v.getUint16(9), h = v.getUint16(11);
    var i = new Image(), url = URL.createObjectURL(new Blob([new Uint8Array(data, 13)], { type: "image/jpeg" }));
    i.style.cssText = "position:absolute;z-index:3;left:" + x + "px;top:" + y + "px;width:" + w + "px;height:" + h + "px";
    i.onload = i.onerror = function (e) {
      URL.revokeObjectURL(url);
      if (e.type === "load" && video.currentTime < until) { document.body.appendChild(i); shownPatches.push([until, i]); }
      requestAnimationFrame(function () { say("drawn"); });
    };
    i.src = url;
  }
  function clearPatches() {
    while (shownPatches.length && (video.currentTime >= shownPatches[0][0] || shownPatches.length > 40)) document.body.removeChild(shownPatches.shift()[1]);
  }
  function pump(i) {
    var b = buffers[i];
    if (over || !b || b.updating || media.readyState !== "open") return;
    try {
      if (video.currentTime > 40 && video.currentTime - (cleaned & (1 << i) ? 1e9 : 0) > 0) {
        cleaned |= 1 << i;
        b.remove(0, video.currentTime - 15);
        return;
      }
      if (queues[i].length) b.appendBuffer(queues[i].shift());
    } catch (e) { restart("append " + e.name); }
  }
  // Drop watched video every 20 seconds.
  setInterval(function () { cleaned = 0; }, 20000);
  media.addEventListener("sourceopen", function () {
    ['video/mp4; codecs="avc1.64002A"', 'audio/mp4; codecs="mp4a.40.2"'].forEach(function (type, i) {
      buffers[i] = media.addSourceBuffer(type);
      buffers[i].addEventListener("updateend", function () { pump(i); });
    });
    ws = new WebSocket(base + "live");
    ws.binaryType = "arraybuffer";
    ws.onopen = function () { ws.send("start"); };
    ws.onclose = function () { restart("closed"); };
    ws.onmessage = function (e) {
      if (typeof e.data === "string") {
        var p = e.data.split(" ");
        if (p[0] === "shape") {
          spot = [Number(p[1]), Number(p[2])];
          arrow.src = "data:image/png;base64," + p[3];
          movePointer();
        }
        if (p[0] === "pointer") { at = [Number(p[1]), Number(p[2])]; moved = performance.now(); movePointer(); }
        if (e.data.indexOf("volume ") === 0) video.volume = Math.max(0, Math.min(1, Number(e.data.slice(7)) || 0));
        return;
      }
      var i = new Uint8Array(e.data, 0, 1)[0];
      if (i === 5) { patch(e.data); return; }
      queues[i].push(e.data.slice(1));
      pump(i);
    };
    video.play();
  });
  document.body.insertBefore(video, document.body.firstChild);
  video.src = URL.createObjectURL(media);
  function frame(t) {
    clearPatches();
    var n = video.currentTime;
    if (n !== stepTime) { if (stepAt) steps.push(t - stepAt); stepAt = t; stepTime = n; }
    requestAnimationFrame(frame);
  }
  requestAnimationFrame(frame);
  setInterval(function () {
    var b = video.buffered, n = video.currentTime, t = performance.now();
    if (n !== last) { last = n; lastMove = t; }
    if (t - lastMove > (playing ? 4000 : 9000)) return restart("no progress");
    if (!playing || !b.length) return;
    leads.push(b.end(b.length - 1) - n);
    if (leads.length === 5) {
      say("lead " + (leads.reduce(function (x, y) { return x + y; }) / 5).toFixed(3));
      leads = [];
    }
  }, 100);
  setInterval(function () {
    var d = video.webkitDecodedFrameCount, x = video.webkitDroppedFrameCount, b = video.buffered;
    say("status decoded/s " + ((d - decoded) / 3).toFixed(1) + " dropped " + (x - dropped) + " (total " + x + ") time " + video.currentTime.toFixed(1) +
      " lead " + (b.length ? (b.end(b.length - 1) - video.currentTime).toFixed(2) : "-") + " av ends " + ends() + " drift " + drift() + "ms clock gap " + Math.round(Math.max.apply(null, steps.concat(0))) + "ms queue " + queues[0].length + " " + events.join(","));
    decoded = d; dropped = x; steps = []; events = [];
  }, 3000);
})();

# Mac Mirror

Turns an LG signage TV into a wireless second screen for a Mac: 1080p at 60 fps, with sound, over ordinary Wi-Fi.

My LG has no AirPlay, and Macs do not support Miracast, so the only good option was an HDMI cable. Mac Mirror replaces the cable with a small Mac app and a small app on the TV. No extra hardware, no cloud, no firmware changes.

<img src="docs/app.png" width="360" alt="The Mac Mirror window: TV address, second screen or copy, and response setting">

## What it does

- Adds the TV as a real 1920×1080 Mac screen. Drag windows to it, or show a copy of your Mac instead.
- Plays the sound on the TV and mutes the Mac. The Mac's volume keys set the TV's level.
- Switches by itself between a smooth mode for films and a quick mode for the mouse and typing.

## Results on my TV

LG 65SM5KC-BF, webOS signage 3.3. Its web engine is Chrome 38, from 2014.

| | Result | How it was measured |
|---|---|---|
| Full-screen 24 fps video | 0 dropped frames in 45 s | The TV's own frame counter, 1080p60 at 20 Mbps |
| Change on the Mac to change on the TV, smooth mode | about 1.45 s | Mac camera pointed at the TV |
| The same, quick mode | about 0.2 s, some at 0.34 s | Mac camera pointed at the TV |

These are short tests on one TV and one network. The quick mode buffer was raised slightly after the camera test.

## How it works

```mermaid
flowchart LR
  subgraph Mac
    S[Screen and sound] --> V[H.264 + AAC<br>hardware encoder]
    S --> P[Changed areas<br>JPEG]
    M[Pointer]
    V --> B[bridge/server.mjs]
    P --> B
    M --> B
  end
  B -- Wi-Fi --> T
  subgraph TV
    T[receiver.js] --> D[Video decoder<br>buffered, smooth]
    T --> O[Overlay<br>drawn at once]
  end
```

Film needs a buffer, and a mouse cannot wait for one. So there are two lanes. Everything goes through the TV's video hardware. The pointer and the results of clicks also go ahead of it and are drawn on top until the video catches up.

| File | Job |
|---|---|
| [mac/LiveCapture.swift](mac/LiveCapture.swift) | Captures, encodes, finds changed areas, keeps the TV's buffer at its target |
| [mac/MacMirror.swift](mac/MacMirror.swift) | The app window and menu bar icon |
| [bridge/server.mjs](bridge/server.mjs) | Sends it all to the TV over WebSockets |
| [bridge/fmp4.mjs](bridge/fmp4.mjs) | A 48-line fragmented MP4 writer |
| [tv/receiver.js](tv/receiver.js) | Plays the stream on the TV, in ES5 |

### What the TV taught me

- **Pictures are a dead end.** Drawing one 1080p JPEG takes this TV about 100 ms, so about 10 a second. Its video decoder manages 60.
- **Claim that every frame is a key frame.** This TV rejects MP4 fragments that do not start with one, and plays them fine when they say they do.
- **Never change the frame rate.** The TV dropped frames when the stream went from 60 to 24 fps. A steady 60 with repeated frames fixed it.
- **Video needs company.** With no sound track, playback froze after two seconds.

## Set up

You need macOS 14 or later, Xcode command line tools, Node 22.4 or later from [nodejs.org](https://nodejs.org), and an LG webOS **signage** display. Home LG TVs install apps differently and are untested. Give the Mac and TV fixed addresses in your router: the TV app has the Mac's address built in.

**1. Build both apps**

```sh
npm ci
npm run build:tv
npm run build
```

**2. Install the TV app, once.** This replaces any signage app already on the display. Start the download server:

```sh
TV=<tv address> npm run serve:tv
```

On the TV, open the signage app settings (`TV=<tv address> node bridge/lg.mjs settings` opens them), then set:

| Setting | Value |
|---|---|
| Application Launch Mode | Local |
| Fully Qualified Domain Name | On |
| URL | the address the command printed |
| Application type | IPK |
| Rotation | 0° |

Choose **Local Application Upgrade → Remote → Confirm**. Do not choose any firmware option.

**3. Connect.** Open `Mac Mirror.app`, enter the TV's address and press **Connect**. Allow Screen Recording and Local Network on the Mac, and accept the pairing request on the TV.

`npm test` checks the whole stream on the Mac, with the test standing in for the TV. It needs FFmpeg.

## Limits

- Trusted networks only. The stream is not encrypted, and the only check is the TV's address.
- The second screen uses `CGVirtualDisplay`, a private macOS API that an update could break.
- Protected video, such as some streaming services, may show as black.
- The Mac must use Wi-Fi as `en0`. Set `MAC_IP` for the scripts if yours differs.

Built in one night with Codex and Claude Code. [MIT licence](LICENSE).

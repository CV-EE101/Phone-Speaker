# PhoneSpeaker

Turn an iPhone into a wireless speaker for a Windows 11 PC. The PC captures its
own output mix and streams raw 16-bit PCM over your Wi-Fi; the phone plays it.

There are two ways to listen:

| | Latency | Setup |
|---|---|---|
| **Browser** (Safari) | ~250–350 ms | Open a URL. Nothing to install. |
| **Native app** (sideloaded) | ~120–200 ms | Needs a build step, see below. |

Start with the browser. It works in about ninety seconds, and if the latency is
fine for what you're doing you can stop there.

**What this is good for:** music, podcasts, YouTube, anything where you can live
with a fraction of a second of delay. **What it isn't good for:** games, calls,
or anything needing tight lip-sync. Wi-Fi and iOS audio scheduling put a floor
of roughly 100 ms under any approach like this.

```
PhoneSpeaker/
├─ windows/          the server you run on your PC
│  ├─ server.py
│  ├─ requirements.txt
│  ├─ run.bat
│  └─ web/index.html the browser player
├─ ios/              the native app
│  ├─ PhoneSpeaker/  Swift sources
│  └─ project.yml    XcodeGen spec
└─ .github/workflows/build-ipa.yml
```

---

## Part 1 — Run the server on Windows

You need Python 3.10 or newer. Install it from python.org and tick **Add
python.exe to PATH** during setup.

Then just double-click **`windows/run.bat`**. The first run creates a virtual
environment and installs the two dependencies; later runs start straight away.

Or do it by hand:

```bat
cd windows
python -m venv .venv
.venv\Scripts\activate
pip install -r requirements.txt
python server.py
```

You should see something like:

```
[14:02:11] Capturing: Speakers (Realtek(R) Audio) [Loopback]
[14:02:11] Format:    48000 Hz, 2 ch, 16-bit

  Browser player   http://192.168.1.20:8080
  iOS app          connect to 192.168.1.20  (port 43117)
```

**Windows Firewall** will pop up the first time. Tick **Private networks** and
allow it. If you dismissed the prompt, run this once in an admin PowerShell:

```powershell
New-NetFirewallRule -DisplayName "PhoneSpeaker" -Direction Inbound `
  -Program (Get-Command python).Source -Action Allow -Profile Private
```

### Picking a different source

`python server.py --list-devices` shows every loopback device;
`python server.py --device 12` captures a specific one.

### Silencing the PC's own speakers

This is the one genuine annoyance. Loopback capture sits *after* the master
volume control, so muting your PC also mutes the stream.

The clean fix is a virtual output device — install
[VB-Audio Virtual Cable](https://vb-audio.com/Cable/) (free), set **CABLE
Input** as your default Windows playback device, then run
`python server.py --list-devices` and pass the CABLE loopback index with
`--device`. Your PC goes quiet, the phone gets everything.

---

## Part 2 — Listen in the browser

On the iPhone, open Safari and go to the `http://…:8080` address the server
printed. Tap **Start playback**.

Two iOS quirks worth knowing:

- **Turn silent mode off.** Safari mutes web audio otherwise, without any error
  — it just looks broken. The iPhone 15 Pro and later have no ringer switch;
  check the bell icon in Control Center, or use the Action Button.
- **Keep the tab in front.** Safari suspends audio when you switch apps or lock
  the phone. The page holds a screen wake lock while playing, so it won't sleep
  on its own.

The meter on the page is live, so it doubles as a diagnostic: bars moving means
packets are arriving. If the **Dropouts** counter climbs steadily you're losing
audio to Wi-Fi congestion — move closer to the router, or switch to 5 GHz.

---

## Part 3 — Build and sideload the native app

The app is a small SwiftUI project: it plays with the screen locked, survives
app switching, and shaves ~100 ms off the browser's latency.

The catch: building an iOS app requires macOS. There's no way around that. But
you don't need to *own* a Mac — option A below borrows one for free.

### Option A — GitHub Actions, then Sideloadly (no Mac needed)

1. Push this folder to a GitHub repository.
2. Go to **Actions → Build unsigned IPA → Run workflow**. It takes a few
   minutes and produces a `PhoneSpeaker-ipa` artifact.
3. Download and unzip that artifact on your PC to get `PhoneSpeaker.ipa`.
4. Install [Sideloadly](https://sideloadly.io/) on Windows (it will install
   iTunes/iCloud drivers if you don't have them).
5. Plug in the iPhone, drag the `.ipa` into Sideloadly, enter your Apple ID,
   and hit **Start**.
6. On the phone: **Settings → General → VPN & Device Management**, tap your
   Apple ID, and **Trust**.

### Option B — Xcode on a Mac

```bash
brew install xcodegen
cd ios && xcodegen generate && open PhoneSpeaker.xcodeproj
```

Set your team under **Signing & Capabilities**, change the bundle identifier to
something unique, pick your phone, and press Run. If you'd rather not install
XcodeGen, make a new iOS App project called PhoneSpeaker, drag in the six Swift
files, and add these keys to the target's **Info** tab:

- `NSLocalNetworkUsageDescription` — any sentence explaining the local network use
- `UIBackgroundModes` → an item with value `audio`

### Option C — AltStore / SideStore

Feed the same `.ipa` from option A to AltStore instead. Slightly more setup
than Sideloadly, but it re-signs the app in the background so you don't have to
do it manually every week.

### About the seven-day limit

A free Apple developer account signs apps for **7 days**, then the app stops
opening until you re-install it. You can also only have 3 sideloaded apps at a
time. A paid account ($99/yr) extends signing to a year. AltStore's automatic
renewal is the least painful way to live with the free tier.

### Using it

Open the app, tap **Scan the network**, and pick your PC — or type the IP the
server printed. Allow the local network prompt when iOS asks; if you decline it
the app will sit at "Connecting" forever, and you'll have to re-enable it under
**Settings → Privacy & Security → Local Network**.

---

## How it works

The server opens a WASAPI loopback stream on your default output device, which
hands back exactly what the speakers are playing. Every 10 ms chunk is split
into 5 ms UDP packets (960 bytes, small enough to never fragment) with a
16-byte header carrying the sample rate, channel count and a sequence number.

The phone drops arriving audio into a ring buffer and an `AVAudioSourceNode`
pulls from it. That buffer is the whole trick: it absorbs Wi-Fi jitter, and
gaps in the sequence numbers get patched with silence so playback stays aligned
instead of sliding earlier with every lost packet.

There's no clock synchronisation between the two machines, so their crystals
drift a few parts per million apart. Left alone the buffer would slowly fill up
(or drain) over the course of an hour. Both players watch the fill level and
shed samples once it crosses a ceiling — you may hear a very brief tick every
so often, which is that correction happening.

UDP with no retransmission is deliberate. A dropped packet is 5 ms of silence
you'll never notice; a retransmitted one would arrive too late to be useful and
would push everything behind it back.

### Trimming the latency

If your Wi-Fi is solid, you can go lower. In `ios/PhoneSpeaker/AudioEngine.swift`:

```swift
targetSamples  = Int(rate * 0.11) * channels   // try 0.05
ceilingSamples = Int(rate * 0.32) * channels   // try 0.15
```

The browser equivalent is the `target` and `ceiling` values in
`windows/web/index.html`. Lower means less delay and more dropouts; find the
point where it starts crackling and back off a little.

---

## Troubleshooting

**Server exits with "Could not find a loopback device."**
Run `python server.py --list-devices` and pass an index with `--device`. This
usually means your default output is a virtual or Bluetooth device with an
unusual name.

**Silence, but the meter is moving.** Silent mode is on, or the phone's volume
is down. In the app, also check the in-app volume slider.

**Silence and no meter movement.** Nothing is playing on the PC, or the master
volume is muted (see the VB-Cable note above), or you're capturing the wrong
device.

**Nothing found when scanning.** Some routers block broadcast between clients —
"AP isolation" or "client isolation" in the router settings. Type the IP
manually instead; that path doesn't use broadcast.

**Constant crackling.** Wi-Fi. Put the PC on Ethernet if you can, use the 5 GHz
band, and raise the buffer values above.

**Audio is behind the video.** Expected. VLC lets you nudge audio with `j`/`k`;
most players have an A/V sync offset somewhere in their settings.

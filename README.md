# TouchStats

![The TouchStats strip on the Touch Bar](docs/touchbar-open.png)

Tap the chip in the Control Strip (right side of the Touch Bar) to open the strip above;
without it open, the Touch Bar looks like this:

![The Control Strip with the TouchStats button](docs/touchbar-closed.png)

Your Mac's vitals and your AI coding limits, right on the **Touch Bar** and in the menu bar.

- **CPU**, **memory**, **Intel** and **AMD** GPU load
- CPU and GPU temperature
- fan speed
- internet speed: **Wi-Fi** or **Ethernet** (through any adapter), download ↓ and upload ↑ in Mbps,
  measured with macOS's built-in speed test (on launch, when the network changes, hourly, or tap the tile)
- battery
- how much of your **Claude** limit is used (5-hour window and weekly), with an animated pixel critter
- how much of your **Cursor** limit is used, if Cursor is installed

Colors follow the load: up to 15% light gray, up to 50% yellow, up to 85% orange, above that red.
Limits show how much is used (0% fresh, 100% used up): under 50% green, 50–75% yellow, 75–85% orange, above 85% red.

## Install

1. Download `TouchStats-<version>.dmg` from **Releases**.
2. Open it and drag **TouchStats** into **Applications**.
3. First launch: in Applications, right-click TouchStats → **Open** → **Open**.
   The app isn't signed with a paid Apple certificate, so macOS asks once.
   If macOS says the app is "damaged", run this in Terminal:
   ```bash
   xattr -dr com.apple.quarantine /Applications/TouchStats.app
   ```
4. A chip button appears in the **Control Strip** (right side of the Touch Bar). Tap it to open
   the TouchStats strip; swipe it left and right to see everything. Brightness, volume, mute,
   Siri and the music button stay where they are.

TouchStats turns on **Launch at Login** on first run; you can switch it off in the menu bar icon's menu.

### Claude and Cursor limits

Nothing to set up. If the **Claude** app (or Claude Code) or **Cursor** is installed and signed in,
TouchStats picks up the usage automatically. If an app isn't there, its tile doesn't appear at all.

- **Claude** — read from the usage the Claude app records on your Mac, so it can lag a little.
  If you also use Claude Code (`claude`, then `/login`), the numbers come live from the server.
- **Cursor** — read with Cursor's own sign-in. Newer versions encrypt it, so macOS asks once
  to let TouchStats read "Cursor Safe Storage": click **Always Allow**.

### Hidden Bar, Bartender, Ice

The TouchStats icon is a regular menu bar icon. Hold **⌘** and drag it into the section you want;
its position is remembered.

## Requirements

- macOS 13 or later
- MacBook Pro with a Touch Bar (without one, you get just the menu bar icon)
- Intel or Apple Silicon

## Performance

About 2.5% of one CPU core and ~30 MB of memory with the animation on, about 0.7% with it off
(menu → **Touch Bar Animation**). Nothing runs while the display is asleep.

## Build from source

Only the Command Line Tools are needed (`xcode-select --install`).

```bash
git clone https://github.com/AndyW1ck/TouchStats.git
cd TouchStats
./build.sh --install   # build and install to /Applications
./make-dmg.sh          # build the installer build/TouchStats-<version>.dmg
/Applications/TouchStats.app/Contents/MacOS/TouchStats --once   # print all readings
```

## How it works

A single `main.swift`, no dependencies:

- CPU and memory — Mach `host_statistics`;
- GPUs — `PerformanceStatistics` of `IOAccelerator` in IOKit;
- temperatures and fans — SMC sensors through IOKit;
- network — the primary interface from SystemConfiguration, Wi-Fi link rate from CoreWLAN,
  traffic counters from the kernel, internet speed from `/usr/bin/networkQuality` (Apple's servers);
- Touch Bar — private `DFRFoundation` APIs (the same approach as MTMR and Pock);
- Claude — the usage the Claude app records in its own local file; if Claude Code is signed in,
  `api.anthropic.com/api/oauth/usage` with that sign-in instead (live numbers);
- Cursor — usage data from cursor.com with the sign-in stored by the Cursor app.

The Claude and Cursor endpoints are undocumented and may break if those services change them.

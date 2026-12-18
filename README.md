# Soundcore for the Freaking Hex

You are writing a bug report on your desktop. Your mic is paired to your Mac. Normally that means switching devices or reaching for a different mic.

With this project, click in the bug report, double-tap your **soundcore Work**, wait for [Hex](https://anoma.ly/hex) to start, and say what went wrong. Double-tap again. Your words land in the report, ready for you to check before sending. You can also just use it on a Mac.

**[Try the cleanup demo](https://henry.russell.ac/soundcore-for-the-freaking-hex/#demo)** - [Set up the bridge](SETUP.md) - [Give this to an agent](AGENTS.md) - [See the tests](tests/cleanup.mjs)

**Experimental.** This is an independent integration for Work D3200, tested with firmware 03.68 and Hex 3.9.0. A connected pendant can still miss a gesture. Keep F18 available. A heartbeat proves the control link responds, not that the touch sensor is sending events.

## Pick the smallest setup you need

| You want | Start here |
| --- | --- |
| Cleaner text on either computer | [Hex transform](SETUP.md#1-cleanup-only) |
| Pendant start and stop on a Mac | [Mac bridge](SETUP.md#2-mac-bridge) |
| One mic across two computers | [Windows extension](SETUP.md#3-windows-extension) |
| A coding agent to set it up | Give it [AGENTS.md](AGENTS.md) and specify your target machines |

## Why it works this way

The Work sends a Bluetooth control message separately from its microphone audio. Opening a second recorder can flip the hardware state. The bridge checks active capture, routes a new tap using Synergy screen transitions and keeps the stop with the recorder that started. It pauses routine Bluetooth checks during capture and can refresh a quiet link after a manual finish. It cannot recover a gesture that never arrives.

Windows receives mono 16 kHz PCM. The receiver plays it into CABLE Input. Hex records from CABLE Output. A Windows virtual cable is unnecessary for Mac-only use.

**Privacy boundary.** The public Mac build binds to loopback by default. Optional LAN mode uses a shared token and unencrypted TCP. Both token and audio can be observed on the path. Only use it on a trusted isolated link. Never expose port 47891 publicly. The repository contains source and synthetic examples. Keep generated apps, logs, credentials and recordings private.

## Example

> Can you, can you move it to Tuesday, actually Wednesday?

becomes

> Can you move it to Wednesday?

The local transform handles narrow corrections, some repeated starts, explicit lists of three to five items and paragraph breaks. Hex's Apple Intelligence step can time out on longer input. The transform works independently. An [optional on-device paragraph helper](SETUP.md#optional-mac-paragraph-experiment) can group longer prose without asking a model to regenerate the text. Check important dates and numbers yourself.

<details>
<summary>Where do I change my mic or cleanup settings in Hex?</summary>

Open **General** to select your microphone. Use soundcore Work on the Mac and CABLE Output on Windows. In **Output**, add Clear dictation as the last step once the transform is installed. The pictures show Hex's sample settings.

<a href="docs/hex-input.png"><img src="docs/hex-input.png" width="48%" alt="General settings and audio device picker"></a>
<a href="docs/hex-output.png"><img src="docs/hex-output.png" width="48%" alt="Output and cleanup settings"></a>

[Hex 3.9.0 example screenshots](https://github.com/anomalyco/hex/tree/v3.9.0/tests/golden) - [MIT license](docs/HEX-LICENSE.txt)

</details>

## What was tested

* Node exercises the same cleanup function used by Hex, including preservation and repeat application.
* The Objective-C harness simulates missed replies, sleep, stale state, overlapping recorders, manual finishes and long idle periods.
* The C++ harness checks routing, stale commands, disconnects and audio session ownership.
* Live trials have included Mac and Windows dictation. Intermittent missed taps and simultaneous T3 audio remain open hardware cases. Simulations cannot certify a particular headset or Bluetooth stack.

The public template replaces local device and signing identities with build inputs. No installer, telemetry, app binaries or third-party drivers are bundled. Source is published for inspection. No open-source license has been selected yet.

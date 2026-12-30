# solstone-garmin

the [solstone](https://solstone.app) app for Garmin watches, built for voice
sessions you start on your wrist so they move through the solstone app on your
phone into your journal. when your phone is out of reach, audio stays on your
watch until it reconnects.

## status

published on the Garmin Connect IQ Store (Connect IQ API level 6.0.3+, SDK
9.3.0), targeting all 23 watches declared in `manifest.xml`. works with the
solstone app on iphone and android.

## how it works

1. open `solstone` from the watch's apps menu or a button shortcut and start a
   voice session. (the app omits a glance and watch-face complication because
   Garmin closes apps launched from those surfaces after about two minutes and
   stops the microphone when returning to the watch face.)
2. audio is encoded on the watch as 16 kHz mono Ogg Opus with noise reduction
   (`FILTER_NREC`, when supported) in 5-minute segments and stored on the watch
   in `Application.Storage`. it moves over Bluetooth in strict half-duplex
   bursts: directly to the solstone app on iphone (where Garmin Connect is used
   during setup to find and choose the watch), or through Garmin Connect to the
   solstone app on android.
3. when your phone is away, over half an hour of voice audio fits on the watch;
   the session stops when storage fills without overwriting audio that has not
   reached your phone yet. once your phone reconnects, waiting audio moves
   oldest first and continues in the background after you close the watch app.

## privacy

- audio stays on your watch until it moves over Bluetooth to the solstone app
  on your phone, and from there into your journal on a device you own. on
  iphone, Garmin Connect is used during setup to find and choose the watch, and
  audio moves directly to the solstone app; on android, audio moves through
  Garmin Connect to the solstone app.
- the watch holds no journal credentials and makes no direct connection to any
  sol pbc server or to the internet.
- the app declares only the three Connect IQ permissions it uses:
  `AudioInput`, `Background`, and `Communications`. it declares no location,
  sensor, or fitness-activity permissions, creates no Garmin FIT activities,
  and includes no analytics, tracking, or crash-reporting SDKs.

## supported watches

the 23 Connect IQ 6.0.3+ watches with a built-in microphone declared in
`manifest.xml`:

- Approach S72 (43mm, 47mm)
- D2 Mach 2, D2 Mach 2 Pro
- fēnix 8 (43mm, 47mm/51mm, Pro, Solar 47mm, Solar 51mm)
- fēnix 9 (43mm, 47mm/51mm, Pro 43mm/47mm/51mm, Pro Solar 47mm/51mm)
- Forerunner 570 (42mm, 47mm), Forerunner 970
- MARQ (Gen 3)
- Venu 4 (41mm, 45mm), Venu X1

## layout

```text
manifest.xml            app identity, 23 microphone watches, 3 permissions
monkey.jungle           Connect IQ build configuration
source/
  SunArc.mc             sun-arc and night-constellation sky renderer
  VoiceApp.mc           minimal AppBase shell (keeps 64 KB background VM lean)
  VoiceBgService.mc     isolated 64 KB background ServiceDelegate burst drainer
  VoiceCaptureEngine.mc ISR-minimal audio callbacks and continuous 5-minute Audio.Capture loop
  VoiceController.mc    foreground master timer, session lifecycle, display gating
  VoiceFace.mc          first screen's two controls, and details layout
  VoiceOggSplitter.mc   streaming Ogg Opus page-boundary splitter with CRC-32 rebasing
  VoiceProtocol.mc      SLV3/SLVS binary framing, tag16, SPSC metadata keys
  VoiceStorageRing.mc   single-writer integer-keyed ring with empty-window compaction
  VoiceTransport.mc     strict half-duplex burst-and-ACK Bluetooth transport
  VoiceView.mc          snapshot-to-face adapter; START, BACK and tap handling, touch lock
  GlowProto.mc          glow (voice, tapped notes, or both): SLG1 message fields, slots and keys
  GlowStore.mc          glow kept in its own slots until the phone has it
  GlowSender.mc         sends glow in turn with recordings
  GlowBg.mc             what a background wake sends of a glow
  GlowMic.mc            glow's microphone: clips, windows, and when a glow ends
  GlowPage.mc           the glow page, its touches and keys
  GlowNotes.mc          the notes to pick from, and what stays between glows
  VoiceUnitTests.mc     Connect IQ Run No Evil unit tests (--unit-test only)
  Glow*UnitTests.mc     the same, for glow
resources*/             watch strings ("solstone"), resolution-matched launcher icons (SVGs and MIP PNGs), and glow's pictures and lists
docs/protocol.md        SLV3/SLVS/SLG1 binary wire formats and half-duplex flow
scripts/                formatting/SPDX/permission checks, simulator test runner, and the script that makes glow's note lists
```

## build & test

requires Garmin Connect IQ SDK 9.3.0+ (`monkeyc`, `monkeydo`, `simulator`) with
device profiles installed for the targets in `manifest.xml`.

```bash
make install     # verify Connect IQ toolchain
make build       # release .prg for fr970 (override with DEVICE=fenix847mm)
make build-all   # strict zero-warning release builds across all 23 watches
make test        # simulator unit tests across AMOLED, MIP Solar, 2-button, and rect targets
make ci          # format-check + build-all + test
make package DEV_KEY=/path/to/developer_key.der  # signed .iq store bundle
```

`make build`, `make build-all`, `make test`, and `make ci` generate an
ephemeral local RSA-4096 signing key under `bin/` automatically when `DEV_KEY`
is not set. `make package` requires an explicit `DEV_KEY`.

see [AGENTS.md](AGENTS.md) for architecture invariants and Connect IQ runtime
constraints, and [docs/protocol.md](docs/protocol.md) for the wire and storage
specification.

## license

AGPL-3.0-only. see [LICENSE](LICENSE).

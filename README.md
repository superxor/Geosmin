<img width="170" src=".github/assets/DefaultAppIcon.png" alt="Geosmin App Icon" align="left"/>

<div>
<h3>Geosmin</h3>
<p>An offline macOS music player for audiophiles, forked from <a href="https://github.com/kushalpandya/Petrichor">Petrichor</a>, with bit-perfect Direct output to USB DACs, CUE sheet playback, and stereo SACD ISO support.</p>
<p>Named after <a href="https://en.wikipedia.org/wiki/Geosmin">geosmin</a>, the compound behind the smell of rain on soil (petrichor).</p>
<p>There is also <a href="https://superxor.github.io/Geosmin-iOS/">Geosmin for iOS</a> (<a href="https://github.com/superxor/Geosmin-iOS">source</a>).</p>
</div>

<br/><br/>

<div align="center">
<a href="https://github.com/superxor/Geosmin/blob/main/LICENSE"><img alt="License" src="https://img.shields.io/badge/license-PolyForm%20Noncommercial%201.0.0-ffa726?style=flat-square"></a>
<a href="https://github.com/superxor/Geosmin/"><img src="https://img.shields.io/badge/platform-macOS-blue.svg?label=Platform&style=flat-square&logo=apple" alt="Platform"/></a>
<a href="https://github.com/kushalpandya/Petrichor"><img alt="Forked from Petrichor" src="https://img.shields.io/badge/fork-Petrichor-9e9e9e?style=flat-square"></a>

<br/>
<br/>

<img src="images/discover.jpg" width="824" alt="Geosmin Discover view with a stereo DSD track loaded in the player bar"/><br/>

</div>

---

## Download

Grab the latest DMG from the [releases page](https://github.com/superxor/Geosmin/releases).

I don't have a paid Apple Developer account, so builds are ad-hoc signed and Gatekeeper will block the first launch. Drag Geosmin into Applications, try opening it once so macOS registers the block, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

## Direct mode

Geosmin keeps everything from Petrichor (library browsing, queue, lyrics, smart playlists, internet radio) and adds a **Direct** playback path that takes exclusive control of a Core Audio output and sends integer PCM or DoP straight to your DAC, bypassing macOS mixing, resampling, and software volume.

You can toggle it in **Settings → General → Playback** under **Direct output to DAC** and choose a specific device (or leave it on **System output**). While playing, the status line beneath the picker shows the active stream format, e.g. `96 kHz / 24-bit, bit-perfect`.

<p align="center">
<img src="images/settings.jpg" width="520" alt="Settings with Direct output to DAC on; PCM in Direct mode is bit-perfect up to 32-bit / 768 kHz when the file and DAC support it"/>
</p>

| | Normal mode | Direct mode |
| --- | --- | --- |
| Engine | [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) (FFmpeg) | Core Audio HAL (exclusive hog mode) |
| PCM | 32-bit float through the macOS mixer | Bit-perfect integer PCM at native sample rate and bit depth, up to 32-bit / 768 kHz (FLAC, ALAC, WAV, AIFF, CAF, WavPack, APE) |
| DSD | `.dsf`/`.dff` decoded by Crescendo; stereo SACD ISO decimated to 88.2 kHz PCM | `.dsf`, `.dff`, and stereo SACD ISO over DoP up to DSD256 |
| DSP | Gapless, crossfade, ReplayGain, 10-band EQ, spatial audio | Disabled so the stream stays bit-exact |
| Output | macOS system output | Any connected Core Audio device (or system output if unset) |
| Radio | Crescendo | Automatically falls back to Crescendo for streams |

When playback stops or Direct mode is turned off, the DAC is returned to a mixable format and macOS restores your previous default output. Both CUE sheets and SACD ISOs work whether Direct mode is on or off; if you play a lossy or obscure format that Direct mode doesn't decode (like WMA or Musepack), Geosmin will let you know and suggest turning Direct mode off. Multichannel files (5.1 FLAC and the like) play front left/right only in Direct mode — the remaining channels are dropped rather than downmixed, because downmixing would process the samples and break bit-exactness. Geosmin notifies you when a multichannel file starts, and the signal-path panel lists what was dropped; normal mode downmixes through the system mixer.

### Checking what your DAC supports

Not sure what your DAC can actually do? Open **Probe DAC rates** in **Settings → General → Playback** (the same button lives in the signal-path panel behind the player's format badge). The read-only list shows which rates the device advertises — hi-res PCM plus the DoP carrier rates behind DSD64/128/256 — without interrupting playback. **Verify rates** goes further and sets the DAC to each rate in turn to confirm it really locks, so you can tell an advertised rate from one the hardware actually holds.

Geosmin refuses to play a file whose rate the DAC doesn't advertise, naming the format it can't open (e.g. *"The DAC can't play DSD256 — it lacks the 705.6 kHz DoP carrier"*) in a visible notification banner, so a track never gets silently resampled to sneak past a limit and a refusal is never easy to miss — whatever the verdict, what reaches the DAC is bit-perfect.

DSD rides over DoP, and the container matters: Geosmin picks the device format the DAC's firmware can actually demodulate, including DACs that only expose true 24-bit packed formats — wider containers decode as noise on some firmware, so DoP there would otherwise arrive as static.

<p align="center">
<img src="images/dacprobing.jpg" width="320" alt="DAC capabilities probe listing hi-res PCM and DoP carrier rates; locked rows are marked"/>
</p>

## Seeing what the DAC is playing

**Spectrum analyzer** (Window → Spectrum Analyzer, ⌥⌘S) opens a real-time FFT of the stream in Direct mode. A read-only tap on the render callback feeds a lock-free FFT — no allocations, no locks on the audio thread — and DoP streams are decoded to PCM with the same 256-tap filter the shared-mode SACD path uses, so the spectrum matches the DAC's reconstructed output rather than a resampled guess. A Bars/Waterfall/3D picker switches between a scrolling spectrogram with log-spaced frequency and heat-mapped magnitude, and a **3D waterfall** that stacks ten seconds of frozen spectrum snapshots into a receding surface colored by intensity — drag or use the arrow keys to orbit the camera. A **Goniometer** mode adds a Lissajous phase scope (left vs. right) over an EBU-style correlation meter reading −1 (out of phase), 0 (wide), +1 (mono), fed from the same decoded PCM as the spectrum so it shows exactly what the DAC plays. A live level strip reports true peak (with hold), a ~100 ms RMS window, and crest factor, and the current view exports as PNG.

<p align="center">
<img src="images/FTT.jpg" width="400" alt="Geosmin spectrum analyzer showing log-spaced FFT bars"/>
<img src="images/wave.jpg" width="400" alt="Geosmin spectrogram waterfall with heat-mapped magnitude over time"/>
</p>

<p align="center">
<img src="images/3D.jpg" width="400" alt="Geosmin 3D waterfall spectrogram with ten seconds of history receding into depth, colored by intensity"/>
</p>

The signal-path panel backs the bit-perfect claim with measurements rather than assertions: underrun counts, a 30-second ring-buffer fill sparkline that shows the decoder staying ahead (or dipping on a seek), and — for DoP — a marker-integrity check that validates the 0x05/0xFA marker cadence on every packed word handed to the DAC, with per-track violation counters.

<p align="center">
<img src="images/signalpath.jpg" width="400" alt="Geosmin signal-path panel with ring-fill sparkline and DoP marker integrity counters"/>
</p>

## Measuring dynamic range and loudness

Right-click any track → **Measure Dynamic Range**. One decode pass computes the official **DR14** value (3-second blocks, second-highest block peak, loudest 20% dropped — the `dr14_t.meter` algorithm, verified bit-exact against the reference implementation), **EBU R128 / BS.1770 integrated loudness** in LUFS with the standard absolute and relative gating (cross-checked against FFmpeg's `ebur128`), and **EBU Tech 3342 loudness range** (LRA, in LU) with the reference −70/−20 LU gating and interpolated p95–p10 percentiles. Results appear in the track's Audio Analysis section and persist in your library database.

The same pass also records two timelines. A **per-second momentary-loudness timeline** (LUFS-M, 3 s short-term windows) shows how the track's loudness moves over time, and a **per-block DR timeline** turns the DR14 pass's stored block peaks and RMS values into a compression map — the official DR formula applied per 3-second block instead of track-wide — with the track's overall score drawn as a reference line. Neither costs extra I/O or decoding, and both graphs auto-fit with the integrated values as dashed reference lines. Measured values export as **CSV** for spreadsheet comparison against loudness-war.info or dr14_t.meter.

Works on PCM and DSD alike — DSF and SACD ISO tracks are decoded through the same DoP stack. Measurement is display-only: nothing here ever touches playback, and Direct mode stays bit-perfect.

<p align="center">
<img src="images/DR.jpg" width="400" alt="Geosmin track detail showing measured true-DR, loudness range, and the loudness and per-block DR timelines"/>
</p>

## Hardware testing

Direct mode has been verified on a **Topping DX5 II** (USB, XMOS XU316) with Core Audio hog mode active and both physical and virtual stream formats locked to non-mixable integer PCM matching the DAC's display:

| Source | DAC lock |
| --- | --- |
| 16-bit / 44.1 kHz FLAC | 44.1 kHz (24-bit integer container) |
| 24-bit / 96 kHz FLAC | 96 kHz / 24-bit integer |
| DSD128 `.dsf` | DoP at 352.8 kHz (DSD 5.64 MHz) |
| DSD256 `.dsf` | DoP at 705.6 kHz (DSD 11.28 MHz) |
| WavPack DXD 32-bit / 384 kHz `.wv` | 384 kHz / 32-bit integer (bit-exact vs FFmpeg) |
| Stereo SACD ISO (DST-compressed DSD64) | DoP at 176.4 kHz (DSD 2.82 MHz, bit-exact vs FFmpeg `dstdec`) |

Gapless CUE transitions were tested both within a single 384 kHz WavPack image and across multi-file side breaks without dropping the 384 kHz lock.

Why no DSD512: DoP packs 16 DSD bits per 24-bit PCM sample, so DSD256 (11.2896 MHz) runs inside a 705.6 kHz PCM stream. DSD512 (22.5792 MHz) would need 1.4112 MHz PCM, which exceeds Core Audio's 768 kHz limit.

## Features

- Folder-based offline library and folder tree view
- 40+ audio formats, plus CUE sheets and stereo SACD ISOs
- DAC capabilities probe: see and verify which sample rates your DAC locks to
- Real-time spectrum analyzer with spectrogram waterfall, 3D waterfall (orbitable camera), stereo phase scope & correlation meter, true-peak / RMS / crest meters, and PNG export (Direct mode)
- Signal integrity readouts: underruns, ring-buffer fill sparkline, DoP marker integrity
- Per-track true-DR (DR14), EBU R128 loudness, and loudness range, with per-second loudness and per-block DR timelines, plus CSV export
- A-B repeat for critical listening, gapless in both output modes
- Top-25 plays statistics over your deduplicated library
- Gapless playback, crossfade, ReplayGain, 10-band EQ, spatial audio, and AirPlay 2 (in normal mode)
- Drag-and-drop play queue, regular and smart playlists, M3U import/export, sidebar pinning
- Synced lyrics, mini player, immersive view, menu bar / dock controls
- Internet radio: a built-in list of quality-verified stations (including lossless streams), plus your own stations and collections
- Optional Last.fm scrobbling, Shortcuts / Siri support, and dark mode

Good file tags help a lot with library grouping and search.

## Supported formats

| Format | Extensions | Notes |
| --- | --- | --- |
| MP3 / MPEG Audio | `.mp3` `.mp1` `.mp2` `.mpa` `.m1a` `.m2a` `.mpeg` | Lossy |
| AAC | `.aac` `.m4a` `.m4r` `.adts` `.latm` `.loas` `.xhe` | Lossy |
| ALAC | `.alac` `.m4a` | Lossless |
| FLAC | `.flac` | Lossless |
| Ogg Vorbis | `.ogg` `.oga` `.ogx` | Lossy |
| Opus | `.opus` | Lossy |
| Speex | `.spx` | Lossy |
| WAV / Wave64 | `.wav` `.w64` | Lossless |
| AIFF | `.aiff` `.aif` | Lossless |
| APE (Monkey's Audio) | `.ape` | Lossless |
| WavPack | `.wv` | Lossless; bit-perfect in Direct mode up to 32-bit / 768 kHz |
| TTA / TAK / Shorten | `.tta` `.tak` `.shn` | Lossless |
| Musepack | `.mpc` | Lossy |
| DSD | `.dsf` `.dff` | Lossless; DoP up to DSD256 in Direct mode |
| SACD ISO | `.iso` | Stereo area only (raw DSD and DST); 88.2 kHz PCM normally or DoP in Direct mode |
| WMA | `.wma` | Lossy / lossless depending on stream |
| AC-3 / E-AC-3 / DTS | `.ac3` `.eac3` `.ec3` `.dts` | Lossy |
| AMR / AMR-WB | `.amr` `.awb` | Lossy |
| CAF / Matroska | `.caf` `.caff` `.mka` | Container<sup>1</sup> |
| AU / Sound Designer II | `.au` `.snd` `.sd2` | Lossless |

<sup>1</sup> Container formats and WMA are inspected directly rather than guessed from the extension, so lossless badges reflect the actual codec inside.

- **SACD ISO**: Verified against the ScarletBook master TOC so regular `.iso` files are ignored. Only the 2-channel stereo area is imported; multichannel areas are skipped.
- **CUE sheets**: Split into individual tracks from `INDEX` timestamps across single or multi-file images, hiding the raw backing image from your library. Tracks play gaplessly in both normal and Direct mode, including across side breaks.
- **Gapless in Direct mode**: Same-rate track transitions are spliced into the running stream — the DAC never stops or re-locks at the boundary, so DSD and PCM albums play edge to edge, bit-perfect.
- **Not supported**: DRM-protected files (`.m4p`, `.aa`, `.aax`), audiobook containers (`.m4b`), tracker modules (`.mod`, `.it`, `.s3m`, `.xm`), RealAudio (`.ra`, `.ram`), and MIDI (`.mid`, `.midi`).

## Privacy & permissions

Unlike upstream Petrichor, Geosmin isn't sandboxed because Direct mode needs exclusive Core Audio access and USB device access.

- Reads folders you add to the library and never modifies your audio files or folder layout. Write access is only used when exporting an M3U playlist.
- Network access is used to check GitHub Releases for newer versions (opens the release page in your browser, never auto-installs; automatic checks are off by default), and for optional features: artist bios/images, lyrics downloads, and album-cover fetching via MusicBrainz and the Cover Art Archive (all off by default; cover fetching sends album titles and artist names to MusicBrainz, at most one lookup per album), Last.fm scrobbling (inert until you connect an account; stores only a session key in Keychain, never your password), internet radio (on by default, but only contacts the network to fetch station artwork when the built-in list is seeded, when you download popular stations, or when you play/add a station), and manual problem reports. Station addresses are arbitrary, so the app permits plain-HTTP connections where a station requires them; every other endpoint above is HTTPS.
- No telemetry or analytics. Your library stays local.

## License & credits

New contributions in this repository are licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE); portions derived from [Petrichor](https://github.com/kushalpandya/Petrichor) remain under its original MIT license (Copyright (c) 2025–2026 Kushal Pandya; Copyright (c) 2026 superxor), reproduced in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md). Releases published before the relicense (up to v1.7.9) remain available under MIT for anyone who already obtained them.

- `DirectAudio/` was written for Geosmin, including the SACD ISO parser and DST decoder (`CSACD`), with [libwavpack](https://github.com/dbry/WavPack) 5.9.0 (BSD-3-Clause) vendored under `CWavPack`.
- [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) (proprietary binary) dynamically links FFmpeg (LGPL-2.1-or-later) and embeds TagLib (MPL-1.1), used for normal-mode playback and metadata.
- GRDB.swift is MIT.

See [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md) for the full list of third-party licenses.

Geosmin is free for personal, noncommercial use — the source is public to read, modify, and share under the license above. There is no analytics collection and no ads.

<img width="170" src=".github/assets/DefaultAppIcon.png" alt="Geosmin App Icon" align="left"/>

<div>
<h3>Geosmin</h3>
<p>A bit-perfect offline music player for macOS, by superxor. A fork of <a href="https://github.com/kushalpandya/Petrichor">Petrichor</a>.</p>
<p>The name comes from <a href="https://en.wikipedia.org/wiki/Geosmin">geosmin</a> (/dʒiˈɒzmɪn/ jee-OZ-min), a chemical with a distinct earthy or musty odor.</p>
</div>

<br/><br/>

<div align="center">
<a href="https://github.com/superxor/Geosmin/blob/main/LICENSE"><img alt="GitHub License" src="https://img.shields.io/github/license/superxor/Geosmin?label=License&style=flat-square&color=ffa726"></a>
<a href="https://github.com/superxor/Geosmin/"><img src="https://img.shields.io/badge/platform-macOS-blue.svg?label=Platform&style=flat-square&logo=apple" alt="Platform"/></a>
<a href="https://github.com/kushalpandya/Petrichor"><img alt="Forked from Petrichor" src="https://img.shields.io/badge/fork-Petrichor-9e9e9e?style=flat-square"></a>

<br/>
<br/>

<img src=".github/assets/hero_screenshot.png" width="824" alt="Screenshot"/><br/>

</div>

---

## Download

The current disk image is on the [releases page](https://github.com/superxor/Geosmin/releases). There is no paid Apple Developer account, so the DMG is unsigned and Gatekeeper blocks the first open. Open the DMG, drag Geosmin to Applications, and try to launch it. macOS refuses that launch. Open System Settings → Privacy & Security and click Open Anyway.

## What Geosmin changes

Geosmin keeps Petrichor's library, queue, lyrics, playlists, and radio, and adds a **Direct** output path that sends the file to a chosen DAC without a mixer, resampler, or software volume in the way.

Direct mode is in **Settings → General → Playback**. Turn on **Direct output to DAC** and pick the device from **Output device**. **System output** follows whatever macOS is using. While a file plays, the line under the device shows the stream that was opened, for example `96 kHz / 24-bit, bit-perfect`.

<p align="center">
<img src="images/settings.jpg" width="520" alt="Settings, General tab. Direct output to DAC is on, and the output device menu has DX5 II selected."/>
</p>

| | Petrichor | Geosmin, Direct mode off | Geosmin, Direct mode on |
| --- | --- | --- | --- |
| Playback | [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) (FFmpeg) | Same Crescendo path | Core Audio HAL on the device you pick |
| PCM | Float, mixed with the rest of macOS | Float, mixed with the rest of macOS | Integer samples at the file's rate and bit depth. FLAC, ALAC, WAV, AIFF, CAF, and WavPack (including DXD 32-bit / 384 kHz) stay bit-perfect |
| DSD | Decoded or converted by the engine | Same | `.dsf`, `.dff`, and stereo **SACD ISO** (uncompressed DSD and DST-compressed DSD64) packed as DoP through DSD256. DSD512 does not play: DoP would need 1.4112 MHz, which Core Audio will not open, and macOS will not release the USB interface used for native DSD |
| Processing | Gapless, crossfade, ReplayGain, EQ, spatial audio | Same | Those controls are off. Any of them would break a bit-perfect stream or the DoP markers |
| Output device | The system output | The system output | Any connected output. Nothing is hardcoded to one DAC. Empty choice means the system output |
| Radio | Crescendo | Crescendo | Direct mode turns off for a stream and comes back for local files |

Direct mode hogs the device, switches its rate to the file, and plays through a non-mixable integer stream. Stopping puts that device back into a mixable format and restores the previous default output, so macOS does not abandon the DAC for the built-in speakers.

WavPack (`.wv`), including **DXD 32-bit / 384 kHz**, and **SACD ISO** (`.iso`, stereo area, uncompressed DSD and DST-compressed DSD64) play bit-perfect in Direct mode. CUE sheets (`.cue`) split multi-file images into individual tracks that play gaplessly, and the raw image files they reference are hidden from the library. The other FFmpeg-only extensions ask you to turn Direct mode off. CUE and SACD ISO tracks require Direct mode and prompt you to turn it on.

## Tested on a Topping DX5 II

Direct mode was hardware-tested on a **Topping DX5 II** (USB, XMOS XU316). While each file played, Core Audio reported the DX5 II as the running device, hogged by Geosmin, with both the physical and virtual stream formats locked to non-mixable integer PCM. The DAC's own display matched the file.

| File | What the DX5 II locked to |
| --- | --- |
| 16-bit / 44.1 kHz FLAC | 44.1 kHz, 24-bit integer container |
| 24-bit / 96 kHz FLAC | 96 kHz, 24-bit integer |
| DSD128 `.dsf` | DoP at 352.8 kHz, shown as DSD 5.64 MHz, with sound |
| DSD256 `.dsf` | DoP at 705.6 kHz, shown as DSD 11.28 MHz, with sound |
| **WavPack DXD** 32-bit / 384 kHz `.wv` | 384 kHz, 32-bit integer, bit-exact against an FFmpeg decode |
| **SACD ISO** stereo, DST-compressed DSD64 `.iso` | DoP at 176.4 kHz, shown as DSD 2.82 MHz, DST decoded bit-exact against FFmpeg's `dstdec` |

CUE sheets were checked too: consecutive tracks on one WavPack image, and the last track of one image into the first track of the next, both spliced gaplessly with the DX5 II left running at 384 kHz. Pause, stop, and playing the same file again were checked on the 44.1 kHz FLAC and the DSD256 file.

DoP packs 16 DSD bits into each 24-bit PCM sample, so the PCM rate is the DSD rate divided by 16. DSD256 (11.2896 MHz) is a 705.6 kHz PCM stream, which is what the DX5 II locked to above. DSD512 (22.5792 MHz) would need a 1.4112 MHz PCM stream. Core Audio's PCM ceiling is 768 kHz, so that stream cannot be opened. The DX5 II has a native USB DSD setting, and Geosmin tries it. On this Mac, `usbaudiod` keeps the interface, the open fails, and `01. IT'S ONLY LOVE.dsf` stops with "needs native USB path". The DAC stays on Core Audio.

## Summary

### ✨ Features

- Everything you'd expect from an offline music player!
- Supports over 40 audio file formats. See [Supported Formats](#supported-formats) for the complete list.
- Map your music folders and browse your library in an organized view.
- Stream Internet Radio and organize saved stations into collections.
- Synced lyrics of a playing track when available, including ability to download missing lyrics.
- Create, import or export playlists.
- Smart playlists with conditional, negative, and regular-expression rules.
- Manage the play queue interactively using drag and drop.
- Browse music using folder view when needed.
- Pin _anything_ (almost!) to the sidebar for quick access to your favorite music.
- Navigate easily: right-click a track to go to its album, artist, year, etc.
- Native macOS integration with menubar and dock playback controls, plus dark mode support.
- Miniplayer and immersive mode.
- Gapless playback, Crossfade, ReplayGain volume normalization, Equalizer, Spatial Audio, and AirPlay 2 output.
- Last.fm scrobbling support.
- Shortcuts and Automation API support along with Siri.
- Works well with large libraries containing thousands of songs.

💡 **Tip**: Geosmin relies heavily on tracks having good metadata for all its features to work well.

### 🎵 Supported Formats

Geosmin imports Petrichor's formats and adds **SACD ISO**. In Direct mode, FLAC, ALAC, WAV, AIFF, CAF, and **WavPack (including DXD 32-bit / 384 kHz)** play as integer PCM, and `.dsf`, `.dff`, and **stereo SACD ISO** play as DoP through DSD256. CUE sheets are split into their individual tracks. The other extensions still play through Crescendo with Direct mode turned off.

| Format                  | Extensions                                          | Type                  |
| ----------------------- | --------------------------------------------------- | --------------------- |
| MP3 / MPEG Audio        | `.mp3` `.mp1` `.mp2` `.mpa` `.m1a` `.m2a` `.mpeg`   | Lossy                 |
| AAC                     | `.aac` `.m4a` `.m4r` `.adts` `.latm` `.loas` `.xhe` | Lossy                 |
| ALAC (Apple Lossless)   | `.alac` `.m4a`                                      | Lossless              |
| FLAC                    | `.flac`                                             | Lossless              |
| Ogg Vorbis              | `.ogg` `.oga` `.ogx`                                | Lossy                 |
| Opus                    | `.opus`                                             | Lossy                 |
| Speex                   | `.spx`                                              | Lossy                 |
| WAV                     | `.wav`                                              | Lossless              |
| Wave64                  | `.w64`                                              | Lossless              |
| AIFF                    | `.aiff` `.aif`                                      | Lossless              |
| APE (Monkey's Audio)    | `.ape`                                              | Lossless              |
| WavPack                 | `.wv`                                               | Lossless, bit-perfect in Direct mode including **DXD 32-bit / 384 kHz** |
| TTA (True Audio)        | `.tta`                                              | Lossless              |
| TAK                     | `.tak`                                              | Lossless              |
| Shorten                 | `.shn`                                              | Lossless              |
| Musepack                | `.mpc`                                              | Lossy                 |
| DSD                     | `.dsf` `.dff`                                       | Lossless, DoP through DSD256 in Direct mode |
| **SACD ISO**            | `.iso`                                              | Lossless, stereo area only. Uncompressed DSD and DST-compressed DSD64 play as DoP in Direct mode |
| WMA                     | `.wma`                                              | Lossy †               |
| AC-3                    | `.ac3`                                              | Lossy                 |
| E-AC-3                  | `.eac3` `.ec3`                                      | Lossy                 |
| DTS                     | `.dts`                                              | Lossy                 |
| AMR / AMR-WB            | `.amr` `.awb`                                       | Lossy                 |
| CAF (Core Audio Format) | `.caf` `.caff`                                      | Container<sup>1</sup> |
| Matroska Audio          | `.mka`                                              | Container<sup>1</sup> |
| AU / NeXT               | `.au` `.snd`                                        | Lossless              |
| Sound Designer II       | `.sd2`                                              | Lossless              |

<sup>1</sup> Containers hold whichever codec was used, and WMA exists in both lossy and lossless variants. Geosmin reads the actual encoding from the file rather than guessing from the extension, so the Lossless badge on a track is always accurate.

**SACD ISO** import checks for the ScarletBook master TOC, so an ordinary `.iso` that is not an SACD is ignored. Only the 2-channel stereo area is imported; the 6-channel area is skipped. DST-compressed DSD is decoded to raw 1-bit DSD and sent to the DAC as DoP, so the DAC sees real DSD64 rather than PCM.

**CUE sheets** (`.cue`) are not a format of their own. A sheet is read and each of its tracks is imported separately, with start and end taken from the `INDEX` times, across one image file or several. The image files the sheet points at are hidden so they do not appear twice. CUE tracks play gaplessly in Direct mode, including across a side break from one file to the next.

**Not supported**: DRM-protected files (`.m4p`, `.aa`, `.aax`), audiobook containers (`.m4b`), tracker modules (`.mod`, `.it`, `.s3m`, `.xm`), RealAudio (`.ra`, `.ram`), and MIDI (`.mid`, `.midi`).

Starting 1.7, Petrichor no longer supports or imports the tracker-module formats
MOD, IT, S3M, and XM that were supported in 1.6.x.

### 🔒 Privacy & Data Access

- Geosmin is not sandboxed. Direct mode needs to hog a Core Audio device and, for a future native-DSD path, open USB. Upstream Petrichor is sandboxed; this fork is not.
- It has two permissions on macOS as follows;
  - **Read-write access**
    - To read and write into user-selected files and folders,
      write access is only used for exporting M3U playlist files.
  - **Network access**
    - To check for and install app updates.
    - Fetch artist images and bios from online sources (disabled by default)
    - Download track lyrics from the internet (disabled by default)
    - Stream Internet Radio stations (disabled by default)
    - Last.fm scrobbling (disabled by default)
      - When enabled, app may ask to store your Last.fm session information in macOS Keychain, if you choose to allow it, macOS will ask for your user account password to store the information in Keychain.
      - App **does not** store your Last.fm username or password, you still have to provide it on Last.fm website that opens in browser during configuration, once done, app only receives a session key to scrobble track playbacks with your account.
    - Reporting issues from within the app (user opt-in only)
      - Users can report a problem from within the app by going to Menu > Help > Report a Problem..., this opens a form where user is asked to fill out a few details, including detailed app diagnostics, along with app's log file.
      - This is optional feature and uses network only when user manually initiates this action and sends the information over the internet to app's backend server securely.
- It doesn't (and never will) have any analytics on how you use the app.
- It never changes your audio files or folder structure in any way.
- Your library data remains offline always.

## 💖 Sponsors

Thank you to all the sponsors for supporting Petrichor's development!

<p align="center">
  <img src=".github/assets/sponsors.svg" alt="Sponsors" />
</p>

## 📝 License

Geosmin is a fork of [Petrichor](https://github.com/kushalpandya/Petrichor) by Kushal Pandya. Both are under the [MIT License](LICENSE). The copyright notice in that file names Kushal Pandya (2025–2026) for Petrichor and superxor (2026) for the Geosmin changes. MIT requires that notice to stay with any copy or substantial portion of the software.

- GRDB.swift and Sparkle are licensed under MIT.
- The WavPack decoder is [libwavpack](https://github.com/dbry/WavPack) 5.9.0 (BSD-3-Clause), vendored under `DirectAudio/Sources/CWavPack`. The SACD ISO parser and the DST decoder (ISO/IEC 14496-3 Subpart 10) under `DirectAudio/Sources/CSACD` are MIT, written for Geosmin.
- The Crescendo playback engine and metadata reader come from [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) (proprietary, binary distribution), which dynamically links FFmpeg (LGPL-2.1-or-later) and statically embeds TagLib (MPL-1.1). Direct mode does not use CrescendoKit; it is the `DirectAudio` code in this repository and is covered by the same MIT license.

For complete third-party license information, see [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md).

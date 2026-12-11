# License & Acknowledgements

Geosmin is a fork of [Petrichor](https://github.com/kushalpandya/Petrichor) by Kushal Pandya. New code in this repository is licensed under the [PolyForm Noncommercial License 1.0.0](./LICENSE); portions derived from Petrichor remain under its original MIT license (Copyright (c) 2025–2026 Kushal Pandya; Copyright (c) 2026 superxor), reproduced in [THIRD_PARTY_LICENSES.md](./THIRD_PARTY_LICENSES.md).

The app also relies on open source software and third-party services. This document contains the required notices and license information for those components.

## At a Glance

| Component | License | Notes |
| --- | --- | --- |
| **Geosmin** (fork of Petrichor) | PolyForm Noncommercial 1.0.0; MIT for Petrichor-derived portions | App source, `DirectAudio`, and `CSACD` |
| **CrescendoKit** (Crescendo) | Proprietary | Normal-mode playback engine + metadata reader (binary xcframeworks) |
| &nbsp;&nbsp;↳ FFmpeg (via CFFmpeg) | LGPL-2.1-or-later | Dynamically linked through CrescendoKit |
| &nbsp;&nbsp;↳ TagLib | MPL-1.1 | Statically embedded in `Crescendo.xcframework` |
| **GRDB.swift** | MIT | SQLite database layer (SPM dependency) |
| **WavPack (`libwavpack`)** | BSD-3-Clause | Lossless WavPack PCM/DSD decoder vendored under `DirectAudio/Sources/CWavPack` |
| **Sluice** | MIT | Optional backend service powering Report a Problem |
| **Data sources** | CC0 / API terms | Optional online metadata, images, and lyrics |

---

## Core Dependencies

### CrescendoKit

Geosmin's normal-mode playback engine and scan-time metadata reader are provided by Crescendo, distributed via the CrescendoKit package as dynamically linked, embedded xcframeworks. Core Crescendo is proprietary software.

- **Source**: https://github.com/kushalpandya/CrescendoKit
- **License**: Proprietary (binary distribution; see the CrescendoKit EULA)
- **Copyright**: Copyright (c) Kushal Pandya

CrescendoKit ships two open source components on different terms. Neither extends to Geosmin's own source code, since Geosmin links both xcframeworks dynamically and compiles neither into its own binary.

#### FFmpeg (via CFFmpeg)

- **Source**: https://ffmpeg.org/
- **License**: LGPL-2.1-or-later
- **Copyright**: Copyright (c) The FFmpeg developers

Shipped as its own xcframework, built LGPL-only (no GPL or non-free components) and dynamically linked so it stays replaceable per LGPL section 6.

#### TagLib

- **Source**: https://taglib.org/
- **License**: MPL-1.1 (elected; TagLib is dual-licensed MPL-1.1 / LGPL-2.1)
- **Copyright**: Copyright (c) Scott Wheeler and contributors

Used to read audio file metadata at scan time. TagLib is linked **statically** into `Crescendo.xcframework`, making that a mixed-license artifact: the MPL's file-level copyleft covers TagLib's own unmodified sources (excluded from the Crescendo EULA) and not the proprietary Crescendo code beside them. `COPYING.MPL` and `TagLib-NOTICE.txt` ship inside the framework's `Resources/`, and each CrescendoKit release attaches the corresponding TagLib source archive.

### WavPack (`libwavpack` 5.9.0)

Used by `DirectAudio` (`DirectAudio/Sources/CWavPack`) to decode WavPack PCM (including 32-bit / 384 kHz DXD) and WavPack DSD bit-perfectly in Direct mode.

- **Source**: https://github.com/dbry/WavPack
- **License**: BSD-3-Clause
- **Copyright**: Copyright (c) 1998 - 2025 David Bryant

```
Copyright (c) 1998 - 2025 David Bryant
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

    * Redistributions of source code must retain the above copyright notice,
      this list of conditions and the following disclaimer.
    * Redistributions in binary form must reproduce the above copyright notice,
      this list of conditions and the following disclaimer in the
      documentation and/or other materials provided with the distribution.
    * Neither the name of the copyright holder nor the names of its
      contributors may be used to endorse or promote products derived from
      this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED. IN NO EVENT SHALL THE REGENTS OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

### GRDB.swift

- **Source**: https://github.com/groue/GRDB.swift
- **License**: MIT
- **Copyright**: Copyright (c) 2015-2025 Gwendal Roué

```
MIT License

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

---

## Integrations & Data Sources

### Integrations

- **Sluice** - https://github.com/kushalpandya/Sluice
  - Optional report-triage backend powering Report a Problem (MIT).
- **Last.fm** - https://www.last.fm/
  - Optional scrobbling and artist biography summaries.
- **LRCLIB** - https://lrclib.net/
  - Optional song lyrics lookup when lyrics are not available locally.

### Data sources

- **MusicBrainz** - https://musicbrainz.org/
  - Used to search for artist identifiers and Wikidata links ([CC0](https://creativecommons.org/publicdomain/zero/1.0/)).
- **Wikidata / Wikimedia Commons** - https://www.wikidata.org/
  - Used to resolve artist images from Wikidata entities ([CC0](https://creativecommons.org/publicdomain/zero/1.0/)).
- **TMDB (The Movie Database)** - https://www.themoviedb.org/
  - Used as a fallback source for artist images. This product uses the TMDB API but is not endorsed or certified by TMDB.

---

_Last Updated: December 2026_

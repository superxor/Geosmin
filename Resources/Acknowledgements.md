# License & Acknowledgements

Geosmin is licensed under the MIT License. It is a fork of [Petrichor](https://github.com/kushalpandya/Petrichor) by Kushal Pandya (Copyright 2025–2026) with changes by superxor (Copyright 2026), including `DirectAudio` and the SACD ISO / DST decoder (`CSACD`). The app also relies on open source software and third-party services; this document contains the required notices for those components.

[View this document on GitHub](https://github.com/superxor/Geosmin/blob/main/ACKNOWLEDGEMENTS.md)

---

## Core Dependencies

### CrescendoKit

Geosmin's normal-mode playback engine and scan-time metadata reader are provided by Crescendo, distributed as dynamically linked, embedded frameworks. Core Crescendo is proprietary software.

- [CrescendoKit](https://github.com/kushalpandya/CrescendoKit) - Proprietary (binary distribution)
- Copyright (c) Kushal Pandya

CrescendoKit ships two open source components. Neither extends to Geosmin's MIT-licensed source code, since Geosmin links both frameworks dynamically and compiles neither into its own binary.

- [FFmpeg](https://ffmpeg.org/) (via CFFmpeg) - LGPL-2.1-or-later, its own dynamically linked framework, built LGPL-only and replaceable per LGPL section 6
- [TagLib](https://taglib.org/) - MPL-1.1 (elected from dual MPL-1.1 / LGPL-2.1), used to read audio file metadata. Linked statically into `Crescendo.xcframework`, so that framework is a mixed-license artifact: the MPL's file-level copyleft covers TagLib's own unmodified sources, not the proprietary Crescendo code beside them. `COPYING.MPL` and `TagLib-NOTICE.txt` ship inside the framework.

### WavPack (`libwavpack` 5.9.0)

Used by `DirectAudio` to decode WavPack PCM (including 32-bit / 384 kHz DXD) and WavPack DSD in Direct mode.

- [WavPack](https://github.com/dbry/WavPack) - BSD-3-Clause
- Copyright (c) 1998 - 2025 David Bryant

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

- Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.
- Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.
- Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE REGENTS OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

### GRDB.swift

- [GRDB.swift](https://github.com/groue/GRDB.swift) - MIT
- Copyright (c) 2015-2025 Gwendal Roué

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

---

## Integrations & Data Sources

### Integrations

- [Sluice](https://github.com/kushalpandya/Sluice) - optional report-triage backend powering Report a Problem (MIT)
- [Last.fm](https://www.last.fm/) - optional scrobbling and artist biography summaries
- [LRCLIB](https://lrclib.net/) - optional song lyrics when not available locally

### Data sources

- [MusicBrainz](https://musicbrainz.org/) - artist identifiers and Wikidata links (CC0)
- [Wikidata / Wikimedia Commons](https://www.wikidata.org/) - artist images from Wikidata entities (CC0)
- [TMDB](https://www.themoviedb.org/) - fallback source for artist images. This product uses the TMDB API but is not endorsed or certified by TMDB.

---

_Last Updated: December 2026_

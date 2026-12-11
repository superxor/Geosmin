# Contributing to Geosmin

Thanks for your interest in improving Geosmin!

## Licensing of contributions

By submitting a contribution to this repository you agree that it is licensed
under the [PolyForm Noncommercial License 1.0.0](LICENSE), the license that
covers this repository. Contributions are **not** accepted under the MIT
license. Portions of the codebase derived from the upstream
[Petrichor](https://github.com/kushalpandya/Petrichor) project remain under
its original MIT license (see [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md));
if your contribution is derived from Petrichor code, keep the existing MIT
headers and notices intact.

## Ground rules

- Open an issue first for large features or changes to the audio path.
- Match the style and structure of the surrounding code.
- If a change touches `DirectAudio/` or the direct-output path, say
  explicitly whether it affects bit-perfect output, and test with a real DAC
  if you have one.
- Keep pull requests focused; one change per PR.
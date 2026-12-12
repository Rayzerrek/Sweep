# Third-party notices

Included third-party components retain their own licenses.

## Application

| Component | Files | License / source |
| --- | --- | --- |
| Devicon 2.18.0 (19-glyph subset) | `app/assets/devicon.ttf` | MIT — [Devicon](https://github.com/devicons/devicon) |
| libghostty-vt 1.0.1 | `vendor/libghostty/ghostty-vt.dll`, `vendor/include/ghostty/` | MIT — [Ghostty](https://github.com/ghostty-org/ghostty) |
| Microsoft Windows Console ConPTY 1.24.261001001 | `vendor/conpty/conpty.dll`, `OpenConsole.exe` | MIT — [Microsoft Terminal](https://github.com/microsoft/terminal) |
| Microsoft Terminal DirectWrite blending | `src/windows/renderer/sweep_shaders.hlsl`, `src/windows/renderer/sweep_shaders.generated.h` | MIT — [Atlas renderer helpers](https://github.com/microsoft/terminal/tree/main/src/renderer/atlas) |
| Lua 5.4.8 | `app/vendor/lua-5.4.8/src/` (core and auxiliary library linked statically) | MIT — [Lua 5.4.8 source archive](https://www.lua.org/ftp/lua-5.4.8.tar.gz) |

Copyright notices:

- Devicon: Copyright (c) 2015 konpa.
- Ghostty: Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors.
- ConPTY: Copyright (c) Microsoft Corporation. All rights reserved.
- DirectWrite blending: Copyright (c) Microsoft Corporation.
- Lua: Copyright (C) 1994-2025 Lua.org, PUC-Rio.

The Ghostty DLL and matched ConPTY DLL/host pair are redistributed unmodified.
See [vendor/conpty/README.md](vendor/conpty/README.md) and [vendor/conpty/LICENSE](vendor/conpty/LICENSE).

Lua's `src/` is copied unmodified from the upstream archive (SHA-256: `4f18ddae154e793e46eeab727c59ef1c0c0c2b744e7b94219710d76f530629ae`). The vendored source avoids inconsistent Zig 0.17.1 package hashes between Windows machines.

## MIT License

Applies to the components marked MIT above.

```text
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

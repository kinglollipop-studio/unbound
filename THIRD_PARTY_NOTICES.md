# Third-party software notices

This inventory covers the exact packages and source in this export and the ready-made Mac app built from it. The source checkout itself contains no OpenCode or Sparkle binary; deploy/macos/package-public-mac.py verifies and bundles OpenCode 2.7.0 and Sparkle 2.11.0 with their license files in the app. Connection and provider icons are openly licensed artwork from Simple Icons 16.42.0 (CC0 1.0) and LobeHub Icons 1.107.0 (MIT), recorded per icon in ConnectionMarks.txt and ConnectionIcons-Catalog.json; a few connections use monograms. Product names and logos are trademarks of their owners.

## Versioned notice check

<!-- notice: artifacts | 0.3.11 | resolved -->
[AGPL-3.0-only notice](packages/opencode-artifacts-plugin/LICENSE) and matching [manifest](packages/opencode-artifacts-plugin/package.json) are in the pinned archive.

<!-- notice: chrome | 0.1.0 | resolved -->
[AGPL-3.0-only notice](packages/opencode-chrome-plugin/LICENSE) and matching [manifest](packages/opencode-chrome-plugin/package.json) are in the pinned archive.

<!-- notice: coordinator | 0.1.3 | resolved -->
[AGPL-3.0-only notice](packages/opencode-coordinator-plugin/LICENSE) and matching [manifest](packages/opencode-coordinator-plugin/package.json) are in the pinned archive. This applies to the included first-party role-selector source. The earlier 0.1.2 artifact's MIT declaration is unchanged in that artifact.

<!-- notice: fallback | 0.2.18 | resolved -->
[MIT notice](packages/opencode-fallback-plugin/LICENSE) and matching [manifest](packages/opencode-fallback-plugin/package.json) are in the pinned archive.

<!-- notice: limits | 0.2.6 | resolved -->
[MIT notice](packages/opencode-limits-plugin/LICENSE) and matching [manifest](packages/opencode-limits-plugin/package.json) are in the pinned archive.

<!-- notice: nanolize | 0.1.0 | resolved -->
[Pinned source](https://github.com/NVlabs/nanolize/blob/b184db3dbd47c0a0b7ee6bf2fb9164c314239319/LICENSE). Original notices below; see the component inventory.

<!-- notice: onscreen | 0.2.31 | resolved -->
[MIT notice](packages/opencode-onscreen-plugin/LICENSE) and matching [manifest](packages/opencode-onscreen-plugin/package.json) are in the pinned archive.

<!-- notice: proactive | 0.7.13 | resolved -->
[MIT notice](packages/opencode-proactive-plugin/LICENSE) and matching [manifest](packages/opencode-proactive-plugin/package.json) are in the pinned archive.

<!-- notice: bloodshot | 0.1.0 | resolved -->
[AGPL-3.0-only notice](packages/opencode-bloodshot-plugin/LICENSE) and matching [manifest](packages/opencode-bloodshot-plugin/package.json) are in the pinned archive. Bloodshot and Blood themselves are downloaded from upstream by the plugin and keep their MIT licenses.

<!-- notice: openfilm | 0.1.0 | resolved -->
[AGPL-3.0-only notice](packages/opencode-openfilm-plugin/LICENSE) and matching [manifest](packages/opencode-openfilm-plugin/package.json) are in the pinned archive. OpenFilm itself is downloaded from npm by the plugin and keeps its MIT license.

<!-- notice: bloodmotion | 0.1.0 | resolved -->
[AGPL-3.0-only notice](packages/opencode-bloodmotion-plugin/LICENSE) and matching [manifest](packages/opencode-bloodmotion-plugin/package.json) are in the pinned archive. Bloodmotion itself is downloaded from its GitHub Release by the plugin and keeps its Apache-2.0 license and bundled third-party notices.

<!-- notice: help | 0.1.17 | resolved -->
[AGPL-3.0-only notice](packages/opencode-help-plugin/LICENSE) and matching [manifest](packages/opencode-help-plugin/package.json) are in the pinned archive.

<!-- notice: livekit-webrtc | 150.7871.10 | resolved -->
The prebuilt LiveKitWebRTC xcframework is pinned by `apple/UnboundApp/Package.resolved` to `150.7871.10` (revision `0aeab84526aa1ab982ecf67378a3b4ef967b8fbe`). Its complete notice set is shipped with the app and this source at [`apple/UnboundApp/Resources/LiveKitWebRTC-THIRD_PARTY_NOTICES.txt`](apple/UnboundApp/Resources/LiveKitWebRTC-THIRD_PARTY_NOTICES.txt) (also copied into the app bundle as a resource). It reproduces the package MIT license, WebRTC LICENSE, PATENTS, AUTHORS and NOTICE, and the licenses of the linked third-party libraries; the legacy `LiveKitWebRTC-LICENSE.txt` resource remains alongside it.

<!-- notice: tldts | 7.6.10 | resolved -->
[MIT notice](packages/opencode-secret-plugin/package-lock.json) for the `tldts` and `tldts-core` packages bundled by the optional Secret plugin installer. The license text is reproduced below.

<!-- notice: xterm | 6.0.0 | resolved -->
[Pinned source](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/LICENSE). Original notices below; see the component inventory.

<!-- notice: xterm-addon-fit | 0.11.0 | resolved -->
[Pinned source](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/addons/addon-fit/LICENSE). Original notices below; see the component inventory.

## Source export inventory

| Component | Exact version | Declared license or source term | Notice status | Source |
| --- | --- | --- | --- | --- |
| `artifacts` | `0.3.11` | AGPL-3.0-only | **resolved** | `packages/opencode-artifacts-plugin/LICENSE` |
| `chrome` | `0.1.0` | AGPL-3.0-only | **resolved** | `packages/opencode-chrome-plugin/LICENSE` |
| `coordinator` | `0.1.3` | AGPL-3.0-only | **resolved** | `packages/opencode-coordinator-plugin/LICENSE` |
| `fallback` | `0.2.18` | MIT | **resolved** | `packages/opencode-fallback-plugin/LICENSE` |
| `limits` | `0.2.6` | MIT | **resolved** | `packages/opencode-limits-plugin/LICENSE` |
| `nanolize` | `0.1.0` | Apache-2.0 | **resolved** | [Pinned upstream](https://github.com/NVlabs/nanolize/blob/b184db3dbd47c0a0b7ee6bf2fb9164c314239319/LICENSE) |
| `onscreen` | `0.2.31` | MIT | **resolved** | `packages/opencode-onscreen-plugin/LICENSE` |
| `proactive` | `0.7.13` | MIT | **resolved** | `packages/opencode-proactive-plugin/LICENSE` |
| `bloodshot` | `0.1.0` | AGPL-3.0-only | **resolved** | `packages/opencode-bloodshot-plugin/LICENSE` |
| `openfilm` | `0.1.0` | AGPL-3.0-only | **resolved** | `packages/opencode-openfilm-plugin/LICENSE` |
| `bloodmotion` | `0.1.0` | AGPL-3.0-only | **resolved** | `packages/opencode-bloodmotion-plugin/LICENSE` |
| `help` | `0.1.17` | AGPL-3.0-only | **resolved** | `packages/opencode-help-plugin/LICENSE` |
| `livekit-webrtc` | `150.7871.10` | MIT (package) plus WebRTC BSD-3-Clause and linked third-party notices | **resolved** | `apple/UnboundApp/Resources/LiveKitWebRTC-THIRD_PARTY_NOTICES.txt` |
| `tldts` | `7.6.10` | MIT | **resolved** | [npm package](https://www.npmjs.com/package/tldts/v/7.6.10) |
| `xterm` | `6.0.0` | MIT | **resolved** | [Pinned upstream](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/LICENSE) |
| `xterm-addon-fit` | `0.11.0` | MIT | **resolved** | [Pinned upstream](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/addons/addon-fit/LICENSE) |
| `opencode` (ready-made Mac app helper) | `2.7.0` | MIT | **resolved** | [OpenCode v2.7.0 LICENSE](https://github.com/anomalyco/opencode/blob/v2.7.0/LICENSE), bundled as `Contents/Resources/OpenCode-LICENSE.txt` |
| `sparkle` (ready-made Mac app updates) | `2.11.0` | MIT with external licenses in LICENSE | **resolved** | [Sparkle 2.11.0 LICENSE](https://github.com/sparkle-project/Sparkle/blob/2.11.0/LICENSE), bundled as `Contents/Resources/Sparkle-LICENSE.txt` |

All eleven included archives are checked against their exact source. Connection and provider icons are openly licensed artwork from Simple Icons 16.42.0 (CC0 1.0) and LobeHub Icons 1.107.0 (MIT); per-icon sources and notes are in the ConnectionMarks.txt and ConnectionIcons-Catalog.json files under apple/OpenCodeKit/Sources/OpenCodeKit/Resources/, and a few connections use monograms where no licensed icon exists. Only the role-selector modules built into Coordinator are included. The app icon, watch icon and painted scenes are Unbound's own artwork; the scene images are generated by `scripts/paint_scenes.py`.

NanoLize's archived `LICENSE` matches the original at [`b184db3dbd47c0a0b7ee6bf2fb9164c314239319`](https://github.com/NVlabs/nanolize/blob/b184db3dbd47c0a0b7ee6bf2fb9164c314239319/LICENSE). No root `NOTICE` was present at the upstream pin; no `NOTICE` was bundled with the included skill files. Its Apache-2.0 notice applies to the identified upstream files; preserve it and the package's vendored-file manifest. This finding does not cover unrelated optional dependencies or outputs.

The two vendored terminal notices match upstream at [`f447274f430fd22513f6adbf9862d19524471c04`](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/LICENSE), the source commit declared by both npm releases.

The test-only [iPhone Duo hinge helper](.github/scripts/duo_hinge.m) adapts part of the MIT-licensed [duoctl helper](https://github.com/skarol/duoctl/blob/c6ff3e961a9858fb061907448e702d7d1617dc4a/skills/duoctl/scripts/duoctl-helper.m). Its [original license and copyright notice](.github/scripts/duo_hinge.LICENSE) are kept alongside it. It is not built into the app.

## Not supplied as part of this source export

The prebuilt LiveKitWebRTC framework is fetched as a pinned Swift package dependency and its complete third-party notice set is bundled into the app. WebRTC's `generate_licenses.py` mapping and the pinned build configuration were used to identify the linked libraries; the full texts and provenance are in the bundled `LiveKitWebRTC-THIRD_PARTY_NOTICES.txt`. The source export does not contain the OpenCode `2.7.0` helper or Sparkle `2.11.0` binaries; `deploy/macos/package-public-mac.py` verifies and bundles them with their official license files (`OpenCode-LICENSE.txt` and `Sparkle-LICENSE.txt`) in the ready-made Mac app, and their primary license texts are reproduced below. Verify the notices associated with the exact binaries and their dependencies separately if you distribute a different build.

## Original texts

Each block preserves the official file text. The SHA-256 records the original bytes, before Markdown framing.

### tldts 7.6.10 — LICENSE
<a id="notice-tldts"></a>

[MIT](https://www.npmjs.com/package/tldts/v/7.6.10) · `c64182d48160db948b6aa97a984f1a32974ce4d2053900361264cd33853796cb`

```text
Copyright (c) 2017 Thomas Parisot, 2018 Rémi Berson

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and
associated documentation files (the "Software"), to deal in the Software without restriction,
including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
 WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

### xterm.js 6.0.0 — LICENSE
<a id="notice-xterm"></a>

[MIT](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/LICENSE) · `b569f629d00f2626a8100df2a1798210535621e42164dfd426a6fe5aac7b0ccd`

```text
Copyright (c) 2017-2019, The xterm.js authors (https://github.com/xtermjs/xterm.js)
Copyright (c) 2014-2016, SourceLair Private Company (https://www.sourcelair.com)
Copyright (c) 2012-2013, Christopher Jeffrey (https://github.com/chjj/)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

### xterm.js fit add-on 0.11.0 — LICENSE
<a id="notice-xterm-addon-fit"></a>

[MIT](https://github.com/xtermjs/xterm.js/blob/f447274f430fd22513f6adbf9862d19524471c04/addons/addon-fit/LICENSE) · `e256f01188af527e4d06d21d06fbf785ae9c50d4b328bf03cbe0ba7f0aa4228f`

```text
Copyright (c) 2019, The xterm.js authors (https://github.com/xtermjs/xterm.js)

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```

### NanoLize — LICENSE
<a id="notice-nanolize"></a>

[Apache-2.0](https://github.com/NVlabs/nanolize/blob/b184db3dbd47c0a0b7ee6bf2fb9164c314239319/LICENSE) · `4f321b887d0350e672e06c8a8bc85cff17ee2d1f3c360617079041ceee324c81`

```text
Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.


                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

### OpenCode v2.7.0 — LICENSE
<a id="notice-opencode"></a>

[MIT](https://github.com/anomalyco/opencode/blob/v2.7.0/LICENSE) · `625f0f619133f89bbbb2abe37369613dfa1885eba1e50d02170deb62bb42cb6b`

```text
MIT License

Copyright (c) 2025 opencode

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

### Sparkle 2.11.0 — LICENSE and acknowledgments
<a id="notice-sparkle"></a>

[Multiple terms; see original text](https://github.com/sparkle-project/Sparkle/blob/2.11.0/LICENSE) · `389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe`

```text
Copyright (c) 2006-2013 Andy Matuschak.
Copyright (c) 2009-2013 Elgato Systems GmbH.
Copyright (c) 2011-2014 Kornel Lesiński.
Copyright (c) 2015-2017 Mayur Pawashe.
Copyright (c) 2014 C.W. Betts.
Copyright (c) 2014 Petroules Corporation.
Copyright (c) 2014 Big Nerd Ranch.
All rights reserved.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

=================
EXTERNAL LICENSES
=================

bspatch.c and bsdiff.c, from bsdiff 4.3 <http://www.daemonology.net/bsdiff/>:

Copyright 2003-2005 Colin Percival
All rights reserved

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions 
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.

--

sais.c and sais.h, from sais-lite (2010/08/07) <https://sites.google.com/site/yuta256/sais>:

The sais-lite copyright is as follows:

Copyright (c) 2008-2010 Yuta Mori All Rights Reserved.

Permission is hereby granted, free of charge, to any person
obtaining a copy of this software and associated documentation
files (the "Software"), to deal in the Software without
restriction, including without limitation the rights to use,
copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the
Software is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES
OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT
HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR
OTHER DEALINGS IN THE SOFTWARE.

--

Portable C implementation of Ed25519, from https://github.com/orlp/ed25519

Copyright (c) 2015 Orson Peters <orsonpeters@gmail.com>

This software is provided 'as-is', without any express or implied warranty. In no event will the
authors be held liable for any damages arising from the use of this software.

Permission is granted to anyone to use this software for any purpose, including commercial
applications, and to alter it and redistribute it freely, subject to the following restrictions:

1. The origin of this software must not be misrepresented; you must not claim that you wrote the
   original software. If you use this software in a product, an acknowledgment in the product
   documentation would be appreciated but is not required.

2. Altered source versions must be plainly marked as such, and must not be misrepresented as
   being the original software.

3. This notice may not be removed or altered from any source distribution.

--

SUSignatureVerifier.m:

Copyright (c) 2011 Mark Hamlin.

All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted providing that the following conditions
are met:
1. Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE AUTHOR ``AS IS'' AND ANY EXPRESS OR
IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE
ARE DISCLAIMED.  IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR ANY
DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS
OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION)
HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT,
STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING
IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
POSSIBILITY OF SUCH DAMAGE.
```

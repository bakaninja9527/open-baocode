# OMP runtime notices and source

Open-BaoCode starts a separate, replaceable Bun process. The parent application is covered by its own GPL-3.0-only license. The runtime and its dependencies retain their upstream copyrights, licenses and warranty disclaimers. No extra restrictions apply to modifying these components or reverse engineering them to debug those modifications.

- Oh My Pi 19.6.1 is licensed under MIT. See `../node_modules/@oh-my-pi/pi-coding-agent/LICENSE` and its `THIRD-PARTY-NOTICES.txt`. The native library and its notices are in `../node_modules/@oh-my-pi/pi-natives` and the adjacent platform package.
- [Bun 1.4.5](https://github.com/oven-sh/bun/tree/bun-v1.4.5) is MIT licensed. See `Bun-MIT.txt` and the upstream `BUN-LICENSE.md` for its components. Bun links JavaScriptCore and parts of WebKit under the GNU Library GPL v2, and TinyCC under the GNU Lesser GPL v2.1. See the accompanying library notices and full license texts.
- Each installed npm package keeps its shipped notices. The two Puppeteer packages use the included `PUPPETEER-LICENSE`. The installed `inventory.json` lists exact versions, registry tarballs and integrity hashes. The SDK includes MPL-2.0 components. Source for both the bundled and resolved axe-core versions and the native addon's uluru crate is included with the runtime source.

## Corresponding source and relinking

Obtain `Open-BaoCode-OMP-19.6.1-Bun-1.4.5-sources.tar` alongside the installer, at the same download location and without charge. Keep this file, the application source, notices and checksums together when redistributing. No source archive is needed to run the app.

The runtime archive contains the Bun and Oh My Pi sources, the pinned WebKit build sources including JavaScriptCore, TinyCC, MPL sources, npm lock and scripts. `sources.json` records references and SHA-256 hashes. Extract it into a new directory. With Bun's [build prerequisites](https://bun.com/docs/project/contributing) installed, use the following in a POSIX shell. On Windows use the corresponding native developer tools and set the same paths.

```sh
mkdir bun
tar -xzf bun.tar.gz -C bun --strip-components=1
tar -xzf WebKit.tar.gz
cd bun
mkdir -p vendor
mv ../WebKit vendor/WebKit
bun install --frozen-lockfile
bun run build:local
```

Make any desired WebKit edits in `vendor/WebKit` before the build. This builds JavaScriptCore and links it into Bun. To change TinyCC, extract `tinycc.tar.gz` into a separate directory with its outer directory stripped, apply `patches/tinycc/tcc.h.patch` from the Bun tree with `patch -p0` there, then edit and build using `bun scripts/build.ts --profile=debug-local --build-dir=build/debug-local --local-deps=tinycc=/absolute/path/to/tinycc`. The toolchain may fetch other build prerequisites. See also Bun's own build scripts and `BUN-LICENSE.md`.

To try a relinked Bun, place it at `omp/bin/bun` or `omp/bin/bun.exe` in a private copy before signing and packaging. Re-sign a changed macOS app. Alternatively, choose an external OMP installation that uses your Bun in Settings → Engines. The desktop uses its own adapter in `assets/omp` supplied in the application source.

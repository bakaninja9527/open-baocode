# Open-BaoCode release procedure

Use Checks on every PR. Run Community desktop manually against a branch to build test artifacts without publishing. The workflow builds SSH helpers first, then Windows x64 and ARM64 installers using Inno Setup, ad hoc signed macOS arm64 and x64 packages using create-dmg, and Linux x64 and ARM64 Debian packages and tarballs. Linux needs GTK3, X11, clang, CMake and Ninja. The workflow specifies the exact packages. Test builds use no signing credentials.

The `macos_image` input selects the macOS generation for manual builds. For a desktop test during Apple silicon runner capacity shortages, select `desktop_preview` when starting the workflow manually. It builds both macOS architectures on an Intel runner and tests Windows and Linux installations. The `desktop-preview` artifact contains the Linux and Windows SSH helpers only. This option cannot publish. Leave it off for the complete seven-helper validation. All tag builds require the complete set.

Use `test_pair` on a checked PR revision for just Windows x64 and macOS arm64. The workflow reuses PR checks and stages a `desktop-pair` artifact. A manual run cannot publish. Combining it with `desktop_preview` builds Apple silicon on Intel. In that case run the clean-profile test on an Apple silicon Mac after mounting the image.

Desktop packaging requires Python 3.10 or newer, Node 22.18 or newer and npm 10 or newer on the build host. The platform build scripts run `tool/omp/runtime.py` to install integrity-pinned registry packages with lifecycle scripts and bin links disabled. The signed upstream Bun binary is preserved. SDK files, native components, licenses and a per-package inventory live in `omp` beside the installed executable or in the Mac app's `Contents/Resources`. End users need no package manager. Source-only development builds can still discover a local CLI.

Use `python3 -B tool/omp/smoke.py darwin-arm64 "$app/Contents/Resources" "$app/Contents/Frameworks/App.framework/Resources/flutter_assets"` on an installed Mac build. On Windows use `python -B tool/omp/smoke.py win32-x64 "$dest" "$dest/data/flutter_assets"`. This uses only the installed bridge and runtime, a new home, a restricted search path, a local test server and synthetic model grants.

Run `python3 -B tool/omp/sources.py dist` on a Linux or Mac host when assembling the distribution. It checks the pinned Bun, WebKit and TinyCC revisions and builds the [runtime source and relinking kit](../tool/omp/licenses/README.md). Supply it alongside every binary with the application source, notices and SHA-256 file. Recheck component licenses, binary architectures, source pins, CLI and SDK compatibility when upgrading.

## Review a build before publishing

1. Run Community desktop on the reviewed main commit with both preview options off. Wait for the whole run to pass. A normal build creates no tag or release.
2. Download the original `verified-assets` ZIP from the Actions artifact API and verify its SHA-256 digest against GitHub. Check its contents, the source kit and every file in `SHA256SUMS`. Keep profiles, logs and test builds out of the upload.
3. Run Prepare reviewed release on the same main commit with the run ID, ZIP digest and version tag matching pubspec.yaml. This creates a public tag and a draft release using those exact files. It does not rebuild. Review the draft attachment digests and release notes before publishing.

For automatic publishing, an explicit push of a new version tag runs the complete build and publishes once it passes. Use only one release path per version. Never reuse a tag. The bundled server manifest pins helper URLs to the version tag and verifies hashes. Untagged builds need locally built helpers for SSH until that tag exists.

PR checks and desktop builds scan the Git snapshot with Gitleaks 8.30.1 and inspect installed applications for credentials and profile data. To repeat the source check locally, run `python3 -IB tool/release_privacy.py --git /path/to/gitleaks`. Review any new finding locally. Keep scan reports out of issues, CI output and artifacts. Existing exceptions apply to exact files, including public localhost TLS fixtures and debug data in locked npm packages.

Community builds do not install automatic updates. Leave OPEN_BAOCODE_UPDATE_PUBLIC_KEY unset. GitHub Releases is the manual update channel. Usage is recorded locally. Diagnostic upload requires a configured endpoint.

The Windows installer includes the optional [offline shell](../vendor/windows-bash/README.md), its matching source and licenses. It is unpacked only when selected. Git Bash is also supported. On Linux the package includes the same license inventory as the other desktop targets. For reproducible packaging see [the release workflow](../.github/workflows/release.yml).

Mobile apps are not built in this repository. A compatible client can [pair directly](mobile-link.md). macOS supports pairing and chat. Screen sharing and remote input are available on Windows and Linux only. The [component notices](../NOTICE.md) list the excluded Apple implementations.

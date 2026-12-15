# Open-BaoCode release procedure

Use Checks on every PR. Run Community desktop manually after merging to build test artifacts without publishing. The workflow builds SSH helpers first, then Windows x64 and ARM64 installers using Inno Setup, ad hoc signed macOS arm64 and x64 packages using create-dmg, and Linux x64 and ARM64 Debian packages and tarballs. Linux needs GTK3, X11, clang, CMake and Ninja. The workflow specifies the exact packages. No R2 credentials, Apple account or Windows signing keys are required.

For a desktop test during Apple silicon runner capacity shortages, select `desktop_preview` when starting the workflow manually. It builds both macOS architectures on an Intel runner and tests Windows and Linux installations. The `desktop-preview` artifact contains the Linux and Windows SSH helpers only. This option cannot publish. Leave it off for the complete seven-helper validation. All tag builds require the complete set.

To release, match the marketing version in pubspec.yaml to a new tag such as v2.0.14. Only push the tag from a reviewed commit after verifying the build and authorizing publication. Tag pushes publish installers, source, legal notices, browser extension, SHA256SUMS and the SSH helpers with servers.json using the repository token. Allow Actions to create releases. Do not reuse tags. The bundled server manifest pins helper URLs to the version tag and verifies hashes. Untagged builds need locally built helpers for SSH until that tag exists.

Community builds do not install automatic updates. Leave OPEN_BAOCODE_UPDATE_PUBLIC_KEY unset. GitHub Releases is the manual update channel. The previous signing key is not trusted. Automatic usage reporting and diagnostic submission are disabled by default.

The mobile project is separate and unavailable in this repository. Existing phone connectivity can still use upstream relays and push infrastructure when enabled. Optional Windows virtual display drivers and BaoCode Bash require separately maintained release assets. Use Git Bash when the latter is unavailable. Historical site and channel deployment tools are not part of the release process.

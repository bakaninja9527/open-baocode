# Open-BaoCode Bash

Source for the optional Windows shell, version 0.3.0. Extract source.tar.gz and run `cargo build --locked --release -p bash-exe --target x86_64-pc-windows-msvc` in its directory. Use `aarch64-pc-windows-msvc` for ARM64.

Derived from BaoCode Bash at b649c538a09ca54da11ea3e646852b8089d54314. Modified on 2026-12-16 to change project metadata, CLI identification and build instructions. The archive contains source, build files and license notices. No compiled shell is checked in. This separate program is distributed under GPL-3.0-or-later. Its component notices remain in the archive.

This is a fork of the shell from [oh-my-pi](https://github.com/can1357/oh-my-pi)
(`crates/pi-shell` and the crates it needs), taken at commit
`84f5adc3bbfc0c2a7caecbad78b1b6eedf0a2939` (see `UPSTREAM_COMMIT`) and
maintained separately since; the separate `bash-exe` wrapper was added in that fork. Thanks to Can Bölük, Stencil
Labs and the oh-my-pi contributors.

oh-my-pi is MIT-licensed and the crates keep their notices (`LICENSE-MIT`,
each crate's `LICENSE`/`NOTICE`, and `crates/pi-builtins/LICENSE` for the
ported utilities: uutils coreutils, ripgrep, jaq and others). Parts of the
bash engine follow GNU bash's own sources closely, and GNU bash is GPL; to be
on the safe side the shell component as a whole, and the `bash.exe` built from
it, are distributed under the GNU General Public License v3.0 or later
(`LICENSE`).

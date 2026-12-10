# iTerm2 Agent Guide

> Essential guide for AI agents working on iTerm2.

## Critical Rules

**Read `CLAUDE.md` first** - it contains mandatory coding practices. Key rules:

1. **Never** write >1 line of JavaScript/HTML/CSS inline - use external files with `iTermBrowserTemplateLoader.swift`
2. Use `it_fatalError` and `it_assert` (not standard `fatalError`/`assert`) for proper crash logs
3. **Never** create dependency cycles - use delegates/closures instead
4. `git add` new files immediately after creation

## Architecture

**iTerm2** uses hybrid Objective-C/Swift: core system in Objective-C, modern features in Swift.

**Application Flow:** App → Window/Tab → Session → Terminal Emulation → Rendering

### Key Components

- **Application:** `iTermController` - Main coordinator
- **Window/Tab:** `PseudoTerminal`, `PTYTab` - Window and tab management
- **Session:** `PTYSession` - Session lifecycle, I/O, state
- **Terminal Emulation:** `VT100Parser`, `VT100Terminal`, `VT100ScreenMutableState`, `VT100Screen`, `VT100Grid`
- **Rendering:** `PTYTextView` - Metal-accelerated rendering

## Directory Structure

```
iTerm2/
├── sources/               # Main application code
├── ModernTests/           # Unit tests (XCTest, Swift and ObjC)
├── proto/api.proto        # Protocol Buffer API
├── tools/                 # Build scripts
├── submodules/            # Vendored third-party sources (plain files, NOT git submodules; see "Offline build")
├── ThirdParty/SwiftPM/    # Vendored Swift packages (Yams, swift-argument-parser)
├── WebExtensionsFramework/  # Swift SPM framework (see WebExtensionsFramework/CLAUDE.md)
├── iTerm2.sdef            # AppleScript API
├── CLAUDE.md              # Code best practices
└── iTerm2.xcodeproj/      # Xcode project
```

## Common Development Tasks

### Modifying Terminal Emulation
- Escape sequences flow: `VT100Parser`/`VT100Terminal` → `VT100ScreenMutableState`/`VT100Screen` → `VT100Grid`
- Look at `VT100ScreenTest.m` for examples
- Test changes thoroughly

### Extending APIs
- **WebSocket API:** Edit `proto/api.proto`, run `tools/build_proto.sh`
- **AppleScript:** Edit `iTerm2.sdef`, implement in `*+Scripting.{h,m}` files

## Code Patterns

### Avoiding Dependency Cycles
```swift
// ❌ Bad: Strong reference cycle
class Parent { var child: Child? }
class Child { var parent: Parent? }

// ✅ Good: Use weak reference
class Child { weak var parent: Parent? }
```

### Using External Templates
```objc
// ✅ Good
NSString *html = [iTermBrowserTemplateLoader loadTemplateNamed:@"chat"];

// ❌ Bad: Inline HTML
NSString *html = @"<html><body>...</body></html>";
```

### Error Handling
```swift
// ✅ Good
it_fatalError("Unexpected state")
it_assert(value != nil, "Value required")

// ❌ Bad: Won't create crash logs
fatalError("Unexpected state")
assert(value != nil)
```

## Finding Your Way

**Language choice:**
- Use Objective-C when modifying existing Objective-C code
- Use Swift for new features
- Use `@objc` attributes for Swift/Objective-C interop
- The Swift bridging header is `sources/iTerm2SharedARC-Bridging-Header.h` - check here for available Objective-C types and constants in Swift

**Where code lives:**
- Session logic → `PTYSession.{h,m}`
- Terminal emulation → `VT100Parser`, `VT100Terminal`, `VT100ScreenMutableState`
- UI rendering → `PTYTextView.{h,m}`
- Tests → `ModernTests/`

## Offline / restricted-network build (macOS arm64, v3.7.9)

This checkout is prepared to build in an environment with no access to GitHub, no git history or tags,
and where binaries cannot be downloaded. Read this before touching dependencies or the build.

### State of the tree

- **There are no git submodules.** `.gitmodules` is deleted and no gitlinks remain. Do not run
  `git submodule ...`, do not re-add a submodule, and do not rely on `.git` metadata (history and tags may be
  stripped). Dependency sources live in `submodules/<name>/` as plain files at pinned commits.
- **`submodules/VENDORED_SOURCES.txt` is the source of truth** for each dependency's upstream URL, commit
  and version (libgit2 1.9.7, libssh2 1.11.2_DEV, ...; OpenSSL and libsixel are installed from Homebrew). Use it when
  mapping a directory to a CVE or when updating a dependency. Keep it in sync if you change a vendored tree.
- **Vendored sources are trimmed** to what the macOS arm64 build uses: tests, examples, docs, CI files,
  other-platform and iOS variants, sample keys, fuzz sources and bundled deps unused on macOS were removed
  (for example libgit2 `deps/{pcre2,zlib,chromium-zlib,winhttp}`, `src/cli`, `src/util/win32`).
  If a build fails on a missing file, restore that file from the upstream commit in `VENDORED_SOURCES.txt`
  rather than assuming the tree is complete.
- **libgit2 is patched** (macOS-only, no Windows code): every preprocessor branch that is only live when
  `GIT_WIN32` is defined was removed (the result preprocesses identically to the original on a non-Windows
  build); `strcpy` in `blame_git.c` and `merge_driver.c` became bounded `memcpy`; the unused `git__hexdump`
  and the OpenBSD-only `access()` branch in `unix/realpath.c` were removed. Re-apply these if libgit2 is
  ever re-vendored.
- **OpenSSL and libsixel are not in the tree.** They come from Homebrew (`brew install openssl@3 libsixel`).
  `make fatopenssl` and `make fatlibsixel` copy the headers and static libraries out of the brew prefix into
  `build/openssl-brew` (used by libssh2 and NMSSH) and `ThirdParty/libsixel`. The Makefile checks the
  version (OpenSSL major 3, libsixel 1.8.x) and stops with a message otherwise. Only the native arm64
  architecture is supported (`UNIVERSAL=1` is rejected). Do not use the unversioned `openssl` formula.
  `deps.sb` allows reading `Cellar/openssl@3` and `Cellar/libsixel`. Brew bottles are built for the macOS
  version of the machine that produced them, so the linker may warn that `libcrypto.a`/`libsixel.a` were
  built for a newer macOS than the 13.0 deployment target; this is only a warning.
- **Dropped submodules** (no build step uses them): BTree, fmdb, MultiCursor, powerline-extra-symbols,
  iterm2-companion-relay. Their needed output is already committed under `ThirdParty/`.
- **No prebuilt binaries are committed.** The universal `.framework`/`.a`/`.dylib` build products under
  `ThirdParty/`, the BetterFontPicker/ColorPicker/SearchableComboListView frameworks, `it2cli/bin/it2`,
  `cc-status/bin/cc-status` and `pwmplugin/binaries/*` were removed and must be rebuilt from source.
  Directories the Makefile copies into keep a `.gitkeep`. Do not commit binaries back.
- **Swift packages are local.** Yams 6.2.2 and swift-argument-parser 1.8.2 are in `ThirdParty/SwiftPM/` and
  referenced as local packages from `iTerm2.xcodeproj` and `it2cli/Package.swift` (no remote pins, no
  `Package.resolved`). The swift-argument-parser manifest is trimmed to the library only.
  `Companion/CompanionCore` (and its vendored noise-c in `Sources/CNoise/vendor`) and `WebExtensionsFramework`
  were already local.
- **Rust:** `submodules/railroad_dsl/Cargo.lock` was added (upstream has none) so crate versions are pinned.
  Crates still come from crates.io through the company proxy.
- `version.txt` is `3.7.9` (upstream keeps `3.7.%(extra)s` and the release script rewrites it temporarily).

### Build order

Prerequisites on the build Mac: the Xcode in `last-xcode-version` (27.0, 27A266a) and its Metal Toolchain
(`xcodebuild -downloadComponent MetalToolchain`), plus brew `cmake pkg-config automake perl gettext openssl@3 libsixel`, rustup
(with `aarch64-apple-darwin`) and `cbindgen`. `sf-symbols` is needed by `make sfsymbolenum`.

1. `make paranoid-deps` — builds everything in `deps` (libsixel and OpenSSL copied from brew, CoreParse, NMSSH/libssh2, the
   in-repo framework projects, libgit2, Sparkle, railroad_dsl, SFSymbolEnum, pwmplugin adapters) inside
   `sandbox-exec -f deps.sb`, then writes `last-xcode-version`. Use `make deps` if the sandbox is a problem.
2. `make it2cli` and `make cc-status` — these are **not** part of `deps` and must be run separately.
3. `make release` (copies `plists/release-iTerm2.plist`, then builds Deployment). Native arch only unless
   `UNIVERSAL=1`; unsigned unless `SIGNED=1`.

Notes: the iTerm2SharedARC target fails the build if `xcodebuild -version` differs from
`last-xcode-version`. `make clean` and `make cleandeps` call `git` inside submodule directories and will
fail now; do not use them.

### Verification status (do not assume more than this)

- Verified on Linux only: libssh2 and libgit2 configure and compile (libgit2 with the patches above);
  the Makefile's `fatopenssl`/`fatlibsixel` recipes against extracted Homebrew bottles (version checks and
  file layout); the bottle's `libsixel.a` is self-contained for `sixel_decode_raw`; railroad_dsl
  `cargo build --release --locked`.
- **Not verified (needs macOS/Xcode):** the libssh2 and NMSSH build against the brew OpenSSL, linking the brew
  `libsixel.a`, the Xcode-project dependencies (CoreParse, Highlightr, SwiftyMarkdown,
  Sparkle, NMSSH, SFSymbolEnum) after trimming; the `iTerm2.xcodeproj` change that turned the two remote
  Swift packages into local ones; the full build. Expect to restore a missing file or two on first build.
- `iTerm2.xcodeproj` still contains a remote `XCRemoteSwiftPackageReference` for
  `gnachman/SwiftyMarkdown` (branch master) that is not in the project's `packageReferences` and looks like a
  leftover. If Xcode tries to fetch it, delete that reference and its product dependency or point it at
  `submodules/SwiftyMarkdown`.

### Security-scan annotations

- `tools/updateVersion.py` no longer uses `shell=True` and falls back to `git.unknown` when git fails.
- `sources/Tasks/iTermFileDescriptorServerShared.c` uses a bounded `strlcpy` for the socket path.
- `execvp(...)` in `iTermPosixTTYReplacements.c`, `legacy_server.c`, `shell_launcher.c` and the `access()`
  check in `iTermPosixTTYReplacements.c` carry `// nosemgrep` with a reason: argv is passed as a vector with
  no shell, and the PATH-candidate check crosses no privilege boundary and cannot be replaced by trying each
  candidate with `posix_spawn` under `POSIX_SPAWN_SETEXEC`. Do not "fix" these by removing the check.
- libgit2 (macOS-only, patched): the Windows `#ifdef` branches, `strcpy` in `blame_git.c`/`merge_driver.c`,
  the unused `git__hexdump` and the OpenBSD `access()` branch in `unix/realpath.c` are gone (see "libgit2 is
  patched" above). With the GitLab semgrep C rules the whole tree has 0 ERROR findings; the remaining
  WARNINGs are `getenv` (app code, libgit2, libssh2) and `realpath` (libgit2), which were left alone.
- OpenSSL and libsixel are not in the tree, so scanners no longer see them. Their CVE status is decided by the
  Homebrew version the proxy lets through.
- Keep scan-noise out of vendored trees: do not re-add tests, sample keys or PoC files.

### Left as-is on purpose

`Resources/utilities/utilities.tgz` (text scripts only, generated by `tools/copy_shell_integration.sh`) and
the app's own tests, `Companion/` iOS app and docs were not removed; pruning them needs Xcode-project edits
that could not be verified. The nested `bash-preexec` submodule of iTerm2-shell-integration is not vendored;
it is only needed to regenerate shell-integration scripts, whose outputs are committed.

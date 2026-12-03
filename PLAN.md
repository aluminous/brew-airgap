# brew-airgap — plan

A thin helper around stock Homebrew: on a connected Mac, turn a `Brewfile` into
a directory you can carry to an airgapped Mac and install from. No fork, no
custom package format, no reimplemented dependency resolution.

## Core idea

**The bundle is a Homebrew cache directory.** Homebrew already knows how to
install from its cache without touching the network, provided that:

1. the package metadata (`$HOMEBREW_CACHE/api/…`) is present and not considered stale, and
2. every bottle it wants is already in `$HOMEBREW_CACHE/downloads/`
   (files are keyed by URL hash, so the same metadata ⇒ the same filenames ⇒ cache hits).

So the tool only has to point `HOMEBREW_CACHE` at the bundle directory on both
sides and let `brew fetch --deps` / `brew bundle install` do the real work.
Dependency resolution, checksums, linking and upgrades all remain Homebrew's.

## Bundle layout

```
bundle/
  Brewfile            # copy of the input
  install.sh          # self-contained; the target does not need brew-airgap
  homebrew.tar.gz     # brew's own git-tracked files (platform-neutral Ruby + bash)
  manifest.txt        # sha256 + relative path of every file; brew version; target tags
  cache/              # used as HOMEBREW_CACHE
    api/internal/packages.<tag>.jws.json   # one per target platform
    downloads/…       # bottles for every target (identical URLs stored once), cask artifacts
    portable-ruby-<ver>.<tag>.bottle.tar.gz  # brew's Ruby, one per target CPU arch
```

## Targets (build Mac ≠ target Mac)

Homebrew metadata and bottles are per platform tag (`arm64_sequoia`,
`sonoma`, …), so a bundle is built for an explicit list of targets:

`brew airgap fetch --target arm64_sequoia --target sonoma …` (default: this machine's tag)

Per target the tool:
- downloads that tag's `packages.<tag>.jws.json` (a static file on formulae.brew.sh),
- asks brew for the dependency closure on that platform (`brew deps --union --os … --arch …`),
- runs `brew fetch --bottle-tag <tag>` for the closure.

`install.sh` reads the machine's own tag and refuses, with the list of tags the
bundle does contain, if it is not one of them. Get a machine's tag by running
`install.sh --tag` there (works without brew: `sw_vers` + `uname -m`).

Cost of extra targets: ~16 MB of metadata each, plus bottles — but `all`
bottles and anything sharing a URL are stored once.

## Brew itself

Brew is platform-neutral except its portable Ruby (one bottle per CPU arch),
so one bundle can bootstrap or update brew on any target:

- **No brew on the target:** `install.sh` creates the prefix (`/opt/homebrew`
  on Apple Silicon, `/usr/local/Homebrew` on Intel; one `sudo` prompt), unpacks
  `homebrew.tar.gz`, and brew installs its Ruby from `cache/` on first run.
- **Brew already there:** `install.sh` replaces brew's files with the bundled
  version whenever the versions differ. This is mandatory, not optional — the
  metadata format is tied to the brew version that fetched it.

So there is one command on the target for everything — first install, brew
update, package install, package update: `./install.sh`.

## Commands

Single bash script named `brew-airgap` on `PATH`, so it runs as `brew airgap …`.
Target size: ~150 lines.

### `brew airgap fetch [--file Brewfile] [--out bundle/]` (connected Mac)

1. `export HOMEBREW_CACHE=$out/cache`
2. `brew update` — refreshes brew and writes fresh API metadata into the bundle.
3. `brew bundle list --file … --formula` / `--cask` to get the entries.
4. `brew fetch --deps --retry <formulae>` and `brew fetch --cask <casks>`.
5. Prune: delete anything in `cache/downloads/` that this run did not report
   as "Downloaded to" / "Already downloaded" (old versions after an update).
6. Snapshot brew: tar the git-tracked files of `$(brew --repo)` plus
   `Library/Homebrew/vendor/portable-ruby` → `homebrew.tar.gz`.
7. Copy `Brewfile`, write `install.sh` and `manifest.txt`.

Re-running against an existing bundle **is** the update path: unchanged bottles
are cache hits, only new versions download.

### `bundle/install.sh` (airgapped Mac)

1. Verify `manifest.txt` checksums and that the platform tag matches this machine.
2. Unpack `homebrew.tar.gz` over the prefix (`/opt/homebrew`) — first-time
   bootstrap and brew self-update are the same step. Requires Xcode CLT already
   present (brew's own prerequisite; out of scope to bundle).
3. Export:
   `HOMEBREW_CACHE=<bundle>/cache`, `HOMEBREW_NO_AUTO_UPDATE=1`,
   `HOMEBREW_API_AUTO_UPDATE_SECS=<huge>`, `HOMEBREW_NO_ANALYTICS=1`,
   `HOMEBREW_NO_INSTALL_CLEANUP=1`, `HOMEBREW_NO_ENV_HINTS=1`
4. `brew bundle install --file <bundle>/Brewfile` — installs what is missing and
   upgrades what is outdated, so the same script handles first install and updates.

### Transferring updates

The bundle is a plain directory, so `rsync` to the transfer medium is already
incremental. For one-way media, one optional extra:

`brew airgap delta <old-manifest.txt>` → tarball of only the files not in the
old manifest (plus the always-small `api/`, `Brewfile`, `install.sh`,
`manifest.txt`). Unpack over the existing bundle on the target, run `install.sh`.

## Scope

In (v1): core formulae and casks from a Brewfile, with dependencies; updates;
brew bootstrap and self-update; one or more explicit macOS targets per bundle.

Out (possibly later):
- Linux targets.
- Third-party taps (would need the tap repo shipped too).
- `mas`, `vscode`, `whalebrew` Brewfile entries — skipped with a warning.
- Formulae with no bottle for the platform — fail at fetch time with a clear message.
- Removing packages on the target (`brew uninstall` with the bundle cache; `brew bundle cleanup --force` works offline but its `brew cleanup` scrubs the bundle — see README).

## Assumptions — results (spiked 2026-12-03, Homebrew 7.0.12, macOS 27 arm64)

All verified by `test/roundtrip.sh` unless stated otherwise. Install side runs
under `sandbox-exec` (non-loopback network => SIGKILL) with brew's proxy vars
pointed at a logging listener.

1. **Offline install is offline — verified for formulae.** First install,
   no-op re-run, simulated keg upgrade, brew self-replacement and the
   update (A -> A+delta) install all make zero connection attempts.
   Required beyond the env vars: the **bottle manifests**
   (`downloads/<hash>--<name>-<ver>[-<rebuild>].bottle_manifest.json`); without
   them install tries `ghcr.io/v2/.../manifests/<ver>` (observed, then fixed).
   API refresh is off because `HOMEBREW_NO_AUTO_UPDATE` makes `stale_seconds`
   nil (`api.rb` 233-235) so `skip_download?` only checks existence.
   `HOMEBREW_API_AUTO_UPDATE_SECS` is therefore not needed.
   **Casks: one unsuppressible attempt.** `Cask::Installer#primary_container`
   (cask/installer.rb ~313) calls `Download#fetch` again even though the
   download queue already accepted the cached file (download_queue.rb:65), and
   `CurlDownloadStrategy#fetch` always runs `curl --head` (+ a GET retry) on the
   cask URL to check freshness (download_strategy/curl_download_strategy.rb
   ~84-88; failure is rescued when the cached file exists). No env var
   disables it. It hits the dead proxy and the install succeeds.
   brew 7 also runs bottle extraction in its own `sandbox-exec`; macOS cannot
   nest sandboxes, so the test sandbox exempts `/usr/bin/sandbox-exec` only
   (brew's profile for that step denies network itself).
2. **Cache relocatability — verified.** Bundles are built in one directory,
   tarred, extracted elsewhere, delta-patched, and installed. brew's top-level
   cache symlinks are relative but point at pruned files, so `fetch` deletes
   them together with `bootsnap/`, `tool-selection/` and the API
   `.payload`/`.payload.index`/`.etag*` sidecars; brew regenerates the
   sidecars on the target (the payload fingerprint is size+mtime, so copied
   sidecars would be ignored anyway). Only `packages.<tag>.jws.json` is
   needed offline. The bundle dir must be writable on the target.
3. **Brew snapshot — verified.** `git ls-files` of `$(brew --repo)` (4.6 MB
   gz) is enough; `vendor/portable-ruby` is *not* shipped: `vendor-install.sh`
   finds `$HOMEBREW_CACHE/portable-ruby-<vendor/portable-ruby-version>.<ruby_TAG>.bottle.tar.gz`
   (vendor-install.sh:48,371,146) and pours it with no network. `fetch`
   downloads that file from ghcr by the sha in `vendor/portable-ruby-arm64-darwin`.
   Bootsnap and the vendored gems need nothing from the network. Without
   `.git`, brew reports its version as ">=4.3.0 (shallow or no git
   repository)", so `install.sh` keeps `<version> <commit>` in
   `<prefix>/.brew-airgap-brew`.
4. **Casks offline — verified with the exception in (1).** `keycastr`
   installed into `.scratch/Applications` via `HOMEBREW_CASK_OPTS=--appdir`.
5. **`brew fetch --deps` coverage — refuted.** It also fetched build deps
   (hello + jq pulled m4, autoconf, automake, libtool). `fetch` uses
   `brew deps --union --os <name> --arch arm` (passing `--os` also stops
   `brew deps` from reporting the *host's installed* runtime deps) plus
   `brew fetch` of exactly that closure.
6. **Cross-platform closure — partially verified, mechanism changed.**
   `--os/--arch` alone do not work: the per-tag `packages.<tag>.jws.json` is
   pre-flattened (one bottle checksum per formula), and `brew fetch --os
   sequoia --arch arm` with host metadata just warns "Bottle for tag
   :arm64_sequoia is unavailable" (and exits 0). `HOMEBREW_FAKE_MACOS=<ver>`
   (os/mac.rb:48; marked for removal Sept 2027) makes brew load and download
   that tag's metadata and bottles natively. Verified for `arm64_sequoia`:
   metadata and bottles land in the bundle, and a second scratch brew with
   `HOMEBREW_FAKE_MACOS=15` installs bundle B from them offline (receipts show
   `packages.arm64_sequoia.jws.json`, built_on macOS 15.7). A real macOS 15
   install is untested. **Other CPU architectures are not possible** this way
   (no env var fakes the arch); options: run `fetch` on an Intel Mac, or
   `HOMEBREW_NO_INSTALL_FROM_API` with a homebrew-core checkout, or a resolver.
7. **Brew without `.git` — verified** (see 3).

Also found: `brew update` deletes other tags' `packages.*.jws.json` from the
cache (cmd/update.sh ~1111), so `fetch` resolves extra targets after updating.
`brew bundle cleanup --force` always runs `brew cleanup`, which deleted
bundle bottles when `HOMEBREW_CACHE` pointed at the bundle (README warns).
Using the real brew to fetch writes empty lock files to
`$(brew --prefix)/var/homebrew/locks` (lock_file/download_lock.rb:25;
`HOMEBREW_LOCKS` is not configurable).

## Steps

1. Spike assumptions 1–5 by hand; record results here.
2. `fetch` (formulae only) + `install.sh`; round-trip test on a clean VM or second user prefix.
3. Casks, pruning, manifest verification.
4. `delta`.
5. README with the two-machine workflow.

## Testing

A `test/roundtrip.sh` that builds a bundle from a 2-formula Brewfile and
installs it with networking blocked — ideally in a throwaway macOS VM (tart),
since installing into the real prefix is not a clean test.

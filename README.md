# brew-airgap

Carry Homebrew packages from a `Brewfile` to a Mac with no network access.
A thin wrapper around stock Homebrew: the bundle it builds is a Homebrew cache
(signed package metadata + bottles), a snapshot of brew itself, and a
self-contained `install.sh`. Dependency resolution, checksums, pouring,
linking and upgrades stay Homebrew's.

## Two-machine workflow

On the connected Mac (Apple Silicon, Homebrew installed), with `bin/` on `PATH`:

```sh
brew airgap fetch --file Brewfile --out bundle            # for this Mac's macOS
brew airgap fetch --out bundle --target arm64_sequoia --target arm64_tahoe
```

`fetch` runs `brew update`, resolves each target's dependency closure from
that target's own metadata, downloads the bottles (and cask files), prunes
anything no longer needed, packs brew, and writes `bundle/manifest.txt`
(sha256 of every file). Use `--no-update` to skip `brew update`.

Find the airgapped Mac's tag by running `install.sh --tag` there (needs no
brew). Copy `bundle/` to the airgapped Mac (to a local, writable disk) and run:

```sh
./bundle/install.sh
```

It verifies every checksum, checks the bundle was built for this Mac, installs
brew into `/opt/homebrew` if missing (one `sudo` prompt to create the
directory) or replaces it if the bundled version differs, then runs
`brew bundle install` with all network use turned off. `--prefix DIR` (or
`BREW_AIRGAP_PREFIX`) installs elsewhere; only relocatable bottles pour
outside `/opt/homebrew`.

## Updates

Re-run `fetch` into the same `--out` directory: unchanged bottles are cache
hits, new versions download, old ones are pruned. Then either sync the whole
directory (`rsync` is incremental), or, for one-way media:

```sh
cp bundle/manifest.txt old-manifest.txt   # what the airgapped Mac has (keep before re-fetching)
brew airgap fetch --out bundle
brew airgap delta --out bundle --output update.tar old-manifest.txt
```

On the airgapped Mac: `tar -xf update.tar -C bundle && ./bundle/install.sh`.
The same `install.sh` handles first install, brew self-update, package
installs and upgrades. Files deleted upstream are not removed from the
target's bundle by a delta (harmless, just space).

When using brew directly on the airgapped Mac, set `HOMEBREW_NO_AUTO_UPDATE=1`,
`HOMEBREW_NO_INSTALL_CLEANUP=1` and `HOMEBREW_CACHE=<bundle>/cache` (brew needs
the bundle's metadata). Remove packages with `brew uninstall`. Do **not** run
`brew cleanup` or `brew bundle cleanup --force` with that cache: they delete
bottles from the bundle (`install.sh` then reports a checksum mismatch; copy
the bundle again).

## Network guarantees on the airgapped Mac

`install.sh` itself never calls curl/git. It runs brew with a clean environment
and `HOMEBREW_NO_AUTO_UPDATE`, `HOMEBREW_NO_ANALYTICS`, `HOMEBREW_NO_GITHUB_API`,
`HOMEBREW_NO_VERIFY_ATTESTATIONS`, `HOMEBREW_NO_INSTALL_CLEANUP` set, and points
every proxy variable brew forwards at a dead local address
(`BREW_AIRGAP_PROXY`, default `http://127.0.0.1:9`) so anything that slips
through fails immediately without leaving the machine. It refuses to run if a
`brew.env` file would override those settings. `test/roundtrip.sh` checks
formula installs, no-op re-runs and updates make **zero** connection attempts.

Known exception: **cask installs** make one HEAD request (plus a GET retry) to
the cask's download URL. Homebrew's `CurlDownloadStrategy#fetch` always checks
the server before using a cached file and no setting turns that off; the
request hits the dead proxy, fails, and brew uses the cached file.

## Limitations

- Apple Silicon only, for both fetch and targets. Homebrew metadata is
  per-platform and brew can only be made to load another macOS version's
  metadata (`HOMEBREW_FAKE_MACOS`), not another architecture's.
- Core formulae and casks only. Third-party taps are rejected; `mas`,
  `vscode` and other Brewfile entry types are skipped with a warning. Brewfile
  options (`args:`, `link:`, `restart_service:` ...) are dropped: the bundle
  gets a generated `Brewfile` of plain `brew`/`cask` lines.
- Formulae without a bottle for a target are an error at fetch time.
- Casks that depend on other casks: list the dependency in the Brewfile too.
- Xcode Command Line Tools must already be installed on the target.
- `HOMEBREW_FAKE_MACOS` is marked for removal in brew (Sept 2027); targets other
  than the build Mac's own macOS depend on it.

## Test

`test/roundtrip.sh` builds bundles with the real brew (scratch cache, no
update; downloads a few small bottles and one small cask), moves them through
`tar`, and installs them into a private brew under `.scratch/` inside
`sandbox-exec` (any non-loopback network use kills the process) with brew's
proxy pointed at a local listener that logs every connection attempt.

#!/bin/bash
# End-to-end test for brew-airgap.
#
# Builds bundles with the real brew (read-only: scratch HOMEBREW_CACHE, no
# update), moves them through tar, and installs them into a private brew under
# .scratch/roundtrip/prefix. Every install runs under sandbox-exec with all
# non-loopback networking denied (SIGKILL on attempt), and with brew's proxy
# pointed at a local listener that logs every connection attempt.
#
# Usage: test/roundtrip.sh        (re-runnable; scratch data in .scratch/)
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
S="${root}/.scratch/roundtrip"
seed="${root}/.scratch/roundtrip-seed"   # cache kept between runs to avoid re-downloading
airgap="${root}/bin/brew-airgap"
real_brew=/opt/homebrew/bin/brew

results=()
failed=0
ok() { results+=("PASS  $1"); echo "PASS  $1"; }
bad() { results+=("FAIL  $1"); echo "FAIL  $1"; failed=$((failed + 1)); }
note() { results+=("NOTE  $1"); echo "NOTE  $1"; }
check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "${d}"; else bad "${d}"; fi; }
summary() {
  echo; echo "==== roundtrip summary ===="
  printf '%s\n' "${results[@]}"
  if [[ "${failed}" -eq 0 ]]; then echo "RESULT: PASS"; else echo "RESULT: FAIL (${failed} failed)"; fi
}

# Nothing inherited may point brew at /opt/homebrew.
for v in $(env | sed -n 's/^\(HOMEBREW_[A-Z_]*\)=.*/\1/p'); do unset "${v}"; done
unset XDG_CONFIG_HOME

[[ "${S}" == "${root}/.scratch/"* ]] || exit 1
rm -rf "${S}"
mkdir -p "${S}"/{home,home-fetch,tmp,logs,Applications,airgap}
touch "${S}/stamp"
sleep 1

host="$("${root}/share/install.sh" --tag)"
other=arm64_sequoia
[[ "${host}" != "${other}" ]] || other=arm64_sonoma

# Listener that logs every proxied connection attempt.
/usr/bin/python3 "${root}/test/netlog.py" "${S}/net.log" "${S}/port" &
listener=$!
trap 'kill "${listener}" 2>/dev/null || true' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "${S}/port" ]] && break; sleep 0.5; done
port="$(cat "${S}/port")"

cat >"${S}/airgap.sb" <<'EOF'
(version 1)
(allow default)
; Any non-loopback network operation (TCP, UDP, DNS via mDNSResponder, other
; unix sockets) kills the process, so an attempt cannot go unnoticed.
(deny network* (with send-signal SIGKILL))
(allow network* (remote ip "localhost:*"))
; macOS sandboxes cannot nest and brew 7 runs bottle extraction under its own
; sandbox-exec profile (which itself denies network), so only that binary may
; start outside this sandbox.
(allow process-exec (literal "/usr/bin/sandbox-exec") (with no-sandbox))
EOF

# Fetch side: the real brew, scratch cache/home/logs, never updating.
fetch() {
  env HOME="${S}/home-fetch" HOMEBREW_LOGS="${S}/logs" HOMEBREW_BREW_FILE="${real_brew}" \
    "${airgap}" fetch --no-update "$@" >>"${S}/fetch.log" 2>&1
}
# Target side: install.sh with a clean environment, sandboxed, logged proxy.
target_env=(env -i "HOME=${S}/home" "PATH=/usr/bin:/bin:/usr/sbin:/sbin" TERM=dumb
  "HOMEBREW_LOGS=${S}/logs" "HOMEBREW_TEMP=${S}/tmp" "HOMEBREW_CASK_OPTS=--appdir=${S}/Applications"
  "BREW_AIRGAP_PROXY=http://127.0.0.1:${port}")
install_bundle() { # bundle-dir [prefix]
  : >"${S}/net.log"
  "${target_env[@]}" "BREW_AIRGAP_PREFIX=${2:-${S}/prefix}" \
    /usr/bin/sandbox-exec -f "${S}/airgap.sb" "$1/install.sh" >"${S}/install.log" 2>&1
}
# The scratch brew, same environment as install.sh gives it.
sbrew() {
  "${target_env[@]}" "HOMEBREW_CACHE=${S}/airgap/current/cache" HOMEBREW_NO_AUTO_UPDATE=1 \
    HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_GITHUB_API=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1 \
    "https_proxy=http://127.0.0.1:${port}" "http_proxy=http://127.0.0.1:${port}" "all_proxy=http://127.0.0.1:${port}" \
    /usr/bin/sandbox-exec -f "${S}/airgap.sb" "${S}/prefix/bin/brew" "$@"
}
logged() { grep -q "$1" "${S}/install.log"; }
refuses() { ! "$@"; }
sbrew_outdated() { sbrew outdated | grep -qx "$1"; }
sbrew_has() { sbrew list --versions "$1" | grep -qw "${2:-$1}"; }
seed_cache() { if [[ -d "${seed}" ]]; then cp -Rpn "${seed}/." "${build}/cache/" || true; fi; }
net_clean() { if [[ -s "${S}/net.log" ]]; then sed 's/^/      net: /' "${S}/net.log"; return 1; fi; }
# Copy a bundle via tar to a new location (simulates the transfer medium).
transfer() { mkdir -p "$2"; (cd "$1" && tar -cf - .) | (cd "$2" && tar -xf -); }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# ---------------------------------------------------------------------------
echo "== static checks"
if command -v shellcheck >/dev/null; then
  check "shellcheck clean" shellcheck "${airgap}" "${root}/share/install.sh" "$0"
fi
no_net_tools() {
  ! grep -vE '^[[:space:]]*#' "$1" |
    grep -nE '(^|[[:space:];|&(])(/[a-z/]*/)?(curl|git|wget|nc|ssh|scp|sftp|rsync|ftp|python3?|ruby|perl|osascript|open)([[:space:]]|$)'
}
check "install.sh never invokes network tools itself" no_net_tools "${root}/share/install.sh"

# ---------------------------------------------------------------------------
echo "== bundle A (hello) for ${host}"
build="${S}/build/bundle"
mkdir -p "${build}/cache"
seed_cache
printf 'brew "hello"\n' >"${S}/Brewfile.A"
check "fetch A" fetch --file "${S}/Brewfile.A" --out "${build}"
check "install.sh --tag matches the metadata brew chose" test -f "${build}/cache/api/internal/packages.${host}.jws.json"
check "no absolute symlinks or brew-private caches in bundle" \
  bash -c "[[ -z \"\$(find '${build}/cache' -type l -o -name bootsnap -o -name tool-selection -o -name '*.payload*' -o -name '*.etag*')\" ]]"
cp "${build}/manifest.txt" "${S}/A.manifest"
(cd "${build}" && tar -cf "${S}/A.tar" .)
mkdir -p "${S}/airgap/A" && (cd "${S}/airgap/A" && tar -xf "${S}/A.tar")
transfer "${S}/airgap/A" "${S}/airgap/A-pristine"
ln -sfn "${S}/airgap/A" "${S}/airgap/current"

echo "== install A: bootstrap brew into empty prefix"
check "install A succeeds" install_bundle "${S}/airgap/A"
check "  brew was bootstrapped from tarball" logged "Installing Homebrew"
check "  portable Ruby poured from bundle cache" logged "Already downloaded: ${S}/airgap/A/cache/portable-ruby"
check "  zero network attempts" net_clean
check "  scratch brew reports scratch prefix" test "$(sbrew --prefix)" = "${S}/prefix"
check "  hello runs" test "$("${S}/prefix/bin/hello")" = "Hello, world!"

echo "== install A again: no-op"
check "re-run succeeds" install_bundle "${S}/airgap/A"
check "  brew left alone (same version)" logged "Homebrew is up to date"
check "  hello already installed" logged "Using hello"
check "  zero network attempts" net_clean

echo "== refusals"
mkdir -p "${S}/foreign" && echo keep >"${S}/foreign/file.txt"
check "refuses non-empty prefix without brew" refuses install_bundle "${S}/airgap/A" "${S}/foreign"
check "  foreign prefix untouched" test "$(ls -A "${S}/foreign")" = "file.txt"
mkdir "${S}/prefix/.brew-airgap-staging"
check "refuses leftovers of an interrupted run" refuses install_bundle "${S}/airgap/A"
rmdir "${S}/prefix/.brew-airgap-staging"
transfer "${S}/airgap/A-pristine" "${S}/airgap/A-bad"
f="$(find "${S}/airgap/A-bad/cache/downloads" -name '*hello*bottle*.tar.gz' | head -1)"
echo x >>"${f}"
check "refuses corrupt bundle" refuses install_bundle "${S}/airgap/A-bad"
check "  with a checksum error" logged "checksum mismatch"
transfer "${S}/airgap/A-pristine" "${S}/airgap/A-wrongtag"
sed -i '' "s/^targets .*/targets ${other}/" "${S}/airgap/A-wrongtag/manifest.txt"
check "refuses bundle built for another tag" refuses install_bundle "${S}/airgap/A-wrongtag"
check "  naming the bundle's tags" logged "built for: ${other}"

echo "== package upgrade (installed keg older than bundle metadata)"
ver="$(sbrew list --versions hello | awk '{print $2}')"
sbrew unlink hello >/dev/null
mv "${S}/prefix/Cellar/hello/${ver}" "${S}/prefix/Cellar/hello/0.0.1"
rm -f "${S}/prefix/opt/hello"
sbrew link hello >/dev/null
check "hello now outdated" sbrew_outdated hello
check "install upgrades it" install_bundle "${S}/airgap/A"
check "  via brew bundle upgrade" logged "Upgrading hello"
check "  to the bundled version" sbrew_has hello "${ver}"
check "  zero network attempts" net_clean

echo "== brew self-update (installed brew differs from bundled)"
echo "0.0.0 test" >"${S}/prefix/.brew-airgap-brew"
touch "${S}/prefix/Library/Homebrew/stale-file.rb"
check "install replaces brew" install_bundle "${S}/airgap/A"
check "  logged replacement" logged "Replacing Homebrew"
check "  files removed upstream are gone" test ! -e "${S}/prefix/Library/Homebrew/stale-file.rb"
check "  portable Ruby kept" test -d "${S}/prefix/Library/Homebrew/vendor/portable-ruby/current"
check "  marker updated" test "$(cat "${S}/prefix/.brew-airgap-brew")" = "$(sed -n 's/^brew //p' "${S}/A.manifest")"
check "  no staging leftovers" test ! -e "${S}/prefix/.brew-airgap-old" -a ! -e "${S}/prefix/.brew-airgap-staging"
check "  zero network attempts" net_clean

# ---------------------------------------------------------------------------
echo "== bundle B (hello + jq) for ${host} + ${other}, re-using the build dir"
stale="${build}/cache/downloads/0000000000000000000000000000000000000000000000000000000000000000--stale--1.0.${host}.bottle.tar.gz"
echo stale >"${stale}"
echo stale >"${build}/cache/api/internal/packages.arm64_monterey.jws.json"
printf 'brew "hello"\nbrew "jq"\n' >"${S}/Brewfile.B"
seed_cache
check "fetch B" fetch --file "${S}/Brewfile.B" --out "${build}" --target "${host}" --target "${other}"
check "  stale bottle pruned" test ! -e "${stale}"
check "  stale metadata pruned" test ! -e "${build}/cache/api/internal/packages.arm64_monterey.jws.json"
check "  ${other} metadata in manifest" grep -q "cache/api/internal/packages.${other}.jws.json" "${build}/manifest.txt"
check "  homebrew.tar.gz unchanged (delta stays small)" grep -q "^$(sha "${S}/airgap/A/homebrew.tar.gz")  homebrew.tar.gz" "${build}/manifest.txt"
for t in "${host}" "${other}"; do
  fake=()
  if [[ "${t}" == arm64_sequoia && "${t}" != "${host}" ]]; then fake=(HOMEBREW_FAKE_MACOS=15); fi
  if [[ "${t}" == arm64_sonoma && "${t}" != "${host}" ]]; then fake=(HOMEBREW_FAKE_MACOS=14); fi
  for f in hello jq oniguruma; do
    p="$(env HOME="${S}/home-fetch" HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_CACHE="${build}/cache" ${fake[@]+"${fake[@]}"} "${real_brew}" --cache --formula "${f}")"
    check "  ${t} bottle for ${f} kept and listed (${p##*--})" bash -c "test -f '${p}' && grep -qF '  ${p#"${build}/"}' '${build}/manifest.txt'"
  done
done

echo "== delta A -> B, applied to a pristine copy of A"
check "delta" env HOMEBREW_BREW_FILE="${real_brew}" "${airgap}" delta --out "${build}" --output "${S}/delta.tar" "${S}/A.manifest"
check "  excludes unchanged homebrew.tar.gz" bash -c "! tar -tf '${S}/delta.tar' | grep -q homebrew.tar.gz"
check "  smaller than the full bundle" test "$(stat -f %z "${S}/delta.tar")" -lt "$(du -sk "${build}" | awk '{print $1 * 1024}')"
transfer "${S}/airgap/A-pristine" "${S}/airgap/B"
(cd "${S}/airgap/B" && tar -xf "${S}/delta.tar")
ln -sfn "${S}/airgap/B" "${S}/airgap/current"
check "install B (from A + delta)" install_bundle "${S}/airgap/B"
check "  jq installed" logged "Installing jq"
check "  oniguruma (dependency) installed" sbrew_has oniguruma
check "  jq runs" test "$("${S}/prefix/bin/jq" -n '1+1')" = 2
check "  zero network attempts" net_clean
check "install B again: no-op" install_bundle "${S}/airgap/B"
check "  zero network attempts" net_clean

# install.sh only installs for the real host tag. As the closest available
# check of the ${other} half of bundle B, pour it into a second prefix with
# brew told it runs on ${other} (HOMEBREW_FAKE_MACOS), offline as above.
if [[ "${other}" == arm64_sequoia ]]; then fake_ver=15; else fake_ver=14; fi
mkdir -p "${S}/prefix-${other}" && tar -xzf "${S}/airgap/B/homebrew.tar.gz" -C "${S}/prefix-${other}"
other_install() {
  : >"${S}/net.log"
  "${target_env[@]}" "HOMEBREW_FAKE_MACOS=${fake_ver}" "HOMEBREW_CACHE=${S}/airgap/B/cache" HOMEBREW_NO_AUTO_UPDATE=1 \
    HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_GITHUB_API=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1 \
    "https_proxy=http://127.0.0.1:${port}" "http_proxy=http://127.0.0.1:${port}" "all_proxy=http://127.0.0.1:${port}" \
    /usr/bin/sandbox-exec -f "${S}/airgap.sb" "${S}/prefix-${other}/bin/brew" bundle install --file "${S}/airgap/B/Brewfile" \
    >"${S}/install.log" 2>&1
}
check "simulated ${other} install of bundle B" other_install
check "  poured ${other} bottles" test -n "$(find "${S}/prefix-${other}/Cellar/jq" -name INSTALL_RECEIPT.json -exec grep -l "${other}" {} +)"
check "  zero network attempts" net_clean

# ---------------------------------------------------------------------------
echo "== bundle C (B + cask keycastr), cask installed into .scratch/Applications"
printf 'brew "hello"\nbrew "jq"\ncask "keycastr"\n' >"${S}/Brewfile.C"
seed_cache
check "fetch C" fetch --file "${S}/Brewfile.C" --out "${build}" --target "${host}" --target "${other}"
check "  cask download stored once for both targets" test "$(grep -c 'KeyCastr' "${build}/manifest.txt")" = 1
transfer "${build}" "${S}/airgap/C"
ln -sfn "${S}/airgap/C" "${S}/airgap/current"
check "install C" install_bundle "${S}/airgap/C"
check "  app installed into scratch appdir" test -d "${S}/Applications/KeyCastr.app"
# Known: Cask::Installer re-fetches cached cask downloads, and
# CurlDownloadStrategy#fetch always sends a HEAD to the cask URL first.
host_of_cask="$(grep -o 'CONNECT [^ ]*' "${S}/net.log" | sort -u | tr '\n' ' ')"
check "  only the known cask HEAD request was attempted (${host_of_cask:-none})" \
  bash -c "! grep -v 'CONNECT github.com:443' '${S}/net.log'"
note "cask install attempted $(wc -l <"${S}/net.log" | tr -d ' ') connection(s) to: ${host_of_cask:-none} (blocked; see README)"
check "install C again: no-op" install_bundle "${S}/airgap/C"
check "  zero network attempts" net_clean

# Keep the downloaded cache for the next run.
rm -rf "${seed}" && cp -Rp "${build}/cache" "${seed}"

# ---------------------------------------------------------------------------
echo "== real Homebrew untouched"
changed="$(find /opt/homebrew "${HOME}/Library/Caches/Homebrew" "${HOME}/.homebrew" -newer "${S}/stamp" \
  -not -path '/opt/homebrew/var/homebrew/locks*' 2>/dev/null || true)"
if [[ -z "${changed}" ]]; then ok "nothing newer than test start in /opt/homebrew, ~/Library/Caches/Homebrew, ~/.homebrew"
else bad "files changed:"; printf '      %s\n' "${changed}"; fi
locks="$(find /opt/homebrew/var/homebrew/locks -newer "${S}/stamp" 2>/dev/null | tr '\n' ' ')"
note "brew download locks touched under /opt/homebrew/var/homebrew/locks: ${locks:-none}"

summary
[[ "${failed}" -eq 0 ]]

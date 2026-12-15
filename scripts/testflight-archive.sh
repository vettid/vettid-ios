#!/usr/bin/env bash
# Archives a build for TestFlight (IOS-PLAN §8 I4): the Staging configuration by default, signed by Xcode's automatic
# signing with the account it is signed in to, with a build number that grows with each archive: the UTC time,
# yyyymmddHHMM. App Store Connect refuses a second upload with the same version and build number; MARKETING_VERSION
# stays in project.yml. Uploading is left to Xcode's Organizer (Validate App first, then Distribute App), which the
# owner does.
#
#   scripts/testflight-archive.sh [Staging|Release]
set -euo pipefail
cd "$(dirname "$0")/.."

config=${1:-Staging}
case "${config}" in Staging | Release) ;; *) echo "usage: $0 [Staging|Release]" >&2; exit 2 ;; esac

# No Release archive without the production release log pins (IOS-PLAN §4.22, VAULT-RELEASES §7.1 step 2): the marker the
# app is built with is read first, so that a Release that says "unpinned" fails before anything is built (the VettID
# target's "Release log gate" build phase checks the compiled app too, and the built app is checked again below).
if [[ "${config}" == Release ]]; then
  marker=$(/usr/libexec/PlistBuddy -c 'Print :VettIDReleaseLogProduction' App/Info.plist 2>/dev/null || true)
  if [[ "${marker}" != pinned ]]; then
    echo "App/Info.plist: VettIDReleaseLogProduction '${marker}', expected pinned: no Release archive without the" \
      "production release log pins (IOS-PLAN §4.22, VAULT-RELEASES §7.1 step 2)" >&2
    exit 1
  fi
fi

build=$(date -u +%Y%m%d%H%M)
# TESTFLIGHT_ARCHIVE_ROOT replaces the Organizer's archive folder (the release check's self-test keeps its probe archives out of it).
archives=${TESTFLIGHT_ARCHIVE_ROOT:-${HOME}/Library/Developer/Xcode/Archives}
day_dir="${archives}/${build:0:4}-${build:4:2}-${build:6:2}"
name="VettID-${config}-${build}"

# The archive is made, and checked, in a folder that belongs to this run alone, beside the Archives folder and never inside it:
# in its physical parent (the parent of the folder Archives points to, when it is a symbolic link). The temporary folder is
# never inside the Organizer's folder. The move into place is meant to be a rename on one volume, so the run refuses, before
# it builds anything, when the working folder and the day folder are on different volumes (an Archives folder that is a mount
# point, say). The archive moves to its place only after every check has passed. Any failure removes that folder, and the day
# folder when this run made it and it is still empty, and nothing else: an archive of an earlier run, checked or not, is never
# touched, and no unchecked or refused archive reaches the Organizer's folder.
mkdir -p "${archives}"
archives_parent=$(CDPATH= cd -P -- "${archives}/.." && pwd -P)
# claimed names the folder this run made as its claim (below); the trap removes it too, so that a failure at any point after
# the claim leaves nothing of this run behind, and nothing of another run's is ever named here. The trap is set before the
# working folder is made, so that no failure after it leaves the folder behind.
# day_made names the day folder when this run made it (rmdir removes it only while it is empty).
work= claimed= day_made=
trap '[[ -z "${work}" ]] || rm -rf "${work}"; [[ -z "${claimed}" ]] || rm -rf "${claimed}"; [[ -z "${day_made}" ]] || rmdir "${day_made}" 2>/dev/null || true' EXIT
work=$(mktemp -d "${archives_parent}/.testflight-archive.XXXXXX")
# The day folder is resolved physically (it may be a symbolic link), and the check and the move both use that path.
day_existed=1
[[ -d "${day_dir}" ]] || day_existed=
mkdir -p "${day_dir}"
day_dir=$(CDPATH= cd -P -- "${day_dir}" && pwd -P) || { echo "could not resolve the day folder ${day_dir}" >&2; exit 1; }
[[ -n "${day_existed}" ]] || day_made=${day_dir}
# The device ids come from /usr/bin/stat (following links), never from PATH's. TESTFLIGHT_ARCHIVE_STAT replaces it for the release
# check's self-test only. Each id is read by a checked command and must be all digits, or the run refuses: a failing stat is
# never taken for "the same volume".
stat_cmd=${TESTFLIGHT_ARCHIVE_STAT:-/usr/bin/stat}
work_dev=$("${stat_cmd}" -L -f %d "${work}") || { echo "could not read the device of the working folder ${work}" >&2; exit 1; }
day_dev=$("${stat_cmd}" -L -f %d "${day_dir}") || { echo "could not read the device of ${day_dir}" >&2; exit 1; }
if [[ ! "${work_dev}" =~ ^[0-9]+$ || ! "${day_dev}" =~ ^[0-9]+$ ]]; then
  echo "the device of ${work} or ${day_dir} is not a number: refusing to compare them" >&2
  exit 1
fi
if [[ "${work_dev}" != "${day_dev}" ]]; then
  echo "the working folder ${work} and ${day_dir} are on different volumes: the archive would be copied, not renamed, into place" >&2
  exit 1
fi
out="${work}/${name}.xcarchive"

xcodebuild archive \
  -project VettID.xcodeproj -scheme VettID -configuration "${config}" \
  -destination 'generic/platform=iOS' \
  -archivePath "${out}" \
  -allowProvisioningUpdates \
  CURRENT_PROJECT_VERSION="${build}" \
  -quiet

app="${out}/Products/Applications/VettID.app"
icon=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "${app}/Info.plist")
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${app}/Info.plist")
[[ -f "${app}/PrivacyInfo.xcprivacy" ]] || { echo "no PrivacyInfo.xcprivacy in ${app}" >&2; exit 1; }
[[ "${version}" == "${build}" ]] || { echo "build number ${version}, expected ${build}" >&2; exit 1; }
# No Release archive ships without the production release log pins in the compiled app (IOS-PLAN §4.22, VAULT-RELEASES §7.1 step 2).
if [[ "${config}" == Release ]]; then
  scripts/release-check.sh --release-log-gate "${app}"
fi
# No Staging archive carries production's pins (IOS-PLAN §4.22, VAULT-RELEASES §7.1: each build holds its own environment's root only).
if [[ "${config}" == Staging ]]; then
  scripts/release-check.sh --no-production-pins "${app}"
fi

# Into place, never over an archive that is already there (a second run in the same minute, or one running at the same time):
# the name is claimed with mkdir, which fails when the name exists, so two runs never take the same one; the next free name is
# tried after a failed claim. The archive's contents move into the claimed folder, its Info.plist (which makes a folder an
# archive for the Organizer) last. A failure removes the claim, which this run made, and nothing else.
# Another run that started on the same new day may have taken the day folder for its own and removed it, still empty, when it
# failed: a claim that finds the day folder gone makes it again and tries once more, a few times at most. When this run makes
# it, a failure of this run removes it too.
final="${day_dir}/${name}.xcarchive"
n=1 remade=0
until mkdir "${final}" 2>/dev/null && claimed=${final}; do
  if [[ ! -d "${day_dir}" && ${remade} -lt 3 ]]; then
    remade=$((remade + 1))
    mkdir -p "${day_dir}"
    day_made=${day_dir}
    continue
  fi
  [[ -e "${final}" || -L "${final}" ]] || { echo "could not claim ${final}" >&2; exit 1; }
  n=$((n + 1))
  final="${day_dir}/${name}-${n}.xcarchive"
done
shopt -s dotglob nullglob
for entry in "${out}"/*; do
  [[ "${entry##*/}" != Info.plist ]] || continue
  mv -n "${entry}" "${final}/"
done
mv -n "${out}/Info.plist" "${final}/"
shopt -u dotglob nullglob
rmdir "${out}" 2>/dev/null || true
[[ ! -e "${out}" && -d "${final}" && -f "${final}/Info.plist" && -d "${final}/Products" ]] || { echo "could not move the archive to ${final}" >&2; exit 1; }
claimed=
echo "archived ${config} build ${build} (icon ${icon}): ${final}"
echo "next: Xcode > Window > Organizer > Archives: Validate App, then Distribute App"

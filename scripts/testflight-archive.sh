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
out="${archives}/${build:0:4}-${build:4:2}-${build:6:2}/VettID-${config}-${build}.xcarchive"

# Any failure from here on removes the archive, so that no unchecked or refused archive is left for the Organizer.
done=0
trap '[[ ${done} -eq 1 ]] || rm -rf "${out}"' EXIT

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
done=1
echo "archived ${config} build ${build} (icon ${icon}): ${out}"
echo "next: Xcode > Window > Organizer > Archives: Validate App, then Distribute App"

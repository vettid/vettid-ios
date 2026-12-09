#!/usr/bin/env bash
# The approvals indicator on a real iPhone (IOS-PLAN §4.12): runs testStagingApprovalsArrival, which unlocks and waits
# on Messages, and starts a member-site sign-in on the staging member service as the test member when the test prints
# "ARRIVAL_READY: yes", so that the "Sign in to <name>?" request arrives while the app is open and in front. The test
# reports the banner, View (with --view or --view-late), that no system notification banner shows with it
# ("ARRIVAL_SYSTEM_BANNER: none|shown", with the looks taken: "ARRIVAL_SYSTEM_BANNER_LOOKS: <n>", their times
# "ARRIVAL_SYSTEM_BANNER_MARKS: <s>,<s>…" and one look's cost "ARRIVAL_SYSTEM_BANNER_COST: <s>"), the indicator, the
# Approvals row's countdown and the indicator after the request expires undecided. A run whose looks took none within 5 s
# of the banner (a system banner shows about 5 s; on a slow iPhone a look may cost too much to come before --view-late's
# tap) fails: it could not have seen one. The test member must already be connected to the member service.
#
#   scripts/staging-arrival-test.sh --device <id> --inputs <file> [--email-from <file>] [--view | --view-late]
#                                   [--expect-system-banner] [--build] [--skip-build] [--keep-result]
#
#   --device <id>        the iPhone (`xcrun devicectl list devices`)
#   --inputs <file>      a private file outside the repository (chmod 600) with VETTID_STAGING_PIN and
#                        VETTID_STAGING_PASSWORD, and VETTID_STAGING_EMAIL unless --email-from names the file that has it
#   --email-from <file>  a private file with the VETTID_STAGING_EMAIL line (only that line is read)
#   --view               the test taps the banner's View about 1 s after it appears instead of waiting the banner out
#   --view-late          the same, about 9.5 s after it appears (the banner closes at 10 s); the request must open.
#                        This holds for a single request with no other notification arriving during its banner: a
#                        second request's system banner may cover View (IOS-PLAN 0.1.95 §4.12)
#   --expect-system-banner  the check's positive control: a system notification banner must be seen with the in-app one
#                        (VETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER=1), for a run against a build that still shows both
#   --build              build the Staging app and the tests first (through scripts/staging-ui-test.sh, whose test is
#                        skipped without inputs)
#   --skip-build         reuse the last build-for-testing (one of --build and --skip-build is required)
#   --keep-result        keep the result bundle, whose screenshots show the banner, the indicator and Approvals
#
# The sign-in costs one of the site's 30 starts per client address per hour; this script starts one and never retries.
# The address never reaches the command line or the output: it goes to the site through a file in a private temporary
# directory, removed however the run ends, and is not handed to the test. The match code is not used. The run takes
# about six minutes (the request is left to expire). It exits non-zero when the test fails, never got ready, or the
# site did not answer the start with 202.
set -euo pipefail

cd "$(dirname "$0")/.."
REPO=$(pwd -P)
HOST=${VETTID_MEMBER_HOST:-member.staging.vettid.org}

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2; exit 2; }

DEVICE="" INPUTS="" EMAIL_FROM="" VIEW=0 EXPECT_SYSTEM=0 BUILD=0 SKIP=0 KEEP=0
need() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || { echo "$1 needs a value (see --help)" >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --device) need "$1" "${2:-}"; DEVICE=${2:-}; shift 2 ;;
    --inputs) need "$1" "${2:-}"; INPUTS=${2:-}; shift 2 ;;
    --email-from) need "$1" "${2:-}"; EMAIL_FROM=${2:-}; shift 2 ;;
    --view) VIEW=1; shift ;;
    --view-late) VIEW=late; shift ;;
    --expect-system-banner) EXPECT_SYSTEM=1; shift ;;
    --build) BUILD=1; shift ;;
    --skip-build) SKIP=1; shift ;;
    --keep-result) KEEP=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done
[[ "${HOST}" =~ ^[a-z0-9.-]+\.staging\.vettid\.org$ ]] || { echo "refusing: VETTID_MEMBER_HOST must be a host name ending in .staging.vettid.org" >&2; exit 1; }
if [[ ${BUILD} -eq 0 && ${SKIP} -eq 0 ]]; then echo "give --build (build first) or --skip-build (reuse the last build)" >&2; exit 2; fi
[[ -n "${DEVICE}" && -n "${INPUTS}" ]] || { echo "--device and --inputs are required" >&2; usage; }

private_file() {
  [[ -f "$1" ]] || { echo "no such input file: $1" >&2; exit 1; }
  local file
  file=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
  if [[ "${file}" == "${REPO}" || "${file}" == "${REPO}/"* ]]; then
    echo "refusing: an input file is inside the repository" >&2; exit 1
  fi
  if (( 8#$(stat -f %Lp "${file}") & 8#077 )); then
    echo "refusing: an input file is readable by others; chmod 600 it" >&2; exit 1
  fi
}
private_file "${INPUTS}"
if [[ -n "${EMAIL_FROM}" ]]; then private_file "${EMAIL_FROM}"; fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/vettid-arrival.XXXXXX")
chmod 700 "${WORK}"
trap 'rm -rf "${WORK}"' EXIT
trap 'exit 130' INT TERM HUP

# The address: one line of a private file, read as data, straight into the request body's file.
email_line() { grep -E '^VETTID_STAGING_EMAIL=' "$1" | head -1 | cut -d= -f2- | tr -d "\"'\r" || true; }
EMAIL=$(email_line "${EMAIL_FROM:-${INPUTS}}")
[[ -n "${EMAIL}" ]] || { echo "no VETTID_STAGING_EMAIL in the inputs (or --email-from)" >&2; exit 1; }
printf '{"email":"%s"}' "${EMAIL}" >"${WORK}/body"
unset EMAIL

if [[ ${BUILD} -eq 1 ]]; then
  echo "== build (Staging)"
  scripts/staging-ui-test.sh --device "${DEVICE}" --test testStagingApprovalsArrival
fi

# The test's inputs: the private file and the option, in a temporary copy.
IN="${WORK}/inputs"
grep -v -E '^(VETTID_STAGING_EMAIL|VETTID_STAGING_ARRIVAL_VIEW|VETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER|VETTID_STAGING_WAIT)=' \
  "${INPUTS}" >"${IN}" || true
if [[ "${VIEW}" != 0 ]]; then printf '\nVETTID_STAGING_ARRIVAL_VIEW=%s\n' "${VIEW}" >>"${IN}"; fi
if [[ ${EXPECT_SYSTEM} -eq 1 ]]; then printf '\nVETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER=1\n' >>"${IN}"; fi
chmod 600 "${IN}"

args=(--device "${DEVICE}" --test testStagingApprovalsArrival --inputs "${IN}" --skip-build)
if [[ ${KEEP} -eq 1 ]]; then args+=(--keep-result); fi

# The test's lines go through a pipe, so that the sign-in starts the moment the phone is ready.
mkfifo "${WORK}/lines"
# From here an interrupt does not stop this script, so that the run ends when the test does (about six minutes), with its
# final lock of the vault. xcodebuild may still cancel the test on the interrupt itself: then the vault stays unlocked;
# lock it by hand.
trap '' INT HUP
scripts/staging-ui-test.sh "${args[@]}" >"${WORK}/lines" 2>&1 &
pid=$!
started=0 start_code=none marks=""
while IFS= read -r line; do
  printf '%s\n' "${line}"
  if [[ "${line}" == ARRIVAL_SYSTEM_BANNER_MARKS:* ]]; then marks=${line#ARRIVAL_SYSTEM_BANNER_MARKS: }; fi
  if [[ ${started} -eq 0 && "${line}" == "ARRIVAL_READY: yes" ]]; then
    started=1
    start_code=$(curl -sS --max-time 30 -c "${WORK}/jar" -X POST -H 'Content-Type: application/json' \
      --data-binary "@${WORK}/body" -o "${WORK}/out" -w '%{http_code}' "https://${HOST}/api/signin/start") || true
    echo "ARRIVAL_SIGNIN_START: ${start_code:-none}"
  fi
done <"${WORK}/lines"
set +e
wait "${pid}"
status=$?
set -e
if [[ ${started} -eq 0 ]]; then echo "the test never got ready; no sign-in was started" >&2; exit 1; fi
if [[ "${start_code}" != 202 ]]; then echo "the sign-in start answered ${start_code:-nothing}, not 202" >&2; exit 1; fi
# A banner that came was looked for within 5 s (the test fails on it too; this keeps the script's own exit honest).
if [[ -n "${marks}" ]] && ! awk -v m="${marks}" 'BEGIN { n = split(m, a, ","); for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9.]+$/ && a[i] + 0 < 5) exit 0; exit 1 }'; then
  echo "no look for a system banner within 5 s of the in-app banner (marks: ${marks})" >&2; exit 1
fi
exit "${status}"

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
#                                   [--test testStagingOwedBanner --item <item>] [--starts <n>] [--gap <s>]
#                                   [--test testStagingPushWake [--settle <s>]] [--wait-batch] [--force]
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
#   --test <test>        testStagingApprovalsArrival (the default) or testStagingOwedBanner, the owed in-app banners
#                        (IOS-PLAN 0.1.96 §4.12), whose scenario --item names (VETTID_STAGING_OWED_ITEM; see the test)
#                        testStagingPushWake: Apple push's wake (PUSH-GATEWAY §6; P-1a, no extension): the test unlocks, allows
#                        notifications if asked, stays in front with the vault open for --settle seconds (10 to 300, default
#                        45) so that the registration and its challenge complete, goes to the home screen, counts the wakes
#                        already in the Notification Center ("PUSH_WAKE_BEFORE: <n>"), waits 35 s so that the app is suspended
#                        ("PUSH_SUSPENDED: 35") and prints "ARRIVAL_READY: yes"; the sign-in then wakes the phone, and the
#                        test watches SpringBoard for 90 s for a new "New activity in VettID" (a banner, or more in the
#                        Notification Center than before): "PUSH_WAKE: shown|none" and "PUSH_WAKE_AFTER: <s>" (fails when none),
#                        and "PUSH_WAKE_FORM: fallback|content" (the fallback text, or the extension's own content; the text
#                        itself is never printed, and a picture of it is attached only with --keep-result).
#                        The app's "Show in notifications" must be on Names and the phone's Show Previews not Never. The
#                        app is then opened again with the vault left open (never locked). Needs a Staging build with Push
#                        on its App ID; the in-app banner does not apply
#                        The phone's Auto-Lock must be Never and the phone unlocked (a banner counts only when it is on screen).
#   --settle <s>         the seconds testStagingPushWake stays in front before the home screen (VETTID_STAGING_PUSH_SETTLE)
#   --agent-dir <dir>    a vettid-agent connector for the second connection's ask (test-only, staging-only): DIR holds
#                        the binary (vettid-agent), its passphrase file (pass, owner-only; the connector refuses one
#                        without at least three of lower-case, upper-case, digits and symbols) and its state (state/).
#                        With --item pair the test's "AGENT_PAIR_LINK: <link>" line is taken out of the output and
#                        handed to "vettid-agent pair" on standard input (never printed); the six-digit code the
#                        connector shows is copied to the test runner's Documents/agent_sas.txt on the iPhone, for the
#                        test to compare before it approves. With --agent-ask the connector asks for access (a tool
#                        call over "vettid-agent mcp" with no session) --agent-gap seconds after the sign-ins start;
#                        "AGENT_ASK: requested|<other>" reports the tool's answer
#   --starts <n>         the sign-ins started at "ARRIVAL_READY: yes" (0 to 4, 0 only with --agent-ask; default 1),
#                        --gap seconds apart (default 0.2). The starts are reported as "ARRIVAL_SIGNIN_START<k>: <code>";
#                        a 429 (the site's limit) stops further starts. The service keeps one pending sign-in per email:
#                        a later start replaces the earlier one
#   --wait-batch         when the last sign-in this script started (for the same --inputs file) is under 10 minutes old,
#                        sleep until 610 s have passed instead of refusing (VAULT-MESSAGING §10.4.1, the 10-minute batch)
#   --force              start although 10 or more sign-ins were started in the last 24 hours (the sign-in ask rate)
#
# Two limits of the vault make a sign-in wake nothing (VAULT-MESSAGING §10.4.1, §14.2), so this script guards both with a
# stamp file of the sign-ins it started (epoch seconds, one per line), kept per --inputs file outside the repository in
# ${XDG_STATE_HOME:-$HOME/.local/state}/vettid-staging/, named from a SHA-256 of that file's path (never the member's data).
# (1) Asks from one connection within 10 minutes of the first form one batch; later ones only update the batch's feed item
# count, which does not wake the app. A start under 600 s after the last is refused, or with --wait-batch waited for.
# (2) At most 10 sign-in asks per connection per 24 hours; past that the ask is suppressed (no feed item, no wake) while the
# site still answers 202. With 10 or more in the last 24 hours the script warns, naming when the oldest leaves the window,
# and refuses without --force. A stamp is added only when a sign-in is started. Stamps of runs made by hand are not known.
#
# Each sign-in costs one of the site's 30 starts per client address per hour; this script starts --starts of them and
# never retries. The vault raises at most 10 sign-in asks per 24 hours from the service's connection (VAULT-MESSAGING
# §10.4.1, a window opened by the first ask); later ones are answered "denied" after a delay and never reach the phone,
# though the start still answers 202. A day's runs that need a sign-in budget for that; --starts 0 --agent-ask does not.
# The address never reaches the command line or the output: it goes to the site through a file in a private temporary
# directory, removed however the run ends, and is not handed to the test. The match code is not used. The run takes
# about six minutes (the request is left to expire). It exits non-zero when the test fails, never got ready, or the
# site did not answer the start with 202.
set -euo pipefail

cd "$(dirname "$0")/.."
REPO=$(pwd -P)
HOST=${VETTID_MEMBER_HOST:-member.staging.vettid.org}

usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2; exit 2; }

DEVICE="" INPUTS="" EMAIL_FROM="" VIEW=0 EXPECT_SYSTEM=0 BUILD=0 SKIP=0 KEEP=0 TEST=testStagingApprovalsArrival SETTLE="" GAP_GIVEN=0 ITEM="" STARTS=1 GAP=0.2 AGENT_DIR="" AGENT_ASK=0 AGENT_GAP=0.2 WAIT_BATCH=0 FORCE=0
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
    --test) need "$1" "${2:-}"; TEST=${2:-}; shift 2 ;;
    --settle) need "$1" "${2:-}"; SETTLE=${2:-}; shift 2 ;;
    --item) need "$1" "${2:-}"; ITEM=${2:-}; shift 2 ;;
    --starts) need "$1" "${2:-}"; STARTS=${2:-}; shift 2 ;;
    --gap) need "$1" "${2:-}"; GAP=${2:-}; GAP_GIVEN=1; shift 2 ;;
    --agent-dir) need "$1" "${2:-}"; AGENT_DIR=${2:-}; shift 2 ;;
    --agent-ask) AGENT_ASK=1; shift ;;
    --agent-gap) need "$1" "${2:-}"; AGENT_GAP=${2:-}; GAP_GIVEN=1; shift 2 ;;
    --wait-batch) WAIT_BATCH=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done
[[ "${HOST}" =~ ^[a-z0-9.-]+\.staging\.vettid\.org$ ]] || { echo "refusing: VETTID_MEMBER_HOST must be a host name ending in .staging.vettid.org" >&2; exit 1; }
if [[ ${BUILD} -eq 0 && ${SKIP} -eq 0 ]]; then echo "give --build (build first) or --skip-build (reuse the last build)" >&2; exit 2; fi
case "${TEST}" in testStagingApprovalsArrival|testStagingOwedBanner|testStagingOwedCheck|testStagingPushWake) ;; *) echo "--test: testStagingApprovalsArrival, testStagingOwedBanner, testStagingOwedCheck or testStagingPushWake" >&2; exit 2 ;; esac
if [[ -n "${SETTLE}" ]]; then
  [[ "${TEST}" == testStagingPushWake ]] || { echo "--settle only goes with --test testStagingPushWake" >&2; exit 2; }
  if ! [[ "${SETTLE}" =~ ^[0-9]{2,3}$ ]] || (( 10#${SETTLE} < 10 || 10#${SETTLE} > 300 )); then
    echo "--settle must be 10 to 300 seconds" >&2; exit 2
  fi
  SETTLE=$((10#${SETTLE}))
fi
[[ "${STARTS}" =~ ^[0-4]$ ]] || { echo "--starts must be 0 to 4" >&2; exit 2; }
if [[ ${STARTS} -eq 0 && ${AGENT_ASK} -eq 0 ]]; then echo "--starts 0 needs --agent-ask (the agent's ask alone)" >&2; exit 2; fi
[[ "${GAP}" =~ ^[0-9]{1,2}(\.[0-9]{1,2})?$ ]] || { echo "--gap must be seconds (0 to 99.99)" >&2; exit 2; }
[[ "${AGENT_GAP}" =~ ^[0-9]{1,2}(\.[0-9]{1,2})?$ ]] || { echo "--agent-gap must be seconds (0 to 99.99)" >&2; exit 2; }
if [[ ( ${AGENT_ASK} -eq 1 || "${ITEM}" == pair ) && ! -x "${AGENT_DIR}/vettid-agent" ]]; then
  echo "--agent-ask and --item pair need --agent-dir with the vettid-agent binary" >&2; exit 2
fi
if [[ "${TEST}" == testStagingPushWake ]]; then
  if [[ "${VIEW}" != 0 || ${EXPECT_SYSTEM} -eq 1 || -n "${ITEM}" || -n "${AGENT_DIR}" || ${AGENT_ASK} -eq 1 || ${STARTS} -ne 1 || ${GAP_GIVEN} -eq 1 ]]; then
    echo "--test testStagingPushWake takes none of --view, --view-late, --expect-system-banner, --item, --agent-dir, --agent-ask, --gap, --agent-gap and no --starts but 1" >&2; exit 2
  fi
fi
[[ "${ITEM}" =~ ^[a-z_]*$ ]] || { echo "--item: lower-case letters and _ only" >&2; exit 2; }
# Under a due check the vault holds and pauses agents (VAULT-MESSAGING §3.6): an agent's ask cannot wait under it.
# One start: more spend the vault's 10 sign-in asks a day, and two could wait at once.
if [[ "${TEST}" == testStagingOwedCheck && "${ITEM}" != restore && ${STARTS} -ne 1 ]]; then
  echo "--starts must be 1 for testStagingOwedCheck" >&2; exit 2
fi
if [[ "${TEST}" == testStagingOwedCheck && ${AGENT_ASK} -eq 1 ]]; then
  echo "--agent-ask does not apply to testStagingOwedCheck: the vault pauses agents while the check is due" >&2; exit 2
fi
if [[ "${TEST}" == testStagingOwedBanner && -z "${ITEM}" ]]; then echo "--test testStagingOwedBanner needs --item" >&2; exit 2; fi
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

# The vault's batch and rate limits on sign-in asks (VAULT-MESSAGING §10.4.1): see the usage. Only runs that start a sign-in.
STAMPS=""
case "${ITEM}" in settings|open|pair|unpair|restore|system_look|system_look_ts) ;; *)
  if [[ ${STARTS} -gt 0 ]]; then
    ABS_INPUTS=$(cd "$(dirname "${INPUTS}")" && pwd -P)/$(basename "${INPUTS}")
    STAMP_DIR=${XDG_STATE_HOME:-${HOME}/.local/state}/vettid-staging
    mkdir -p "${STAMP_DIR}"; chmod 700 "${STAMP_DIR}"
    STAMPS="${STAMP_DIR}/signins-$(printf '%s' "${ABS_INPUTS}" | shasum -a 256 | cut -c1-32)"
    touch "${STAMPS}"; chmod 600 "${STAMPS}"
    now=$(date +%s)
    last=$(grep -E '^[0-9]+$' "${STAMPS}" | sort -n | tail -1 || true)
    if [[ -n "${last}" ]] && (( now - last < 600 )); then
      if [[ ${WAIT_BATCH} -eq 1 ]]; then
        echo "the last sign-in was $((now - last)) s ago: waiting $((610 - (now - last))) s so that this one is not in its 10-minute batch (VAULT-MESSAGING §10.4.1)" >&2
        sleep $((610 - (now - last)))
        now=$(date +%s)
      else
        echo "refusing: the last sign-in was $((now - last)) s ago; asks within 10 minutes of the first form one batch that only updates its count and wakes nothing (VAULT-MESSAGING §10.4.1, §14.2). Wait $((600 - (now - last))) s, or use --wait-batch" >&2
        exit 1
      fi
    fi
    recent=$(grep -E '^[0-9]+$' "${STAMPS}" | awk -v n="${now}" '$1 > n - 86400' | sort -n || true)
    if [[ -n "${recent}" ]] && (( $(printf '%s\n' "${recent}" | wc -l) >= 10 )); then
      oldest=$(printf '%s\n' "${recent}" | head -1)
      echo "warning: $(printf '%s\n' "${recent}" | wc -l | tr -d ' ') sign-ins in the last 24 hours; the vault answers at most 10 sign-in asks per connection per 24 hours and suppresses the rest, with no wake (VAULT-MESSAGING §10.4.1). The oldest leaves the window at $(date -r $((oldest + 86400)) '+%Y-%m-%d %H:%M:%S %Z')" >&2
      if [[ ${FORCE} -eq 0 ]]; then echo "refusing; use --force to start anyway" >&2; exit 1; fi
    fi
  fi ;;
esac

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
  scripts/staging-ui-test.sh --device "${DEVICE}" --test "${TEST}"
fi

# The test's inputs: the private file and the option, in a temporary copy.
IN="${WORK}/inputs"
grep -v -E '^(VETTID_STAGING_EMAIL|VETTID_STAGING_ARRIVAL_VIEW|VETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER|VETTID_STAGING_WAIT|VETTID_STAGING_OWED_ITEM|VETTID_STAGING_OWED_ASKS|VETTID_STAGING_PUSH_SETTLE)=' \
  "${INPUTS}" >"${IN}" || true
if [[ "${VIEW}" != 0 ]]; then printf '\nVETTID_STAGING_ARRIVAL_VIEW=%s\n' "${VIEW}" >>"${IN}"; fi
if [[ ${EXPECT_SYSTEM} -eq 1 ]]; then printf '\nVETTID_STAGING_ARRIVAL_EXPECT_SYSTEM_BANNER=1\n' >>"${IN}"; fi
if [[ -n "${SETTLE}" ]]; then printf '\nVETTID_STAGING_PUSH_SETTLE=%s\n' "${SETTLE}" >>"${IN}"; fi
if [[ -n "${ITEM}" ]]; then printf '\nVETTID_STAGING_OWED_ITEM=%s\n' "${ITEM}" >>"${IN}"; fi
# The owner-check test counts one banner per waiting ask: the sign-ins leave one (a later start replaces the earlier).
if [[ "${TEST}" == testStagingOwedCheck ]]; then
  printf '\nVETTID_STAGING_OWED_ASKS=1\n' >>"${IN}"
fi
chmod 600 "${IN}"

args=(--device "${DEVICE}" --test "${TEST}" --inputs "${IN}" --skip-build)
if [[ ${KEEP} -eq 1 ]]; then args+=(--keep-result); fi

# The test's lines go through a pipe, so that the sign-in starts the moment the phone is ready.
mkfifo "${WORK}/lines"
# From here an interrupt does not stop this script, so that the run ends when the test does (about six minutes; the
# push wake test about three), with its final lock of the vault (not the push wake test, which leaves the vault open).
# xcodebuild may still cancel the test on the interrupt itself: then the vault stays unlocked; lock it by hand.
trap '' INT HUP
PAIR_LOG="${WORK}/pair.log"
# Set for every run: it only lets an AGENT_PAIR_LINK line through to this script, which never prints it.
VETTID_ARRIVAL_PAIR=1 scripts/staging-ui-test.sh "${args[@]}" >"${WORK}/lines" 2>&1 &
pid=$!
started=0 start_code=none marks="" count=0 limited=0
# One sign-in start; a 429 (the site's limit) stops the later ones. The first start's answer is the one checked at the end.
start_one() {
  count=$((count + 1))
  if [[ -n "${STAMPS}" ]]; then date +%s >>"${STAMPS}"; fi
  local code
  code=$(curl -sS --max-time 30 -c "${WORK}/jar${count}" -X POST -H 'Content-Type: application/json' \
    --data-binary "@${WORK}/body" -o "${WORK}/out${count}" -w '%{http_code}' "https://${HOST}/api/signin/start") || true
  if [[ ${count} -eq 1 ]]; then start_code=${code}; echo "ARRIVAL_SIGNIN_START: ${code:-none}"; fi
  echo "ARRIVAL_SIGNIN_START${count}: ${code:-none}"
  echo "ARRIVAL_SIGNIN_START${count}_EPOCH: $(perl -MTime::HiRes=time -e 'printf "%.1f", time')"
  if [[ "${code}" == 429 ]]; then limited=1; echo "the site's sign-in limit (429): no more starts" >&2; fi
}
# The agent's pairing: the link to its standard input, its six-digit code to the test runner on the iPhone.
agent_pair() {
  local link=$1
  mkdir -p "${AGENT_DIR}/state"; chmod 700 "${AGENT_DIR}" "${AGENT_DIR}/state"
  # The connector's log stays in the work folder, removed when the script ends.
  : >"${PAIR_LOG}"; chmod 600 "${PAIR_LOG}"
  # The connector's standard error, line by line: its six-digit code goes only to the test runner (through a file removed
  # at once); every other line is kept with each digit masked.
  ( set +e
    printf '%s\n' "${link}" | "${AGENT_DIR}/vettid-agent" pair --state-dir "${AGENT_DIR}/state" --passphrase \
      --passphrase-file "${AGENT_DIR}/pass" --label "iOS staging test agent" 2>&1 >/dev/null |
    while IFS= read -r l; do
      if [[ "${l}" =~ same\ code:\ ([0-9]{3})\ ([0-9]{3}) ]]; then
        printf '%s' "${BASH_REMATCH[1]}${BASH_REMATCH[2]}" >"${WORK}/agent_sas.txt"
        if xcrun devicectl device copy to --device "${DEVICE}" --source "${WORK}/agent_sas.txt" \
          --destination Documents/agent_sas.txt --domain-type appDataContainer \
          --domain-identifier com.vettid.app.staging.uitests.xctrunner >/dev/null 2>&1; then
          echo "SAS sent to the runner" >>"${PAIR_LOG}"
        else
          echo "SAS copy to the runner failed" >>"${PAIR_LOG}"
        fi
        rm -f "${WORK}/agent_sas.txt"
      else
        printf '%s\n' "${l}" | tr '0-9' '#' >>"${PAIR_LOG}"
      fi
    done
    echo "exit ${PIPESTATUS[1]}" >>"${PAIR_LOG}" ) </dev/null &
}
# The agent's ask for access: one tool call with no session.
agent_ask() {
  local init='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"ios-staging-test","version":"1"}}}'
  local note='{"jsonrpc":"2.0","method":"notifications/initialized"}'
  local call='{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"leash.list_available","arguments":{}}}'
  ( set +e
    { printf '%s\n%s\n' "${init}" "${note}"; sleep 0.5; printf '%s\n' "${call}"; sleep 30; } |
      "${AGENT_DIR}/vettid-agent" mcp --state-dir "${AGENT_DIR}/state" --passphrase-file "${AGENT_DIR}/pass" \
        >"${WORK}/mcp.out" 2>"${WORK}/mcp.err"
    if grep -q 'needs access to your vault' "${WORK}/mcp.out"; then echo "AGENT_ASK: requested"
    elif grep -q -i 'did not answer' "${WORK}/mcp.out"; then echo "AGENT_ASK: no_answer"
    elif grep -q -i 'access was requested\|already' "${WORK}/mcp.out"; then echo "AGENT_ASK: already"
    elif grep -q -i 'wait\|too recent\|later' "${WORK}/mcp.out"; then echo "AGENT_ASK: waiting"
    else echo "AGENT_ASK: other"; fi ) &
  echo "AGENT_ASK_EPOCH: $(perl -MTime::HiRes=time -e 'printf "%.1f", time')"
}
while IFS= read -r line; do
  if [[ "${line}" == *AGENT_PAIR_LINK:* ]]; then
    # Never printed: straight to the connector.
    if [[ "${ITEM}" == pair ]]; then agent_pair "${line##*AGENT_PAIR_LINK: }"; echo "AGENT_PAIR_LINK: taken"; fi
    continue
  fi
  printf '%s\n' "${line}"
  if [[ "${line}" == ARRIVAL_SYSTEM_BANNER_MARKS:* ]]; then marks=${line#ARRIVAL_SYSTEM_BANNER_MARKS: }; fi
  if [[ ${started} -eq 0 && "${line}" == "ARRIVAL_READY: yes" ]]; then
    started=1
    for ((k = 1; k <= STARTS && limited == 0; k++)); do
      if [[ ${k} -gt 1 ]]; then sleep "${GAP}"; fi
      start_one
    done
    if [[ ${AGENT_ASK} -eq 1 ]]; then sleep "${AGENT_GAP}"; agent_ask; fi
  fi
done <"${WORK}/lines"
set +e
wait "${pid}"
status=$?
set -e
# The connector's jobs get 60 s more, then are stopped (an interrupt no longer reaches them).
for ((k = 0; k < 60; k++)); do [[ -z "$(jobs -rp)" ]] && break; sleep 1; done
if [[ -n "$(jobs -rp)" ]]; then
  for j in $(jobs -rp); do pkill -P "${j}" 2>/dev/null || true; kill "${j}" 2>/dev/null || true; done
  echo "AGENT_JOBS: timeout"
fi
wait || true
# Only when the pairing failed: the connector's exit status and how many lines it wrote, never their text (a line may
# hold a code or part of the link).
if [[ "${ITEM}" == pair && -f "${PAIR_LOG}" ]] && ! grep -q '^exit 0$' "${PAIR_LOG}"; then
  echo "AGENT_PAIR_EXIT: $(grep -E -o '^exit [0-9]+$' "${PAIR_LOG}" | tail -1 | cut -d' ' -f2 || true)"
  echo "AGENT_PAIR_LOG_LINES: $(wc -l <"${PAIR_LOG}" | tr -d ' ')"
fi
# The owed test's settings, open, pair, unpair, restore, system_look and system_look_ts items start no sign-in.
if [[ "${ITEM}" == settings || "${ITEM}" == open || "${ITEM}" == pair || "${ITEM}" == unpair || "${ITEM}" == restore || "${ITEM}" == system_look || "${ITEM}" == system_look_ts ]]; then exit "${status}"; fi
if [[ ${started} -eq 0 ]]; then echo "the test never got ready; no sign-in was started" >&2; exit 1; fi
if [[ ${limited} -eq 1 ]]; then echo "a start met the site's limit (429)" >&2; exit 1; fi
if [[ ${STARTS} -gt 0 && "${start_code}" != 202 ]]; then echo "the sign-in start answered ${start_code:-nothing}, not 202" >&2; exit 1; fi
# A banner that came was looked for within 5 s (the test fails on it too; this keeps the script's own exit honest).
if [[ -n "${marks}" ]] && ! awk -v m="${marks}" 'BEGIN { n = split(m, a, ","); for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9.]+$/ && a[i] + 0 < 5) exit 0; exit 1 }'; then
  echo "no look for a system banner within 5 s of the in-app banner (marks: ${marks})" >&2; exit 1
fi
exit "${status}"

#!/usr/bin/env bash
#
# check-push-ci.sh - Heartbeat for the push-triggered CI path
#
# README.md's Testing section claims the three suites run "on every push to
# main (via the skills-validate Argo WorkflowTemplate, which triggers on push
# through the Forgejo webhook sensor)". Until now nothing checked that claim:
# the webhook path (eventsource -> JetStream -> sensor -> workflow submit) has
# no health signal of its own. The sensor's liveness probe only proves the
# process is up, not that events flow — its pod passed healthz for over two
# weeks (2026-08-29..09-16) with a wedged JetStream connection while every
# push landed unvalidated, the same failure class as the 2026-08-18 telemetry
# blackout. This script turns the README's claim into a checked invariant:
#
#   The newest pushable commit on origin/main must carry the
#   skills-validation Forgejo commit status, which only a sensor-submitted
#   run posts. Fallback: the workflow named for that exact SHA still exists
#   in the ardenone-cluster ci namespace.
#
# Why the commit status is the primary evidence (2026-10-10, declarative-
# config bead declarat-485a01f6): the former controller's retentionPolicy
# count cap (completed/failed 20) deletes terminal workflows within about an
# hour whatever the template's 7-day TTL, so judging by the live workflow
# alone failed 334 of 336 scheduled runs in a week while every push was
# delivered. The sensor passes the pushed SHA (body.after) as the
# workflow's commit-sha argument; skills-validate posts the status on that
# SHA before it clones (state pending) and again from its exit handler
# (success/failure/error). Any state proves delivery — the state itself is
# the skills verdict, reported here but not judged.
#
# Matching rules:
#   - Commit status: the context posted by the ported WorkflowTemplate on the
#     reference commit's full SHA. Manual runs post no status (they have no
#     commit-sha), so they cannot silence this check.
#   - Fallback workflow: the sensor submits metadata.name "skills-" plus
#     the full pushed SHA. Require that exact name and a creation time at or
#     after the reference commit's committer date; manual and other-SHA runs
#     cannot silence this check. The grace window covers delivery latency,
#     not clock skew.
#   - The reference commit skips the tip while its author is "Argo Workflows
#     CI", mirroring the sensor's own filter
#     (body.head_commit.author.name != "Argo Workflows CI"): those pushes get
#     no workflow by design, and counting them would false-alarm.
#
# Usage:
#   scripts/check-push-ci.sh [--grace-minutes N] [--help]
#
# Options:
#   --grace-minutes N  Judge only pushes older than N minutes (default 15).
#                      A younger push may legitimately have no workflow yet —
#                      the webhook is delivered asynchronously.
#
# Environment:
#   SKILLS_CI_KUBECTL_SERVER  kubectl --server endpoint for ardenone-cluster
#                             (default: http://traefik-ardenone-cluster:8001 — the
#                             credential-free read-only proxy)
#   SKILLS_CI_FORGEJO_API     Forgejo API base (default
#                             https://git.ardenone.com/api/v1)
#   SKILLS_CI_FORGEJO_REPO    owner/repo for the status lookup (default
#                             jedarden/jeds-curated-skills)
#   FORGEJO_TOKEN             API token (the CronWorkflow sets it); when
#                             unset, the local git credential store is asked
#                             for the API host. The token goes to curl on
#                             stdin, never in argv, and is never printed.
#
# Exit codes:
#   0  Verified — the reference commit carries the skills-validation
#      status, or (fallback) its sensor-submitted workflow was
#      created at or after its committer date
#   1  Heartbeat FAILURE — the reference push is older than the grace window,
#      the status API answered with no skills-validation status for it,
#      and no matching workflow exists; the push-triggered CI path is dead
#      and pushes are landing unvalidated. Alert (file a bead / fail the
#      timer unit) on this code and no other.
#   2  Environmental — cannot judge: not a git repo, no origin/main, fetch
#      failed, kubectl/jq/curl unusable, the workflow query failed, or the
#      status API was unreadable and the fallback did not verify. Not a CI
#      alarm.
#   3  Too recent — the reference push is younger than the grace window; a
#      workflow may still be in flight. Re-run later; not an alarm.
#
# Cost note: the status lookup is one API call. The fallback runs only when
# it finds nothing. It selects this pipeline's workflows server-side, then
# checks the exact SHA-bearing name client-side.
#
# Deliberately NOT part of the pre-commit hook or the skills-validate
# template itself: it needs network and the cluster, and wiring the check
# into the pipeline it monitors would not catch that pipeline's death.

set -uo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m'

GRACE_MINUTES=15
KUBECTL_SERVER="${SKILLS_CI_KUBECTL_SERVER:-http://traefik-ardenone-cluster:8001}"
# The sensor drops pushes whose head commit author is this name (see the
# ci-generic-sensor.yml filter) — they never get a workflow.
CI_AUTHOR="Argo Workflows CI"
# The ported sensor appends the full pushed SHA to metadata.name.
SENSOR_WORKFLOW_NAME_PREFIX="skills-"
# How far down origin/main to walk looking for a non-CI-authored tip.
LOG_WALK_LIMIT=50
FORGEJO_API="${SKILLS_CI_FORGEJO_API:-https://git.ardenone.com/api/v1}"
FORGEJO_REPO="${SKILLS_CI_FORGEJO_REPO:-jedarden/jeds-curated-skills}"
# Context from declarative-config k8s/ardenone-cluster/ci/jeds-curated-skills-ci-workflowtemplate.yml.
STATUS_CONTEXT="iad-ci/skills-validate" # Historical context retained by the ported reporter.

usage() {
  # Print the leading comment block: every "#" line after the shebang, up
  # to the first non-comment line. Counting lines (sed -n '2,60p') rots
  # every time the header is edited.
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die_usage() {
  echo -e "${RED}Error: $1${NC}" >&2
  echo "Usage: scripts/check-push-ci.sh [--grace-minutes N]" >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --grace-minutes)
      [[ $# -ge 2 ]] || die_usage "--grace-minutes needs a value"
      GRACE_MINUTES="$2"
      shift 2
      ;;
    --grace-minutes=*)
      GRACE_MINUTES="${1#*=}"
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      die_usage "unknown option '$1'"
      ;;
  esac
done

case "$GRACE_MINUTES" in
  ''|*[!0-9]*) die_usage "--grace-minutes must be a non-negative integer" ;;
esac

for tool in git jq kubectl curl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo -e "${RED}Error: required tool '$tool' not found on PATH${NC}" >&2
    exit 2
  fi
done

# --- reference commit: newest pushable commit on origin/main -----------------

if ! git rev-parse --verify --quiet 'origin/main^{commit}' >/dev/null 2>&1; then
  echo -e "${RED}Error: no origin/main here — run from a clone of the repo${NC}" >&2
  exit 2
fi

# origin/main must be fresh or the reference commit goes stale and a months-
# old workflow satisfies the check forever. A failed fetch is an environmental
# problem (this box offline), not evidence the CI path died.
if ! git fetch --quiet origin; then
  echo -e "${RED}Error: git fetch origin failed — cannot refresh origin/main${NC}" >&2
  exit 2
fi

# Walk newest-first past any CI-authored tip (mirrors the sensor filter).
ref_sha="" ref_epoch="" ref_author=""
while IFS=$'\t' read -r sha epoch author; do
  if [[ "$author" != "$CI_AUTHOR" ]]; then
    ref_sha="$sha" ref_epoch="$epoch" ref_author="$author"
    break
  fi
done < <(git log origin/main --max-count="$LOG_WALK_LIMIT" --format='%H%x09%ct%x09%an')

if [[ -z "$ref_sha" ]]; then
  echo -e "${RED}Error: no non-CI-authored commit in the last $LOG_WALK_LIMIT on origin/main${NC}" >&2
  exit 2
fi

ref_iso="$(date -u -d "@$ref_epoch" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$ref_epoch" '+%Y-%m-%dT%H:%M:%SZ')"
echo "Reference commit: ${ref_sha:0:12} by $ref_author at $ref_iso"

# --- grace window -------------------------------------------------------------

now_epoch="$(date +%s)"
age_seconds=$((now_epoch - ref_epoch))
age_minutes=$((age_seconds / 60))
if (( age_seconds < GRACE_MINUTES * 60 )); then
  echo -e "${YELLOW}Push is $age_minutes minute(s) old, within the $GRACE_MINUTES-minute grace window.${NC}"
  echo "A workflow may still be in flight — not judgeable yet. Re-run later."
  exit 3
fi

# --- durable evidence: the commit status on the reference SHA ----------------

# Token for the API: the environment first (the CronWorkflow), else the local
# git credential store for the API host. Printed only into the pipe below.
forgejo_token() {
  if [[ -n "${FORGEJO_TOKEN:-}" ]]; then
    printf '%s' "$FORGEJO_TOKEN"
    return 0
  fi
  local host="${FORGEJO_API#*://}"
  host="${host%%/*}"
  printf 'protocol=https\nhost=%s\n\n' "$host" |
    GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null |
    sed -n 's/^password=//p'
}

# GET $1 into file $2, printing the HTTP status code. The Authorization
# header reaches curl on stdin (-H @-) so the token never appears in argv.
forgejo_get() {
  local tok
  tok="$(forgejo_token)"
  if [[ -n "$tok" ]]; then
    printf 'Authorization: token %s\n' "$tok" |
      curl -sS -m 30 -H @- -o "$2" -w '%{http_code}' "$1"
  else
    curl -sS -m 30 -o "$2" -w '%{http_code}' "$1"
  fi
}

work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/push-ci-check.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

# status_lookup: "ok" when the API answered with a status list (whether or
# not it holds our context), "unavailable" otherwise. Only an "ok" lookup
# that found nothing may contribute to an alarm.
status_lookup="unavailable"
status_url="$FORGEJO_API/repos/$FORGEJO_REPO/commits/$ref_sha/statuses?limit=50"
status_code="$(forgejo_get "$status_url" "$work_tmp/statuses.json" 2>"$work_tmp/statuses.err")"
status_rc=$?
if (( status_rc == 0 )) && [[ "$status_code" == 200 ]]; then
  # Newest status of our context: state, target_url (two lines), or nothing.
  # Forgejo's response names the state "status" (the request body calls it
  # "state"); accept either.
  if status_data="$(jq -r --arg ctx "$STATUS_CONTEXT" '
      if type != "array" then error("not a status list") else . end
      | [.[] | select(.context == $ctx)]
      | sort_by(.id // 0)
      | last
      | if . == null then empty else (.status // .state // ""), (.target_url // "") end
    ' "$work_tmp/statuses.json" 2>/dev/null)"; then
    status_lookup="ok"
  fi
fi

if [[ "$status_lookup" == ok && -n "$status_data" ]]; then
  mapfile -t status_fields <<< "$status_data"
  status_state="${status_fields[0]:-}"
  status_target="${status_fields[1]:-}"
  echo -e "${GREEN}✓ Push-CI heartbeat verified${NC}"
  echo "  commit status $STATUS_CONTEXT on ${ref_sha:0:12}: ${status_state:-unknown}"
  [[ -n "$status_target" ]] && echo "  run: $status_target"
  case "$status_state" in
    failure|error)
      echo -e "${YELLOW}  The push was delivered and validated, but validation is red ($status_state)."
      echo -e "  That is the skills suites' verdict, not a delivery failure.${NC}"
      ;;
  esac
  exit 0
fi

if [[ "$status_lookup" == ok ]]; then
  echo "No $STATUS_CONTEXT commit status on ${ref_sha:0:12}; checking live workflows."
else
  echo -e "${YELLOW}Commit-status lookup unavailable (curl exit $status_rc, HTTP ${status_code:-none}); checking live workflows.${NC}"
fi

# --- fallback: query ardenone-cluster ci for the exact push workflow ----------

# The proxy offers no server-side name filter. The sensor sets a pipeline
# label, so limit the listing before matching the exact workflow name.
wf_tmp="$work_tmp/workflows.json"
# --request-timeout bounds the listing so a hung proxy cannot hang a timer.
if ! kubectl --server="$KUBECTL_SERVER" --request-timeout=60s get workflows \
    -n ci -l ci.ardenone.com/pipeline=jeds-curated-skills-ci -o json >"$wf_tmp"; then
  echo -e "${RED}Error: kubectl query against $KUBECTL_SERVER failed — cannot judge${NC}" >&2
  exit 2
fi

# Exact sensor-submitted workflow as name, ISO time, epoch, plus a count.
# fromdateiso8601 accepts exactly the RFC3339 "Z" shape the API server
# emits; fractional seconds (which the API server occasionally stamps)
# would break both the parse and the string sort, so they are stripped
# first. Captured with error handling on purpose: a jq failure must be
# environmental (exit 2), not a fall-through into an empty array that a
# later unbound-variable death would report as exit 1 — a heartbeat alarm.
wf_data="$(jq -r --arg name "${SENSOR_WORKFLOW_NAME_PREFIX}${ref_sha}" '
  [.items[]
   | select((.metadata.name // "") == $name)
   | {name: .metadata.name,
      created: (.metadata.creationTimestamp | sub("\\.[0-9]+Z$"; "Z"))}]
  | sort_by(.created | fromdateiso8601)
  | {total: length, last: last}
  | .total,
    (if .last == null then "" else .last.name end),
    (if .last == null then "" else .last.created end),
    (if .last == null then "" else (.last.created | fromdateiso8601) end)
' "$wf_tmp")" || {
  echo -e "${RED}Error: parsing the workflow listing failed — cannot judge${NC}" >&2
  exit 2
}
# Command substitution strips trailing newlines, so when the newest-workflow
# fields are empty (total 0) the four-line output collapses to one line and
# the array is shorter than 4 — every index after [0] must default via :-.
# A total that is not a number means the listing or the parse is malformed:
# that is environmental (exit 2), NOT a heartbeat alarm (exit 1).
mapfile -t last_wf <<< "$wf_data"
wf_total="${last_wf[0]:-}"
if [[ ! "$wf_total" =~ ^[0-9]+$ ]]; then
  echo -e "${RED}Error: unexpected workflow-listing parse (total='$wf_total') — cannot judge${NC}" >&2
  exit 2
fi

# A missing workflow is only an alarm when the status API answered "no
# status" too; with the durable evidence unreadable it cannot be judged.
not_judgeable() {
  echo -e "${RED}Error: no live sensor workflow verifies ${ref_sha:0:12} and the${NC}" >&2
  echo -e "${RED}commit-status lookup was unavailable — cannot judge${NC}" >&2
  exit 2
}

if (( wf_total == 0 )); then
  [[ "$status_lookup" == ok ]] || not_judgeable
  echo -e "${RED}No $STATUS_CONTEXT commit status on ${ref_sha:0:12} and no sensor-submitted '${SENSOR_WORKFLOW_NAME_PREFIX}${ref_sha}' workflow is on record in ardenone-cluster ci${NC}."
  echo -e "${RED}✗ Push-CI heartbeat FAILED:${NC} the webhook trigger path has delivered"
  echo -e "nothing the cluster still lists (the listing covers the cluster's"
  echo -e "workflow retention window). Check the Forgejo webhook for this repo,"
  echo -e "then the eventsource and sensor in declarative-config"
  echo -e "k8s/ardenone-cluster/argo-events/."
  exit 1
fi

last_name="${last_wf[1]:-}"
last_iso="${last_wf[2]:-}"
last_epoch="${last_wf[3]:-}"
if [[ ! "$last_epoch" =~ ^[0-9]+$ ]]; then
  echo -e "${RED}Error: newest workflow has an unparseable creation time — cannot judge${NC}" >&2
  exit 2
fi

if (( last_epoch >= ref_epoch )); then
  echo -e "${GREEN}✓ Push-CI heartbeat verified${NC}"
  echo "  newest sensor workflow: $last_name created $last_iso"
  echo "  (at/after reference commit $ref_iso)"
  exit 0
fi

[[ "$status_lookup" == ok ]] || not_judgeable
echo -e "${RED}✗ Push-CI heartbeat FAILED${NC}"
echo "  reference commit : ${ref_sha:0:12} at $ref_iso (author $ref_author)"
echo "  commit status    : no $STATUS_CONTEXT"
echo "  newest workflow  : $last_name at $last_iso — BEFORE the push"
echo "  sensor-submitted workflows on record: $wf_total"
echo ""
echo "The push-triggered CI path did not deliver a workflow for the newest push:"
echo "pushes are landing unvalidated while the README claims push CI. Check the"
echo "sensor pod and eventbus in declarative-config k8s/ardenone-cluster/argo-events/."
exit 1

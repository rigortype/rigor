#!/usr/bin/env bash
# Mark a reviewed head ready, wait for its full CI, then hand the PR to
# bin/land-pr. No model in the loop: the coordinator reviews, this lands.
#   land-when-green.sh PR SHA     SHA is the full reviewed head
#
# A Draft PR's CI is the light gate, which leaves "CI required" SKIPPED, so
# the full run starts only at `gh pr ready` (contribution-flow.md § "Landing
# a pull request"). This reads the head first and stops before touching the
# PR when it cannot (exit 1) or the head moved (exit 3); then it marks the PR
# ready.
#
# Right after a push `gh pr view` can still answer with the pre-push head, and
# reading that as a move cost two landings (#3132, #3141). So the first read
# waits for SHA, for up to LAND_HEAD_WAIT_SECONDS (default 60), and stops at
# once only for the head that makes landing SHA wrong: a commit this clone has
# that SHA is an ancestor of, pushed on top of the reviewed head. It cannot
# instead wait only on a head SHA is ahead of: `bin/lane-push` rebases onto
# origin/master before it pushes, so the head it replaces is usually no
# ancestor of SHA either. Every other head is waited out and then read as a
# move, which costs the window on a head that really moved elsewhere and lands
# nothing: `gh pr ready` is reached only once the head reads as SHA. It then
# polls once per 30s, for up to LAND_WAIT_MINUTES (default 60), the
# newest "CI required" check run on SHA through bin/ci-required, the rule
# bin/land-pr reads. It stops without landing when the head moved (exit 3),
# that check failed (exit 4) or the wait ran out (exit 5). SKIPPED and
# CANCELLED keep it waiting: they are the draft's run until the full run's
# check appears.
#
# Once it passes, the advisory jobs of that same run are read before landing.
# They stay green when they warn, run only in the full run, and are not among
# "CI required"'s needs, so it can pass before they finish: a job still going
# keeps this waiting. It stops with exit 6 and the run's link when "Engine
# allocations (advisory)" warns that the PR passes `pr_allocations_pct`, when
# "Acceptance gates (cold analysis)" warns that the type_of shadow failed, when
# "Mastodon diagnostics (advisory)" warns that a diagnostic row changed, and
# whenever one of them has no verdict: missing from the run, ending other than
# success or skipped, unreadable, or still pending when the wait runs out. The
# cumulative "Release gate allocations" warning is not a hold. A rerun leaves the
# earlier attempt's check runs in the suite, so a job's verdict is its newest one
# (the highest id, the rule bin/ci-required applies), while a warning on any of
# them that ran still holds. Read the job
# summary, and land by hand with bin/land-pr if the warning is answered or
# accepted (contribution-flow.md step 3).
#
# After exit 4, 5 or 6 the PR stays ready: every fix push then starts a full
# run, and `gh pr ready --undo` does not cancel a full run already going.
# Run it in the background with its output in a log; bin/land-pr's own exit
# status follows.
set -uo pipefail

[[ $# -eq 2 ]] || { echo "usage: land-when-green.sh PR SHA" >&2; exit 2; }
pr="$1" sha="$2"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$REPO" || exit 1

# The advisory job names (ci.yml) and the warning titles that hold (an exact
# title, then a title prefix); spec/tool/land_when_green_spec.rb pins each to
# its source.
ALLOC_JOB="Engine allocations (advisory)"
SHADOW_JOB="Acceptance gates (cold analysis)"
MASTODON_JOB="Mastodon diagnostics (advisory)"
ALLOC_TITLE="Engine allocations"
MASTODON_TITLE="Mastodon diagnostics"
SHADOW_TITLE_PREFIX="type_of shadow"

head_of() {
  gh pr view "$pr" --json headRefOid -q .headRefOid
}

# Whether annotation title $1 holds the landing.
holding_title() {
  [[ "$1" == "$ALLOC_TITLE" || "$1" == "$MASTODON_TITLE" || "$1" == "$SHADOW_TITLE_PREFIX"* ]]
}

# Read the advisory jobs of check suite $1. Print one line per reason to hold;
# return 0 clear, 1 unreadable, 2 a job still pending, 3 hold.
advisory_state() {
  local rows job row_suite id status conclusion url name pending=0 hold=0 titles title
  local newest newest_status newest_conclusion newest_url
  rows="$(gh api --paginate "repos/rigortype/rigor/commits/$sha/check-runs?filter=all&per_page=100" \
    --jq '.check_runs[] | "\(.check_suite.id)\t\(.id)\t\(.status)\t\(.conclusion)\t\(.html_url)\t\(.name)"')" ||
    return 1
  for job in "$ALLOC_JOB" "$SHADOW_JOB" "$MASTODON_JOB"; do
    newest=0
    while IFS=$'\t' read -r row_suite id status conclusion url name; do
      [[ "$row_suite" == "$1" && "$name" == "$job" ]] || continue
      if ((id > newest)); then
        newest=$id newest_status=$status newest_conclusion=$conclusion newest_url=$url
      fi
      # A cancelled or failed run may have warned before it stopped; a skipped one never ran.
      [[ "$status" == completed && "$conclusion" != skipped ]] || continue
      titles="$(gh api --paginate "repos/rigortype/rigor/check-runs/$id/annotations" --jq '.[] | .title // ""')" ||
        return 1
      while IFS= read -r title; do
        holding_title "$title" && { echo "$job warns \"$title\": $url"; hold=1; }
      done <<<"$titles"
    done <<<"$rows"
    if ((newest == 0)); then
      echo "$job has no check run in the run that passed"
      hold=1
    elif [[ "$newest_status" != completed ]]; then
      pending=1
    elif [[ "$newest_conclusion" != success && "$newest_conclusion" != skipped ]]; then
      echo "$job concluded $newest_conclusion, so it has no verdict: $newest_url"
      hold=1
    fi
  done
  ((hold)) && return 3
  ((pending)) && return 2
  return 0
}

# Whether head $1 was pushed on top of the reviewed SHA: a commit this clone
# has that SHA is an ancestor of. Landing SHA would drop what came after it, so
# this is the move that must not be waited out.
head_landed_on() {
  [[ "$1" != "$sha" ]] || return 1
  git cat-file -e "$1^{commit}" 2>/dev/null || return 1
  git merge-base --is-ancestor "$sha" "$1" 2>/dev/null
}

# Read the head until it is SHA. 0 it is, 1 a read failed, 2 it moved.
wait_for_head() {
  local deadline=$(( $(date +%s) + ${LAND_HEAD_WAIT_SECONDS:-60} ))
  while :; do
    head="$(head_of 2>/dev/null)" || return 1
    [[ "$head" == "$sha" ]] && return 0
    head_landed_on "$head" && return 2
    (( $(date +%s) >= deadline )) && return 2
    sleep "${LAND_HEAD_WAIT_INTERVAL:-5}"
  done
}

wait_for_head
case $? in
  1) echo "land-when-green: cannot read #$pr; not marking it ready"; exit 1 ;;
  2) echo "land-when-green: #$pr head moved to $head; not landing"; exit 3 ;;
esac
gh pr ready "$pr" >/dev/null 2>&1 || true

deadline=$(( $(date +%s) + ${LAND_WAIT_MINUTES:-60} * 60 ))
waiting_on="CI"
while :; do
  if head="$(head_of 2>/dev/null)" && verdict="$(bin/ci-required "$sha" 2>/dev/null)"; then
    [[ "$head" == "$sha" ]] || { echo "land-when-green: #$pr head moved to $head; not landing"; exit 3; }
    read -r ci suite <<<"$verdict"
    case "$ci" in
      SUCCESS)
        holds="$(advisory_state "$suite")"
        case $? in
          0) break ;;
          1)
            echo "land-when-green: #$pr cannot read the advisory results of the run that passed on $sha; not landing"
            exit 6
            ;;
          2) waiting_on="the advisory jobs" ;;
          *)
            echo "land-when-green: #$pr passed CI on $sha, but an advisory job holds it; read its summary, and land by hand if accepted:"
            printf '  %s\n' "$holds"
            exit 6
            ;;
        esac
        ;;
      FAILURE | TIMED_OUT | STARTUP_FAILURE | ACTION_REQUIRED)
        echo "land-when-green: #$pr \"CI required\" is $ci on $sha; not landing"
        exit 4
        ;;
    esac
  fi
  if (( $(date +%s) >= deadline )); then
    if [[ "$waiting_on" == CI ]]; then
      echo "land-when-green: #$pr CI still pending after the wait; not landing"
      exit 5
    fi
    echo "land-when-green: #$pr passed CI on $sha, but the advisory jobs are still pending after the wait; not landing"
    exit 6
  fi
  sleep "${LAND_WAIT_INTERVAL:-30}"
done

exec bin/land-pr "$pr" "$sha"

#!/usr/bin/env bash
# Land a PR that both co-primary reviewers approved: the one landing command of a Muse Spark orchestrator
# (roles/orchestrator.md § "Landing").
#   land-approved.sh PR SHA     SHA is the full reviewed head
#
# It runs check-approvals.rb first and, unless that passes, stops before touching the PR: exit 7 when the
# records do not show the approvals, 8 when the check could not run (no ruby, GitHub unreadable). Then it hands
# over to land-when-green.sh, whose exit status follows. The records are read once, at the start: a report
# posted while CI runs is not seen.
set -uo pipefail

[[ $# -eq 2 ]] || { echo "usage: land-approved.sh PR SHA" >&2; exit 2; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 8

ruby "$here/check-approvals.rb" "$1" "$2"
case $? in
  0) exec "$here/land-when-green.sh" "$1" "$2" ;;
  2) exit 2 ;;
  10) echo "land-approved: #$1 is not approved at $2; not marking it ready"; exit 7 ;;
  *) echo "land-approved: could not check the approvals of #$1; not marking it ready"; exit 8 ;;
esac

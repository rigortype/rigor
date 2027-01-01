#!/usr/bin/env bash
# Land a PR that both co-primary reviewers approved: the one landing command of a Muse Spark orchestrator
# (roles/orchestrator.md § "Landing").
#   land-approved.sh PR SHA     SHA is the full reviewed head
#
# It runs check-approvals.rb first and stops with exit 7, before touching the PR, unless that passes. Then it
# hands over to land-when-green.sh, whose exit status follows. The records are read once, at the start: a
# report posted while CI runs is not seen.
set -uo pipefail

[[ $# -eq 2 ]] || { echo "usage: land-approved.sh PR SHA" >&2; exit 2; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

ruby "$here/check-approvals.rb" "$1" "$2" || {
  echo "land-approved: #$1 is not approved at $2; not marking it ready"
  exit 7
}
exec "$here/land-when-green.sh" "$1" "$2"

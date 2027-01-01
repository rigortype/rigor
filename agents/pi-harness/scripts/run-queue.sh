#!/usr/bin/env bash
# Optional helper: launch pi with queue skill + session-id bound.
# Preferred DX: `pi` in the Rigor repo → /queue-release or /queue-survey
# (package already in .pi/settings.json). Use this only when you want a
# dedicated --session-id / model band without starting from a bare `pi`.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/../.." && pwd)"
cd "$REPO_ROOT"

usage() {
  cat <<'USAGE'
Usage:
  run-queue.sh release|survey [extra pi args…]

Preferred (no wrapper):
  pi
  /queue-release [vX.Y.Z]
  /queue-survey [survey-root]
  pi -c          # continue same project session

This script is optional. It binds --session-id and orchestrator model band.

Environment:
  TARGET=v1.2.3   Release context only (not release auth)
  SURVEY_ROOT=…   Survey tree (default ~/repo/ruby/rigor-survey)
  SESSION_ID=…    Override default rigor-queue-release|rigor-queue-survey
  CONTINUE=1      Add pi --continue (-c) for same session-id
  MODEL=…         Override model id
  PRINT=1         pi -p (print and exit)
  DRY_RUN=1       Print argv only
  PI_BIN          Path to pi (default: pi)
USAGE
}

MODE="${1:-}"
case "${MODE}" in
  -h|--help|help) usage; exit 0 ;;
  release|survey) shift ;;
  "")
    echo "error: mode required (release|survey). Prefer: pi → /queue-release|/queue-survey" >&2
    usage >&2
    exit 2
    ;;
  *)
    echo "error: unknown mode '$MODE' (expected release|survey)" >&2
    exit 2
    ;;
esac

PI_BIN="${PI_BIN:-pi}"
if ! command -v "$PI_BIN" >/dev/null 2>&1; then
  echo "error: '$PI_BIN' not found on PATH" >&2
  exit 127
fi

if [[ "$MODE" == "release" ]]; then
  SKILL_DIR="$ROOT/skills/rigor-queue-release"
  SESSION_ID="${SESSION_ID:-rigor-queue-release}"
  SLASH_HINT="/queue-release"
else
  SKILL_DIR="$ROOT/skills/rigor-queue-survey"
  SESSION_ID="${SESSION_ID:-rigor-queue-survey}"
  SLASH_HINT="/queue-survey"
fi

if [[ ! -f "$SKILL_DIR/SKILL.md" ]]; then
  echo "error: missing skill at $SKILL_DIR/SKILL.md" >&2
  exit 1
fi

# Orchestrator band: Muse Spark first, then claude-bridge opus (the only
# Claude route), then grok.
PREFERRED="acp/muse-spark"
PATTERNS=(
  "acp/muse-spark"
  "claude-bridge/claude-opus-5-6"
  "claude-bridge/claude-opus-5-5"
  "xai/grok-4.7"
  "xai/grok-4.6"
  "xai/grok"
  "grok"
)
CYCLE="acp/muse-spark*,claude-bridge/*opus*,xai/grok*,grok*"

# Model resolution is shared with run-role.sh (see pi-models.sh).
source "$ROOT/scripts/pi-models.sh"

auth_help() {
  cat >&2 <<'HELP'
No usable orchestrator-band model matched.

  pi          # /login
  pi install npm:pi-acp-provider@2.1.2   # Muse over ACP: agents/pi-harness/README.md
  pi --list-models opus
  MODEL=claude-bridge/claude-opus-5-6 ./agents/pi-harness/scripts/run-queue.sh release

Prefer starting bare `pi` and using /queue-release or /queue-survey instead.
HELP
}

resolve_model() {
  pi_resolve_model "queue=$MODE" "$PREFERRED" "${PATTERNS[@]}"
}

RESOLVED="$(resolve_model)" || { auth_help; exit 1; }

APPEND=$(cat <<APPEND
[rigor-pi-harness] Queue mode: ${MODE}
- Primary DX is in-session: stay here; obey skill turn protocol (next/skip/stop).
- Load skill at ${SKILL_DIR}/SKILL.md; slash ${SLASH_HINT} is the usual entry.
- Hard: no silent /rigor-release-prep; survey targets must be disjoint checkouts.
- No parallel host make verify; lanes push SHA and stop; Issues = backlog (ADR-98).
- Sparse CI polls only (bin/ci-required <head-sha> after gh pr ready, ≤1/min/PR).
- On an acp/muse-* model, run commands with mcp__pi.bash: it is the Pi shell and is allowed, although Muse reports its own shell as disabled. Only acp/muse-spark lands a PR, only with agents/pi-harness/scripts/land-when-green.sh and under the Approved gate of the rigor-queue-release skill; otherwise never mark a PR ready, queue it or merge it, and hand it to a human.
APPEND
)

PI_ARGS=(
  --model "$RESOLVED"
  --models "$CYCLE"
  --session-id "$SESSION_ID"
  --no-skills
  --skill "$SKILL_DIR"
  --append-system-prompt "$APPEND"
)

PROMPT_PARTS=()
if [[ "$MODE" == "release" && -n "${TARGET:-}" ]]; then
  PROMPT_PARTS+=("Release target context (NOT release auth): ${TARGET}")
fi
if [[ "$MODE" == "survey" ]]; then
  SURVEY_ROOT="${SURVEY_ROOT:-$HOME/repo/ruby/rigor-survey}"
  PROMPT_PARTS+=("Survey root: ${SURVEY_ROOT}")
fi

if [[ "${CONTINUE:-0}" == "1" ]]; then
  PI_ARGS+=(--continue)
fi
if [[ "${PRINT:-0}" == "1" ]]; then
  PI_ARGS+=(--no-session -p)
fi

CMD=("$PI_BIN" "${PI_ARGS[@]}")
if ((${#PROMPT_PARTS[@]})); then
  CMD+=("${PROMPT_PARTS[@]}")
fi
if (($#)); then
  CMD+=("$@")
fi

echo "rigor-pi-harness: queue=${MODE} model=${RESOLVED} session-id=${SESSION_ID} (optional wrapper; prefer pi → ${SLASH_HINT})" >&2

if [[ "${DRY_RUN:-0}" == "1" ]]; then
  printf 'DRY_RUN:'
  printf ' %q' "${CMD[@]}"
  printf '\n'
  exit 0
fi

exec "${CMD[@]}"

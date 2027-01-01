#!/usr/bin/env bash
# Role-bound pi launcher for ADR-115 (architect → lane first).
# Binds --model / --models so free /model cycling cannot quietly demote.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/../.." && pwd)"
cd "$REPO_ROOT"

usage() {
  cat <<'USAGE'
Usage:
  run-role.sh <role> [pi args... / prompt...]
  ROLE=<role> ISSUE=<n|URL> MODEL=<id> PRINT=1 DRY_RUN=1 run-role.sh

Roles: architect | lane | reviewer | docs | orchestrator

Environment:
  ROLE          Role name (or pass as first arg)
  ISSUE         Optional issue number/URL appended to the prompt
  MODEL         Override model id/pattern (skips default resolution)
  PRINT=1       Use pi -p (print and exit); default is interactive
  DRY_RUN=1     Print the pi command and exit without running
  PI_BIN        Path to pi (default: pi on PATH)

Model defaults (patterns; first match from `pi --list-models` wins):
  architect
    patterns: claude-bridge/*opus*  xai/grok*  grok*
    preferred ids: claude-bridge/claude-opus-5-6 , xai/grok-4.7 (deep RCA; review default is 4.6)
    note: Claude via claude-bridge only
  orchestrator
    patterns: acp/muse-spark  then the architect patterns
    preferred ids: acp/muse-spark
  lane
    patterns: opendesign/deepseek-v4.1-flash  opencode-go/deepseek-v4.1-flash  opencode-go/*deepseek*flash*  opencode/*deepseek*flash*  *deepseek*flash*
    preferred ids: opendesign/deepseek-v4.1-flash , opencode-go/deepseek-v4.1-flash
  reviewer
    patterns: xai/grok-4.6  xai/grok  grok  claude-bridge/claude-opus-5-6  claude-bridge/claude-opus-5-5  acp/muse-wonder  claude-bridge/claude-fable-5-2
    preferred: xai/grok-4.6:xhigh + acp/muse-wonder (co-primary; xai/grok-4.7 only for deep RCA);
      Opus/Fable only via MODEL= per roles/reviewer.md; Claude via claude-bridge only
  docs
    patterns: antigravity/gemini-4-hydrogen  antigravity/gemini-4*  opencode/gemini*flash*  google/gemini*flash*  *gemini*flash*
    preferred ids: antigravity/gemini-4-hydrogen

If no provider is authenticated / no pattern matches, the script exits with
`pi auth` / `pi --list-models` guidance instead of falling back to a random
default (e.g. google).
USAGE
}

ROLE="${ROLE:-${1:-}}"
if [[ -n "${1:-}" && "$1" == "$ROLE" ]]; then
  shift
fi

case "${ROLE:-}" in
  -h|--help|help) usage; exit 0 ;;
  "")
    echo "error: ROLE required" >&2
    usage >&2
    exit 2
    ;;
  architect|lane|reviewer|docs|orchestrator) ;;
  *)
    echo "error: unknown role '$ROLE' (expected architect|lane|reviewer|docs|orchestrator)" >&2
    exit 2
    ;;
esac

PI_BIN="${PI_BIN:-pi}"
if ! command -v "$PI_BIN" >/dev/null 2>&1; then
  echo "error: '$PI_BIN' not found on PATH. Install: npm install -g --ignore-scripts @earendil-works/pi-coding-agent" >&2
  exit 127
fi

SKILL_DIR="$ROOT/skills/rigor-${ROLE}"
if [[ ! -f "$SKILL_DIR/SKILL.md" ]]; then
  echo "error: missing skill at $SKILL_DIR/SKILL.md" >&2
  exit 1
fi

# Preferred id + fallback fuzzy patterns per role (ADR-115 bands).
# Patterns are tried against `pi --list-models` output (provider/id lines).
declare -a PATTERNS=()
PREFERRED=""
case "$ROLE" in
  architect|orchestrator)
    # Claude Max via pi-claude-bridge (subscription), then Grok.
    PREFERRED="claude-bridge/claude-opus-5-6"
    PATTERNS=(
      "claude-bridge/claude-opus-5-6"
      "claude-bridge/claude-opus-5-5"
      "claude-bridge/claude-opus"
      "xai/grok-4.7"
      "xai/grok-4.6"
      "xai/grok"
      "grok"
    )
    CYCLE="claude-bridge/*opus*,xai/grok*,grok*"
    if [[ "$ROLE" == orchestrator ]]; then
      # The orchestrator runs on Muse Spark; the architect band is its fallback.
      PREFERRED="acp/muse-spark"
      PATTERNS=("acp/muse-spark" "${PATTERNS[@]}")
      CYCLE="acp/muse-spark*,$CYCLE"
    fi
    ;;
  lane)
    # Flash-class: DeepSeek V4.1 Flash through OpenDesign, then OpenCode Go
    # (deepseek/deepseek-flash is not listed).
    PREFERRED="opendesign/deepseek-v4.1-flash"
    PATTERNS=(
      "opendesign/deepseek-v4.1-flash"
      "opencode-go/deepseek-v4.1-flash"
      "opencode-go/deepseek-v4-flash"
      "opencode/deepseek-v4.1-flash"
      "opencode/deepseek-v4-flash"
      "opencode-go/*deepseek*flash*"
      "opencode/*deepseek*flash*"
      "deepseek-v4.1-flash"
      "deepseek-v4-flash"
      "deepseek/*flash*"
      "deepseek-flash"
    )
    CYCLE="opendesign/*deepseek*flash*,opencode-go/*deepseek*flash*,opencode/*deepseek*flash*,*deepseek*flash*"
    ;;
  reviewer)
    # Default adversarial pass (roles/reviewer.md). Opus / Fable passes: pin MODEL= explicitly.
    PREFERRED="xai/grok-4.6"
    PATTERNS=(
      "xai/grok-4.6"
      "xai/grok"
      "grok"
      "claude-bridge/claude-opus-5-6"
      "claude-bridge/claude-opus-5-5"
      "acp/muse-wonder"
      "claude-bridge/claude-fable-5-2"
    )
    CYCLE="xai/grok*,grok*,acp/muse-*,claude-bridge/*opus*,claude-bridge/*fable*"
    ;;
  docs)
    # Google AI Pro via pi-antigravity (subscription), then OpenCode Gemini, then the google API.
    PREFERRED="antigravity/gemini-4-hydrogen"
    PATTERNS=(
      "antigravity/gemini-4-hydrogen"
      "antigravity/gemini-4*"
      "opencode/gemini-3.8-flash"
      "opencode/gemini*flash"
      "google/gemini-3.8-flash"
      "google/gemini-flash-latest"
      "google/gemini-3.5-flash"
      "gemini-flash-latest"
      "gemini*flash"
      "gemini"
    )
    CYCLE="antigravity/gemini*,opencode/gemini*flash*,google/gemini*flash*,gemini*flash*"
    ;;
esac

auth_help() {
  cat >&2 <<'HELP'
No usable model matched this role's band.

Authenticate a provider, then re-run:

  pi          # interactive: /login
  # or set an API key, e.g.:
  #   pi install npm:pi-claude-bridge   # Claude route (only) for architect / reviewer / orchestrator
  #   pi install npm:pi-acp-provider@2.1.2   # Muse over ACP: agents/pi-harness/README.md
  #   /login opendesign               # DeepSeek for lane (npm:@lokeraar/pi-opendesign-bridge)
  #   /login antigravity              # Gemini for docs (npm:pi-antigravity)
  #   export XAI_API_KEY=...          # grok-class architect alternative
  #   export DEEPSEEK_API_KEY=...     # lane
  #   export GEMINI_API_KEY=...       # docs

Inspect what pi can see:

  pi --list-models
  pi --list-models opus
  pi --list-models deepseek
  pi --list-models fable
  pi --list-models gemini

Override explicitly when you know an id:

  MODEL=claude-bridge/claude-opus-5-6 ./agents/pi-harness/scripts/run-role.sh architect

This harness refuses to silently fall back to an unbound default (e.g. google).
HELP
}

# Model resolution is shared with run-queue.sh (see pi-models.sh).
source "$ROOT/scripts/pi-models.sh"

resolve_model() {
  pi_resolve_model "role=$ROLE" "$PREFERRED" "${PATTERNS[@]}"
}

RESOLVED="$(resolve_model)" || { auth_help; exit 1; }

APPEND=$(cat <<APPEND
[rigor-pi-harness] Role binding: ${ROLE}
- Load skill rigor-${ROLE} (path: ${SKILL_DIR}/SKILL.md) and obey its finish phrases.
- Hard constraints: no parallel host make verify; lanes do not CI-watch; Issues = backlog (ADR-98).
- See agents/pi-harness/roles/${ROLE}.md and agents/pi-harness/contracts/README.md.
- On an acp/muse-* model, run commands with mcp__pi.bash: it is the Pi shell and is allowed, although Muse reports its own shell as disabled. Among Muse models, only acp/muse-spark in the orchestrator role lands a PR, as agents/pi-harness/roles/orchestrator.md section Landing says; any other Muse session never marks a PR ready, queues it or merges it.
APPEND
)

PI_ARGS=(
  --model "$RESOLVED"
  --models "$CYCLE"
  --no-skills
  --skill "$SKILL_DIR"
  --append-system-prompt "$APPEND"
)

# Optional issue context
PROMPT_PARTS=()
if [[ -n "${ISSUE:-}" ]]; then
  PROMPT_PARTS+=("Issue: ${ISSUE}")
fi

# Remaining CLI args go to pi (prompts / @files / flags)
EXTRA=("$@")

if [[ "${PRINT:-0}" == "1" ]]; then
  PI_ARGS+=(--no-session -p)
fi

CMD=("$PI_BIN" "${PI_ARGS[@]}")
if ((${#PROMPT_PARTS[@]})); then
  CMD+=("${PROMPT_PARTS[@]}")
fi
if ((${#EXTRA[@]})); then
  CMD+=("${EXTRA[@]}")
fi

echo "rigor-pi-harness: role=${ROLE} model=${RESOLVED} skill=${SKILL_DIR}" >&2

if [[ "${DRY_RUN:-0}" == "1" ]]; then
  printf 'DRY_RUN:'
  printf ' %q' "${CMD[@]}"
  printf '\n'
  exit 0
fi

exec "${CMD[@]}"

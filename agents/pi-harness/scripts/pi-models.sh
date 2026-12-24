#!/usr/bin/env bash
# Shared model resolution for the pi-harness launchers (sourced, not run).
# run-role.sh and run-queue.sh both read `pi --list-models` through these helpers.
#
# Callers set PI_BIN (defaults to pi below) and may set MODEL, an explicit override that is
# returned unchanged. pi_resolve_model takes a name for its diagnostics (e.g. "role=lane"),
# then the preferred id, then the patterns.
#
# `pi --list-models` prints two columns (provider  model  context ...). Each row becomes a
# provider/model id, and a "No models matching \"<pattern>\"" message never becomes one.

: "${PI_BIN:=pi}"

# Convert a simple glob (* and ?) to an extended regex for grep -iE.
glob_to_ere() {
  local g="$1" out="" i c
  for ((i = 0; i < ${#g}; i++)); do
    c="${g:i:1}"
    case "$c" in
      '*') out+='.*' ;;
      '?') out+='.' ;;
      '.'|'['|']'|'^'|'$'|'+'|'('|')'|'{'|'}'|'|'|'\\') out+="\\$c" ;;
      *) out+="$c" ;;
    esac
  done
  printf '%s' "$out"
}

# Read `pi --list-models` output on stdin; emit provider/model ids (one per line).
list_model_ids() {
  awk '
    BEGIN { IGNORECASE = 1 }
    /^[[:space:]]*$/ { next }
    $1 == "provider" && $2 == "model" { next }
    /No models available|No models matching|Use \/login|Models:|available models/ { next }
    {
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^[a-zA-Z0-9_.-]+\/[a-zA-Z0-9_.:*-]+$/) {
          print $i
          next
        }
      }
      if (NF >= 2 && $1 ~ /^[a-zA-Z0-9_.-]+$/ && $2 ~ /^[a-zA-Z0-9_.:*-]+$/) {
        print $1 "/" $2
      }
    }
  '
}

# pi_resolve_model <name> <preferred-id-or-empty> <pattern>...
#
# Prints the first available model id on stdout and returns 0. Order: MODEL override, then
# the exact preferred id, then each pattern: an exact id or glob against the full listing,
# then `pi --list-models <pattern>`. The base behaviour, with one guard (#4135): a result
# taken from a `pi --list-models <pattern>` search is accepted only when the full listing
# holds it as an id, so text from a "No models matching" message can never be taken.
# On failure, prints diagnostics to stderr, nothing to stdout, and returns 1; the caller
# prints its own auth guidance.
pi_resolve_model() {
  local name="$1" preferred="$2"
  shift 2
  if [[ -n "${MODEL:-}" ]]; then
    printf '%s\n' "$MODEL"
    return 0
  fi

  local wanted="$name preferred=${preferred:-<none>} patterns=$*"
  local list
  if ! list="$("$PI_BIN" --list-models 2>&1)"; then
    echo "error: pi --list-models failed" >&2
    echo "$list" >&2
    echo "looked for: $wanted" >&2
    return 1
  fi

  if grep -qiE 'No models available|No models matching|Use /login' <<<"$list"; then
    echo "error: no models available (providers not configured)" >&2
    echo "looked for: $wanted" >&2
    return 1
  fi

  local ids pat ere candidate searched
  ids="$(list_model_ids <<<"$list")"

  if [[ -n "$preferred" ]] && grep -Fxq -- "$preferred" <<<"$ids"; then
    printf '%s\n' "$preferred"
    return 0
  fi

  for pat in "$@"; do
    ere="$(glob_to_ere "$pat")"
    candidate="$(grep -iE "^${ere}$" <<<"$ids" | head -1 || true)"
    if [[ -n "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
    searched="$("$PI_BIN" --list-models "$pat" 2>/dev/null || true)"
    if grep -qiE 'No models available|No models matching|Use /login' <<<"$searched"; then
      continue
    fi
    candidate="$(list_model_ids <<<"$searched" | grep -iE "^${ere}$" | head -1 || true)"
    if [[ -z "$candidate" ]]; then
      candidate="$(list_model_ids <<<"$searched" | head -1 || true)"
    fi
    # The one guard (#4135): only an id the full listing holds may be taken.
    if [[ -n "$candidate" ]] && grep -Fxq -- "$candidate" <<<"$ids"; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  echo "error: none of the patterns matched available models" >&2
  echo "looked for: $wanted" >&2
  echo "--- pi --list-models (head) ---" >&2
  head -40 <<<"$list" >&2
  return 1
}

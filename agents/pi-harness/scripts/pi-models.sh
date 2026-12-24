#!/usr/bin/env bash
# Shared model resolution for the pi-harness launchers (sourced, not run).
# run-role.sh and run-queue.sh both read `pi --list-models` through these helpers.
#
# Callers set PI_BIN (default: pi) before calling pi_resolve_model, and may set MODEL
# (an explicit override, returned unchanged).
#
# `pi --list-models` prints two columns (provider  model  context ...). Each line is
# turned into a provider/model id. Pi's "No models matching \"<pattern>\"" message is
# never parsed as an id, so an error string cannot end up as --model.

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

# pi_resolve_model <preferred-id-or-empty> <pattern>...
#
# Prints the first available model id on stdout and returns 0. Order: MODEL override,
# the exact preferred id, then each pattern in turn (an exact id or a glob, matched
# against the full listing and then against `pi --list-models <pattern>`). A candidate
# is accepted only when it matches the pattern, so an unrelated search result is never
# taken. On failure, prints the diagnostics to stderr, prints nothing on stdout, and
# returns 1; the caller prints its own auth guidance.
pi_resolve_model() {
  local preferred="$1"
  shift
  if [[ -n "${MODEL:-}" ]]; then
    printf '%s\n' "$MODEL"
    return 0
  fi

  local wanted="preferred=${preferred:-<none>} patterns=$*"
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
    if [[ -n "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  echo "error: none of the preferred models are available" >&2
  echo "looked for: $wanted" >&2
  echo "--- pi --list-models (head) ---" >&2
  head -40 <<<"$list" >&2
  return 1
}

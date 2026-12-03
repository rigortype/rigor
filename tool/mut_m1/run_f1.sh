#!/usr/bin/env bash
# 135-M1 (#3557), F-1 / O10: full checks and the coverage scan, base against the prototype arm, one engine.
#
#   tool/mut_m1/run_f1.sh SURVEY_DIR
#
# `lib` runs in this worktree under .rigor.gates.yml; Mastodon and Redmine run in private APFS clones under
# tmp/corpus-f1. Results in tmp/f1. Every run waits for the load average to drop under 10, and runs alone.
set -u
W=$(cd "$(dirname "$0")/../.." && pwd)
S=$1
out=$W/tmp/f1
mkdir -p "$out" "$W/tmp/corpus-f1"

wait_load() {
  for _ in $(seq 1 720); do
    load=$(sysctl -n vm.loadavg | awk '{print int($2)}')
    [ "$load" -lt 10 ] && return 0
    sleep 20
  done
  echo "load never dropped" >&2; exit 90
}

rig() { # rig DIR OUTFILE ARGS...
  local dir=$1 outfile=$2; shift 2
  [ -s "$outfile" ] && return 0
  wait_load
  (cd "$W" && nix develop --command bash -c 'cd "$1" || exit 98; shift; BUNDLE_GEMFILE='"$W"'/Gemfile exec bundle exec '"$W"'/exe/rigor "$@" </dev/null' _ "$dir" "$@") > "$outfile" 2> "$outfile.err"
  echo "$(basename "$outfile") exit=$? $(date +%H:%M:%S)"
}

check=(check --no-cache --no-baseline --workers=0 --format json)
for arm in base proto; do
  [ "$arm" = proto ] && export RIGOR_MUT_ARM=proto || unset RIGOR_MUT_ARM
  export RIGOR_MUT_LOG=$out/lib-check-$arm.log.jsonl
  rig "$W" "$out/lib-check-$arm.json" "${check[@]}" --config .rigor.gates.yml lib
  export RIGOR_MUT_LOG=$out/lib-coverage-$arm.log.jsonl
  rig "$W" "$out/lib-coverage-$arm.json" coverage --config .rigor.gates.yml --format json lib
done
for target in redmine mastodon; do
  copy=$W/tmp/corpus-f1/$target
  [ -d "$copy" ] || { cp -cR "$S/$target" "$copy" && { [ -f "$copy/.git" ] && rm -f "$copy/.git"; true; }; }
  for arm in base proto; do
    [ "$arm" = proto ] && export RIGOR_MUT_ARM=proto || unset RIGOR_MUT_ARM
    export RIGOR_MUT_LOG=$out/$target-$arm.log.jsonl
    rig "$copy" "$out/$target-$arm.json" "${check[@]}"
  done
done

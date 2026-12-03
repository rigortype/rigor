#!/usr/bin/env bash
# 135-M1 (#3557), F15: one target through the seeded-bug run. Run outside `nix develop`, from anywhere.
#
#   tool/mut_m1/run_target.sh NAME SOURCE_DIR FILE_LIST [CONFIG] [ROWS_FILE]
#
# NAME's private copy lives in tmp/corpus/NAME (an APFS clone of SOURCE_DIR, or `git archive HEAD` when SOURCE_DIR is
# this worktree) and its results in tmp/m1/NAME: sites.jsonl (the hand-offs the engine classified on the unseeded
# copy), seeds.json, and one diagnostics file per arm over the seeded copy. Every engine run waits for the load
# average to drop under 10, and runs alone.
set -u
W=$(cd "$(dirname "$0")/../.." && pwd)
name=$1 src=$2 list=$3 config=${4:-} rows=${5:-}
out=$W/tmp/m1/$name copy=$W/tmp/corpus/$name
mkdir -p "$out" "$W/tmp/corpus"

wait_load() {
  for _ in $(seq 1 720); do
    load=$(sysctl -n vm.loadavg | awk '{print int($2)}')
    [ "$load" -lt 10 ] && return 0
    sleep 20
  done
  echo "load never dropped" >&2; exit 90
}

rig() { # rig OUTFILE ARGS...  (stdout to OUTFILE)
  local outfile=$1; shift
  [ -s "$outfile" ] && return 0
  wait_load
  (cd "$W" && nix develop --command bash -c 'cd "$1" || exit 98; shift; BUNDLE_GEMFILE='"$W"'/Gemfile exec bundle exec '"$W"'/exe/rigor "$@" </dev/null' _ "$copy" "$@") > "$outfile" 2> "$outfile.err"
  echo "$name $(basename "$outfile") exit=$? $(date +%H:%M:%S)"
}

if [ ! -d "$copy" ]; then
  if [ "$src" = "$W" ]; then
    mkdir -p "$copy" && git -C "$W" archive HEAD lib sig data plugins .rigor.dist.yml .rigor.gates.yml | tar -x -C "$copy"
  else
    cp -cR "$src" "$copy" && { [ -f "$copy/.git" ] && rm -f "$copy/.git"; true; }
  fi
fi
[ -s "$list" ] || { echo "$name: no candidate files"; exit 0; }
cfg=(); [ -n "$config" ] && cfg=(--config "$config")
common=(check --no-cache --no-baseline --workers=0 --format json ${cfg[@]+"${cfg[@]}"})
mapfile -t files < "$list"

if [ ! -s "$out/seeds.json" ]; then
  : > "$out/sites.jsonl"
  RIGOR_MUT_ARM=log RIGOR_MUT_LOG=$out/sites.jsonl rig "$out/pristine.json" "${common[@]}" "${files[@]}"
  (cd "$W" && nix develop --command bundle exec ruby tool/mut_m1/inject.rb "$copy" "$out/sites.jsonl" "$out/seeds.json")
fi
mapfile -t seeded < <(cd "$W" && nix develop --command ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["seeds"].map { |s| s["path"] }.uniq' "$out/seeds.json" 2>/dev/null)
[ "${#seeded[@]}" -gt 0 ] || { echo "$name: no seeds"; exit 0; }
rig "$out/base.json" "${common[@]}" "${seeded[@]}"
RIGOR_MUT_ARM=proto RIGOR_MUT_LOG=$out/proto-log.jsonl rig "$out/proto.json" "${common[@]}" "${seeded[@]}"
if [ -n "$rows" ]; then
  RIGOR_MUT_ARM=proto RIGOR_MUT_ROWS=@$rows RIGOR_MUT_LOG=$out/rows-log.jsonl rig "$out/rows.json" "${common[@]}" "${seeded[@]}"
fi

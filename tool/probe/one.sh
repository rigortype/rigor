#!/usr/bin/env bash
f=$1; n=$(echo "$f" | tr / _); mkdir -p tmp/probe; s=$(date +%s)
bundle exec rspec -r ./tool/probe/dump.rb --format documentation "$f" > "tmp/probe/$n.log" 2>&1 < /dev/null &
p=$!
for _ in $(seq 240); do kill -0 $p 2>/dev/null || break; sleep 1; done
if kill -0 $p 2>/dev/null; then
  echo "HUNG $f"
  sudo gdb -p $p -batch -ex "thread apply all bt 40" > "tmp/probe/$n.gdb" 2>&1 || true
  kill -9 $p
else wait $p; echo "rc=$? $(( $(date +%s) - s ))s $f $(grep -E 'examples?,' "tmp/probe/$n.log" | tail -1)"; fi

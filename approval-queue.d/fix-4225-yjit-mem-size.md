# The servers enable YJIT with a 512 MiB memory limit, and `RIGOR_YJIT_MEM_SIZE` overrides it

- **PR:** [#4235](https://github.com/rigortype/rigor/pull/4235)
- **Issue:** [#4225](https://github.com/rigortype/rigor/issues/4225)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-24

## Background

`rigor mcp` and `rigor lsp` enable YJIT at boot. At Ruby's default limit of 128 MiB for code and metadata, one cold `rigor_check` of redmine fills it, and the next call that builds a project world spends 66 to 111 s in the JIT without compiling a block, against 3.5 s with YJIT off (#4225). Why YJIT is that slow at its limit is not known.

## Options and trade-offs

- **Where to act.** Raise the limit; enable YJIT's code GC, which `RubyVM::YJIT.enable` does not take, so it needs `RUBYOPT` or a re-exec; turn YJIT off in the servers, which gives up its gain on every warm call; or wait for an upstream fix.
- **The value.** After a cold check and the three navigation calls, YJIT held 146 MB on mastodon, 143 MB on Rigor's own tree and 154 MB on redmine (one run each, limit 2048). 256 leaves about 100 MB for the tools not measured and for a larger project; 512 leaves three times the measured use; 2048 is the most YJIT accepts. The limit is an address-space reservation, so an unreached value costs no memory, and a reached one costs what it lets YJIT keep.
- **Which commands.** The servers only, or every command that enables YJIT. `rigor check` reaches the default limit on redmine too, but whether that costs it anything was not separable under the load at the time, and a fork pool pays the limit once per worker.
- **An override.** None, or an environment variable beside `RIGOR_YJIT_DEADLINE`. A user who passes `--yjit-mem-size` without `--yjit` is overridden by Rigor's value, and Ruby gives no way to read that option back.

## Decision

- `rigor lsp` and `rigor mcp` enable YJIT with 512 MiB. Other commands keep Ruby's default.
- `RIGOR_YJIT_MEM_SIZE=<MiB>` (1 to 2048) sets the limit for any command Rigor enables YJIT in; a value outside the range is ignored.
- A process that already has YJIT on (`--yjit`, `RUBY_YJIT_ENABLE=1`) is left as it is, as before.

## To undo

`Runtime::Jit::SERVER_MEM_SIZE_MB`, `MEM_SIZE_ENV` and `enable_for_server` in `lib/rigor/runtime/jit.rb`, called from `lib/rigor/cli/mcp_command.rb` and `lib/rigor/cli/lsp_command.rb`; the variable's row in `docs/manual/02-cli-reference.md` and the note in `docs/internal-spec/mcp.md`. Calling `enable_now` from the two commands again restores Ruby's default.

# The servers enable YJIT with a 512 MiB memory limit, and `RIGOR_YJIT_MEM_SIZE` overrides it

- **PR:** [#4235](https://github.com/rigortype/rigor/pull/4235)
- **Issue:** [#4225](https://github.com/rigortype/rigor/issues/4225)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-24

## Background

`rigor mcp` and `rigor lsp` enable YJIT at boot. At Ruby's default limit of 128 MiB for code and metadata, one cold `rigor_check` of redmine fills it, and the next call that builds a project world takes 70 to 124 s while the JIT compiles no block, against 3.5 s with YJIT off (#4225); `rigor_lens` and `rigor_coverage` are hit the same way. Why YJIT is that slow at its limit is not known.

## Options and trade-offs

- **Where to act.** Raise the limit; enable YJIT's code GC, which `RubyVM::YJIT.enable` does not take, so it needs `RUBYOPT` or a re-exec; turn YJIT off in the servers, which gives up its gain on every warm call; or wait for an upstream fix.
- **The value.** After a cold check and the three navigation calls, YJIT held 146 MB on mastodon, 143 MB on Rigor's own tree and 154 MB on redmine (one run each, limit 2048). 256 leaves about 100 MB for the tools not measured and for a larger project; 512 leaves three times the measured use; 2048 is the most YJIT accepts. The limit is an address-space reservation, so an unreached value costs no memory, and a reached one costs what it lets YJIT keep.
- **Which commands.** The servers only, or every command that enables YJIT. One cold `rigor check` of redmine needs about 4 MB more than the default and showed no penalty at it over three alternated pairs. A forked child inherits the enabled JIT and its limit and fills its own copy, in a server (`rigor lsp`'s buffer pool, a check pool under `parallel.workers`) as in a command, so the worst case is the limit once per worker.
- **An override.** None, or an environment variable beside `RIGOR_YJIT_DEADLINE`. Ruby's own `--yjit-mem-size` turns YJIT on at boot, so Rigor leaves such a process alone and it already serves a user who starts Ruby themself; a variable serves one who starts `rigor` through an editor or an MCP client's configuration.

## Decision

- `rigor lsp` and `rigor mcp` enable YJIT with 512 MiB. Other commands keep Ruby's default.
- `RIGOR_YJIT_MEM_SIZE=<MiB>` (1 to 2048) sets the limit for any command Rigor enables YJIT in; a value outside the range is ignored.
- A process that already has YJIT on (`--yjit`, `--yjit-mem-size`, `RUBY_YJIT_ENABLE=1`) is left as it is, as before.

## To undo

`Runtime::Jit::SERVER_MEM_SIZE_MB`, `MEM_SIZE_ENV` and `enable_for_server` in `lib/rigor/runtime/jit.rb`, called from `lib/rigor/cli/mcp_command.rb` and `lib/rigor/cli/lsp_command.rb`; the variable's row in `docs/manual/02-cli-reference.md` and the note in `docs/internal-spec/mcp.md`. Calling `enable_now` from the two commands again restores Ruby's default.

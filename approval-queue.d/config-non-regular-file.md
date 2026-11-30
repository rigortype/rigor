# Under `rigor mcp` a configuration file must be a regular file; a discovered `.rigor.yml` directory is a usage error

- **PR:** [#3466](https://github.com/rigortype/rigor/pull/3466)
- **Issue:** [#3432](https://github.com/rigortype/rigor/issues/3432)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-11-30

## Background

#3432 turned every way the configuration loader raised a backtrace into a `rigor:` usage error. Two
cases had no single obvious reading. `--config`, `includes:` and discovery check only that a path
exists, is not a directory and is readable, so a FIFO or a device passes and is read: a CLI
`--config=/dev/zero` reads forever, and under `rigor mcp` a `config` of `/dev/stdin` reads the
JSON-RPC channel. And a `.rigor.yml` that is a directory, found by discovery, could either be an error
or be skipped so that discovery moves on to `.rigor.dist.yml`. The triage comment on the issue laid
out the options; the coordinator settled both before the lane started.

## Options and trade-offs

For a configuration path that is not a regular file:

- **A. Refuse anything that is not `File.file?`**, everywhere. One rule, and it closes the MCP hazard,
  but `--config=<(generate-config)` (process substitution is a pipe) and `--config=/dev/null` stop
  working in the CLI.
- **B. Refuse it only under `rigor mcp`**: the `config` argument, the session default, a discovered
  file and every include must be regular files there; the CLI keeps reading pipes and devices. It closes
  the hazard that matters and breaks no shell idiom. A CLI `--config=/dev/zero` still hangs, as
  `cat /dev/zero` would.
- **C. Refuse FIFOs and character devices other than `/dev/null`.** Still breaks `<(…)`.

For a discovered directory: an error, matching the existing `config path is a directory` for an
explicit `--config=<dir>`; or a silent skip to the next `DISCOVERY_ORDER` candidate, which would run
under a configuration the user did not write.

## Decision

B, because in MCP the process's stdin is the protocol channel, while a CLI user who points `--config`
at a FIFO asked for that read. It is implemented as `Configuration::Loader.regular_files_only`, a block
the MCP server wraps around each tool call. Inside it `read_yaml` opens each configuration file
non-blocking and refuses one whose open descriptor is not a regular file. A discovered directory is a usage error, following the explicit `--config=<dir>`
precedent.

## To undo

For A, make `Loader.read_yaml` always take the `read_regular_yaml` route (and the wrapper in
`MCP::Server#call_tool` becomes redundant); the CLI then refuses pipes and devices. For a skip on a
discovered directory, make `Loader.discover` find the first candidate that `File.file?` accepts. The
docs in `docs/internal-spec/config.md` (tier 2) and `docs/internal-spec/mcp.md` § Configuration
change with either.

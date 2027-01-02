# Baseline Key Derivation

`Rigor::Analysis::Baseline` filters diagnostics against `.rigor-baseline.yml` ([ADR-22](../adr/22-baseline-and-project-onboarding.md)) as the final suppression layer after inline `# rigor:disable` markers and severity resolution ([`diagnostic-policy.md`](../type-specification/diagnostic-policy.md#severity-resolution)). Stored format version: `Baseline::CURRENT_VERSION` (`1`).

## Bucket Key

Each row (`Baseline::Bucket`) keys on `[ file, rule, message_regex ]` plus occurrence `count` (surfacing regressions when count grows):

- **`file`**: diagnostic path normalised relative to project root (working directory).
- **`rule`**: diagnostic `qualified_rule` ([`diagnostic-shape.md`](diagnostic-shape.md)). Diagnostics with `nil` `qualified_rule` or `nil` `path` are **never** baselined.
- **`message_regex`**: `nil` in `:rule` mode; escaped `Regexp` in `:message` mode.

## Match Modes

- **`:rule`** — `message_regex` is `nil`; aggregates all occurrences of `(file, qualified_rule)`.
- **`:message`** — `message_regex` defaults to `Regexp.escape(message)` for exact message matching (editable to looser patterns by hand).

// Rigor's inlay hints (#2727): the per-kind settings the server reads, and
// the `Rigor: Toggle Inlay Hints` command, which shows or hides Rigor's hints
// without touching `editor.inlayHints.enabled` (that would hide every
// extension's). The kinds are specified in
// `docs/internal-spec/language-server.md` § "Inlay hints".
//
// Every kind is on by default (#3493): the server keeps each open
// document's scope index between requests, so the requests an editor sends
// on its own (on open, after an edit, on scroll) re-type a file only after
// it changed, and a request the editor cancels, or edits the document
// behind, is answered without running.

/** The kinds, as `rigor.inlayHints.<kind>` and the server spell them. */
export const INLAY_HINT_KINDS = [
  "variableTypes",
  "blockParameterTypes",
  "returnTypes",
  "parameterNames",
] as const;

/** The default of every `rigor.inlayHints.<kind>` setting (package.json). */
export const INLAY_HINT_DEFAULT = true;

/** The part of `WorkspaceConfiguration` this module reads. */
export interface KindReader {
  get<T>(key: string, fallback?: T): T | undefined;
}

/**
 * The `inlayHints` map sent to the server, one Boolean per kind: the
 * settings, or every kind on (`true`) or off (`false`) while the toggle
 * command overrides them.
 */
export function inlayHintKinds(
  cfg: KindReader,
  override?: boolean,
): Record<string, unknown> {
  const kinds: Record<string, unknown> = {};
  for (const kind of INLAY_HINT_KINDS) {
    kinds[kind] =
      override ?? cfg.get<unknown>(`inlayHints.${kind}`, INLAY_HINT_DEFAULT);
  }
  return kinds;
}

/** Whether the settings switch any kind on. */
export function anyKindOn(cfg: KindReader): boolean {
  return INLAY_HINT_KINDS.some(
    (kind) => cfg.get<unknown>(`inlayHints.${kind}`, INLAY_HINT_DEFAULT) === true,
  );
}

/**
 * `Rigor: Toggle Inlay Hints`, for the session: the first use turns every
 * kind on when the settings show none (and off when they show some), and
 * each later use flips that. While it hides them, the editor's requests are
 * answered with no hints instead of reaching the server.
 */
export class InlayHintToggle {
  private forced: boolean | undefined;
  private readonly refreshers = new Set<() => void>();

  /** `true` / `false` while the command overrides the settings, else undefined. */
  get override(): boolean | undefined {
    return this.forced;
  }

  /**
   * Flips what is shown, given whether hints show now under the settings,
   * asks every client to re-request, and returns the new state.
   */
  toggle(shownBySettings: boolean): boolean {
    this.forced = !(this.forced ?? shownBySettings);
    this.refresh();
    return this.forced;
  }

  /** Asks every registered client to re-request its hints. */
  refresh(): void {
    for (const refresh of [...this.refreshers]) {
      refresh();
    }
  }

  /** Registers a client's re-request; returns its removal. */
  register(refresh: () => void): { dispose(): void } {
    this.refreshers.add(refresh);
    return { dispose: () => this.refreshers.delete(refresh) };
  }

  /** The client middleware: no hints while hidden, the server's otherwise. */
  readonly provideInlayHints = <D, R, T, H>(
    document: D,
    range: R,
    token: T,
    next: (document: D, range: R, token: T) => H,
  ): H | [] => (this.forced === false ? [] : next(document, range, token));
}

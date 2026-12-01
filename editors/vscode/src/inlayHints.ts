// Rigor's inlay hints (#2727): the per-kind settings the server reads, and
// the `Rigor: Toggle Inlay Hints` command, which hides Rigor's hints without
// touching `editor.inlayHints.enabled` (that would hide every extension's).
// The kinds are specified in `docs/internal-spec/language-server.md`
// § "Inlay hints".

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

/** The `inlayHints` map sent to the server, one Boolean per kind. */
export function inlayHintKinds(cfg: KindReader): Record<string, unknown> {
  const kinds: Record<string, unknown> = {};
  for (const kind of INLAY_HINT_KINDS) {
    kinds[kind] = cfg.get<unknown>(`inlayHints.${kind}`, INLAY_HINT_DEFAULT);
  }
  return kinds;
}

/**
 * Shows or hides Rigor's hints in this window. Hiding answers the editor's
 * request with no hints instead of asking the server, so it takes effect at
 * once and leaves the settings, the server and other extensions alone. The
 * state lasts for the session.
 */
export class InlayHintToggle {
  private shown = true;
  private readonly refreshers = new Set<() => void>();

  get visible(): boolean {
    return this.shown;
  }

  /** Flips the state, asks every client to re-request, and returns it. */
  toggle(): boolean {
    this.shown = !this.shown;
    this.refresh();
    return this.shown;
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
  ): H | [] => (this.shown ? next(document, range, token) : []);
}

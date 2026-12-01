// The editor-presentation settings the language server accepts (#2726):
// which `rigor.*` settings reach the server, in what shape, and when a
// change is pushed. Kept apart from `extension.ts` so the unit tests can
// drive it.
//
// Only presentation reaches the server, never analysis semantics, so the
// same file gets the same diagnostics in every editor. The accepted keys
// are listed in `docs/internal-spec/language-server.md` § "Editor settings".

/** The part of `WorkspaceConfiguration` this module reads. */
export interface SettingsReader {
  get<T>(key: string, fallback?: T): T | undefined;
}

/** The server's `rigor` section. */
export interface EditorSettings {
  diagnostics: { minimumSeverity: string };
  inlayHints: Record<string, unknown>;
}

/**
 * Reads the presentation settings from a folder's `rigor` configuration.
 * The server validates the values and logs what it drops, so they are
 * passed as the user wrote them.
 */
export function editorSettings(cfg: SettingsReader): EditorSettings {
  return {
    diagnostics: {
      minimumSeverity: cfg.get<string>("diagnostics.minimumSeverity", "hint") ?? "hint",
    },
    inlayHints: cfg.get<Record<string, unknown>>("inlayHints", {}) ?? {},
  };
}

/** `initialize`'s `initializationOptions`. */
export function initializationOptions(cfg: SettingsReader): { rigor: EditorSettings } {
  return { rigor: editorSettings(cfg) };
}

/** A `workspace/didChangeConfiguration` notification's params. */
export function configurationParams(cfg: SettingsReader): {
  settings: { rigor: EditorSettings };
} {
  return { settings: { rigor: editorSettings(cfg) } };
}

/**
 * Decides whether a configuration change is pushed to a running server.
 *
 * Skipped while a restart is pending: a change to a setting that restarts
 * the servers also reaches the client's configuration listener, and a push
 * to a server that is being stopped races the stop (the client reports the
 * failed send). The restarted server reads the new settings from its
 * `initializationOptions` instead.
 *
 * Also skipped when the settings equal what the server already has: the
 * client pushes once right after it starts, with what `initialize` just
 * carried, and every `didChangeConfiguration` invalidates the server's
 * project context.
 */
export class ConfigurationPushGate {
  private restarts = 0;
  private readonly sent = new Map<string, string>();

  /**
   * Wrap a restart; pushes are held until it settles. The count rises
   * before `restart` is first awaited, so a push the same configuration
   * event triggers is already held.
   */
  async duringRestart<T>(restart: () => Promise<T>): Promise<T> {
    this.restarts++;
    try {
      return await restart();
    } finally {
      this.restarts--;
    }
  }

  /** True while a restart wrapped by `duringRestart` has not settled. */
  restartPending(): boolean {
    return this.restarts > 0;
  }

  /** What a started server received in `initializationOptions`. */
  started(key: string, settings: EditorSettings): void {
    this.sent.set(key, JSON.stringify(settings));
  }

  /** True when `settings` should be sent to the folder's server now. */
  shouldPush(key: string, settings: EditorSettings): boolean {
    if (this.restartPending()) {
      return false;
    }
    const json = JSON.stringify(settings);
    if (this.sent.get(key) === json) {
      return false;
    }
    this.sent.set(key, json);
    return true;
  }
}

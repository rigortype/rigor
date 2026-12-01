// The editor-presentation settings the language server accepts (#2726):
// which `rigor.*` settings reach the server, in what shape, and when a
// change is pushed. Kept apart from `extension.ts` so the unit tests can
// drive it.
//
// Only presentation reaches the server, never analysis semantics, so the
// same file gets the same diagnostics in every editor. The accepted keys
// are listed in `docs/internal-spec/language-server.md` § "Editor settings".

import { WorkspaceFolder, workspace } from "vscode";

import { inlayHintKinds } from "./inlayHints";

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
export function editorSettings(
  cfg: SettingsReader,
  inlayHintOverride?: boolean,
): EditorSettings {
  return {
    diagnostics: {
      minimumSeverity: cfg.get<string>("diagnostics.minimumSeverity", "hint") ?? "hint",
    },
    inlayHints: inlayHintKinds(cfg, inlayHintOverride),
  };
}

/** `initialize`'s `initializationOptions`. */
export function initializationOptions(
  cfg: SettingsReader,
  inlayHintOverride?: boolean,
): { rigor: EditorSettings } {
  return { rigor: editorSettings(cfg, inlayHintOverride) };
}

/** A `workspace/didChangeConfiguration` notification's params. */
export function configurationParams(
  cfg: SettingsReader,
  inlayHintOverride?: boolean,
): {
  settings: { rigor: EditorSettings };
} {
  return { settings: { rigor: editorSettings(cfg, inlayHintOverride) } };
}

/**
 * Decides whether a configuration change is pushed to a running server.
 *
 * Held while a restart is pending: a change to a setting that restarts
 * the servers also reaches the client's configuration listener, and a push
 * to a server that is being stopped races the stop (the client reports the
 * failed send). When the restart settles, every registered folder pushes
 * again, so a change made while a restarted server was already past its
 * `initialize` still reaches it.
 *
 * Skipped when the settings equal what the server already has: the client
 * pushes once right after it starts, with what `initialize` just carried,
 * and every `didChangeConfiguration` invalidates the server's project
 * context. The same check keeps the push after a restart idempotent.
 */
export class ConfigurationPushGate {
  private restarts = 0;
  private readonly sent = new Map<string, string>();
  private readonly pushers = new Map<string, () => Promise<void>>();

  /**
   * Wrap a restart; pushes are held until it settles. The count rises
   * before `restart` is first awaited, so a push the same configuration
   * event triggers is already held. When the last pending restart settles,
   * every registered folder pushes what it now has.
   */
  async duringRestart<T>(restart: () => Promise<T>): Promise<T> {
    this.restarts++;
    try {
      return await restart();
    } finally {
      this.restarts--;
      if (this.restarts === 0) {
        this.pushAll();
      }
    }
  }

  /** Asks every registered folder to push what it now has. */
  pushAll(): void {
    for (const push of [...this.pushers.values()]) {
      void push().catch(() => undefined);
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

  /** Register a folder's push for the re-check after a restart; returns its removal. */
  register(key: string, push: () => Promise<void>): { dispose(): void } {
    this.pushers.set(key, push);
    return {
      dispose: () => {
        if (this.pushers.get(key) === push) {
          this.pushers.delete(key);
          this.sent.delete(key);
        }
      },
    };
  }
}

/** Sends one notification on a folder's client. */
export type Notify = (method: string, params: unknown) => Promise<void>;

/**
 * The settings half of one folder's `LanguageClientOptions`, plus the push
 * it registers with the gate. Each folder runs its own server (#2720), so
 * everything is read for that folder's scope.
 */
export function folderSettings(
  folder: WorkspaceFolder,
  key: string,
  gate: ConfigurationPushGate,
  notify: Notify,
  inlayHintOverride: () => boolean | undefined = () => undefined,
): {
  clientOptions: {
    initializationOptions: () => { rigor: EditorSettings };
    middleware: { workspace: { didChangeConfiguration: () => Promise<void> } };
  };
  push: () => Promise<void>;
} {
  const read = () => workspace.getConfiguration("rigor", folder.uri);
  const push = async (): Promise<void> => {
    const cfg = read();
    const override = inlayHintOverride();
    if (!gate.shouldPush(key, editorSettings(cfg, override))) {
      return;
    }
    await notify(
      "workspace/didChangeConfiguration",
      configurationParams(cfg, override),
    );
  };
  return {
    clientOptions: {
      // A function, so the client's own restart after a crash sends the
      // settings as they are then.
      initializationOptions: () => {
        const options = initializationOptions(read(), inlayHintOverride());
        gate.started(key, options.rigor);
        return options;
      },
      middleware: {
        workspace: {
          // The client would send the whole `rigor` section, read for the
          // window's first folder; the server accepts only the presentation
          // keys, so send this folder's.
          didChangeConfiguration: push,
        },
      },
    },
    push,
  };
}

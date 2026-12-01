// Commands the server advertises, shared across every folder's server
// (#2728).
//
// VS Code commands live in one process-wide namespace, but the extension
// runs one server per Rigor folder. The stock execute-command feature of
// `vscode-languageclient` registers every advertised command on its own, so
// the second folder's server fails to start with "command … already exists".
// `SharedExecuteCommandFeature` replaces it: each command is registered with
// VS Code once, and an invocation goes to the server whose project root holds
// the active editor (the innermost, for nested roots), else to the first
// server that registered it.
//
// Ported from PHPantom's `SharedExecuteCommandFeature`
// (https://github.com/PHPantom-dev/phpantom_vsix, `src/serverCommands.ts`,
// MIT License), which fixed the same failure. Rigor matches by the project
// root its server is scoped to rather than by the workspace folder.

import * as path from "path";
import { Disposable, commands, window } from "vscode";
import {
  ClientCapabilities,
  DynamicFeature,
  ExecuteCommandRegistrationOptions,
  ExecuteCommandRequest,
  FeatureState,
  LSPAny,
  RegistrationData,
  RegistrationType,
  ServerCapabilities,
} from "vscode-languageclient/node";

/** The part of a `LanguageClient` the shared commands use. */
export interface CommandClient {
  readonly clientOptions: {
    middleware?: {
      executeCommand?: (
        command: string,
        args: LSPAny[],
        next: (command: string, args: LSPAny[]) => Promise<LSPAny>,
      ) => unknown;
    };
  };
  sendRequest(
    type: typeof ExecuteCommandRequest.type,
    params: { command: string; arguments: LSPAny[] },
  ): Promise<LSPAny>;
  handleFailedRequest<T>(
    type: typeof ExecuteCommandRequest.type,
    token: undefined,
    error: unknown,
    defaultValue: T,
  ): T;
}

/** A client that registered a command, and the project root it serves. */
interface CommandOwner {
  client: CommandClient;
  root: string;
}

interface SharedCommand {
  disposable: Disposable;
  owners: CommandOwner[];
}

const sharedCommands = new Map<string, SharedCommand>();

let nextRegistrationId = 1;

/**
 * The execute-command feature, sharing each command with the other folders'
 * clients instead of claiming it for one.
 */
export class SharedExecuteCommandFeature
  implements DynamicFeature<ExecuteCommandRegistrationOptions>
{
  private readonly registrations = new Map<string, string[]>();

  /**
   * @param root the project root the client's server is scoped to. Read when
   * the server's commands are registered: the client registers its features
   * from inside its own constructor, before a subclass has set any field.
   */
  constructor(
    private readonly client: CommandClient,
    private readonly root: () => string,
  ) {}

  get registrationType(): RegistrationType<ExecuteCommandRegistrationOptions> {
    return ExecuteCommandRequest.type;
  }

  getState(): FeatureState {
    return {
      kind: "workspace",
      id: this.registrationType.method,
      registrations: this.registrations.size > 0,
    };
  }

  fillClientCapabilities(capabilities: ClientCapabilities): void {
    capabilities.workspace ??= {};
    capabilities.workspace.executeCommand ??= {};
    capabilities.workspace.executeCommand.dynamicRegistration = true;
  }

  initialize(capabilities: ServerCapabilities): void {
    if (!capabilities.executeCommandProvider) {
      return;
    }
    this.register({
      id: `rigor-execute-command-${nextRegistrationId++}`,
      registerOptions: { ...capabilities.executeCommandProvider },
    });
  }

  register(data: RegistrationData<ExecuteCommandRegistrationOptions>): void {
    const names = data.registerOptions.commands ?? [];
    for (const name of names) {
      claimCommand(name, { client: this.client, root: this.root() });
    }
    this.registrations.set(data.id, [...names]);
  }

  unregister(id: string): void {
    const names = this.registrations.get(id);
    if (!names) {
      return;
    }
    this.registrations.delete(id);
    for (const name of names) {
      releaseCommand(name, this.client);
    }
  }

  clear(): void {
    for (const id of [...this.registrations.keys()]) {
      this.unregister(id);
    }
  }
}

function claimCommand(name: string, owner: CommandOwner): void {
  const existing = sharedCommands.get(name);
  if (existing) {
    if (!existing.owners.some((o) => o.client === owner.client)) {
      existing.owners.push(owner);
    }
    return;
  }
  const owners: CommandOwner[] = [owner];
  const disposable = commands.registerCommand(name, (...args: LSPAny[]) =>
    executeCommand(name, owners, args),
  );
  sharedCommands.set(name, { disposable, owners });
}

function releaseCommand(name: string, client: CommandClient): void {
  const shared = sharedCommands.get(name);
  if (!shared) {
    return;
  }
  const index = shared.owners.findIndex((o) => o.client === client);
  if (index !== -1) {
    shared.owners.splice(index, 1);
  }
  if (shared.owners.length === 0) {
    shared.disposable.dispose();
    sharedCommands.delete(name);
  }
}

function executeCommand(
  name: string,
  owners: CommandOwner[],
  args: LSPAny[],
): unknown {
  const client = pickOwner(owners)?.client;
  if (!client) {
    return undefined;
  }
  const send = (command: string, sendArgs: LSPAny[]): Promise<LSPAny> =>
    client
      .sendRequest(ExecuteCommandRequest.type, { command, arguments: sendArgs })
      .then(undefined, (error) =>
        client.handleFailedRequest(ExecuteCommandRequest.type, undefined, error, undefined),
      );
  const middleware = client.clientOptions.middleware?.executeCommand;
  return middleware ? middleware(name, args, send) : send(name, args);
}

/**
 * The server an invocation belongs to: the one whose project root holds the
 * active editor's file (the innermost when roots nest), else the first that
 * registered the command (a command run from a menu or another view).
 */
export function pickOwner<O extends { root: string }>(owners: O[]): O | undefined {
  if (owners.length <= 1) {
    return owners[0];
  }
  const uri = window.activeTextEditor?.document.uri;
  let best: O | undefined;
  if (uri?.scheme === "file") {
    for (const owner of owners) {
      if (holds(owner.root, uri.fsPath) && (!best || owner.root.length > best.root.length)) {
        best = owner;
      }
    }
  }
  return best ?? owners[0];
}

function holds(root: string, file: string): boolean {
  const relative = path.relative(root, file);
  return relative !== "" && !relative.startsWith("..") && !path.isAbsolute(relative);
}

/** Drops every shared command; for tests. */
export function resetSharedCommands(): void {
  for (const shared of sharedCommands.values()) {
    shared.disposable.dispose();
  }
  sharedCommands.clear();
}

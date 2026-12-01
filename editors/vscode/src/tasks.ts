// `rigor check` as a VS Code task. The task runs the same `rigor` that the
// language server resolves (`resolveRigor`), from the same project root, in a
// pseudoterminal that parses its text output (see `checkTask`). The problems
// it reports carry `source: "rigor check"`, apart from the server's
// `source: "rigor"`.

import * as fs from "fs";
import * as path from "path";
import {
  CustomExecution,
  Diagnostic,
  Disposable,
  EventEmitter,
  ExtensionContext,
  OutputChannel,
  ProcessExecution,
  Pseudoterminal,
  QuickPickItem,
  ShellExecution,
  Task,
  TaskDefinition,
  TaskProvider,
  WorkspaceFolder,
  commands,
  tasks,
  window,
  workspace,
} from "vscode";
import { CheckFinding, LineSplitter, completedRun, parseCheckLine, toUtf16Columns } from "./checkOutput";
import {
  CheckResults,
  collectionSink,
  createCheckCollection,
  groupFindings,
} from "./checkResults";
import {
  ResolvedServer,
  configArgs,
  projectRoot,
  shouldManageFolder,
  useShell,
} from "./discovery";
import { killTree, spawnCli } from "./proc";
import { Resolution, describeCandidate, peekResolution, resolveRigor } from "./resolve";

const TASK_TYPE = "rigor";
const TASK_SOURCE = "rigor";
const PROBLEM_MATCHER = "$rigor";

function definedEnv(env: NodeJS.ProcessEnv): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(env)) {
    if (value !== undefined) {
      out[key] = value;
    }
  }
  return out;
}

/**
 * The pre-#2794 form of the task, for a `tasks.json` entry without a
 * `folder`: a shell or process execution scoped to its folder, with the
 * contributed `$rigor` problem matcher. Its problems share the matcher's
 * owner, so another such task's run replaces them; but two entries with the
 * same definition each run in their own folder, which a pseudoterminal
 * cannot promise (VS Code finds it by definition).
 */
export function shellCheckTask(
  folder: WorkspaceFolder,
  label: string,
  server: ResolvedServer,
  definition: TaskDefinition,
): Task {
  const root = projectRoot(folder) ?? folder.uri.fsPath;
  const args = [...server.prefixArgs, "check", ...configArgs(folder)];
  // On Windows `bundle` and the version-manager shim are .cmd or .bat files,
  // which only a shell can start. The managed kind (ADR-27 WD10) runs under
  // its own Bundler environment.
  const env = server.env ? definedEnv(server.env) : undefined;
  const execution = useShell(server)
    ? new ShellExecution(server.command, args, { cwd: root, env })
    : new ProcessExecution(server.command, args, { cwd: root, env });
  return new Task(definition, folder, label, TASK_SOURCE, execution, PROBLEM_MATCHER);
}

/** Check results of every folder, in the one `rigor check` collection. */
let results: CheckResults<Diagnostic> | undefined;

function readBytes(file: string): Uint8Array | undefined {
  try {
    return fs.readFileSync(file);
  } catch {
    return undefined;
  }
}

function openText(file: string): string | undefined {
  return workspace.textDocuments.find((doc) => doc.uri.scheme === "file" && doc.uri.fsPath === file)?.getText();
}

function folderKey(folder: WorkspaceFolder): string {
  return folder.uri.toString();
}

/**
 * The `folder` property of a provided task's definition, which tells two
 * folders' tasks apart (VS Code finds a pseudoterminal by definition). The
 * folder's name when no other workspace folder has it; otherwise the
 * folder's path relative to the directory of the `.code-workspace` file,
 * with `/` separators, which is the same on every machine and survives a
 * reorder. A workspace without a file (an untitled one) falls back to the
 * absolute path.
 */
export function definitionKey(folder: WorkspaceFolder): string {
  const all = workspace.workspaceFolders ?? [];
  if (all.filter((f) => f.name === folder.name).length <= 1) {
    return folder.name;
  }
  const file = workspace.workspaceFile;
  if (file && file.scheme === "file") {
    return path.relative(path.dirname(file.fsPath), folder.uri.fsPath).split(path.sep).join("/");
  }
  return folder.uri.fsPath;
}

/** Why no `rigor` runs in `folder`, as the lines the task prints. */
function failureLines(folder: WorkspaceFolder, res: Resolution): string[] {
  return [
    `Rigor: could not run Rigor in ${folder.name}.`,
    ...(res.hint ? [res.hint] : []),
    ...res.rejected.map((r) => `  rejected ${describeCandidate(r.server)}: ${r.reason}`),
    'Fix the setup, then run "Rigor: Restart Server".',
  ];
}

/**
 * The task for a folder-less entry whose Rigor could not be found: a process
 * that prints why on stderr and exits 1. It is the extension host's own
 * executable run as Node (`ELECTRON_RUN_AS_NODE`), which needs no shell, so
 * it behaves alike on POSIX and Windows, and, unlike a pseudoterminal, it
 * does not collide with another folder's entry of the same definition.
 */
export function failureTask(
  folder: WorkspaceFolder,
  label: string,
  definition: TaskDefinition,
  lines: string[],
): Task {
  const root = projectRoot(folder) ?? folder.uri.fsPath;
  const script = "process.stderr.write(process.argv[1] + '\\n'); process.exit(1);";
  const execution = new ProcessExecution(process.execPath, ["-e", script, lines.join("\n")], {
    cwd: root,
    env: { ELECTRON_RUN_AS_NODE: "1" },
  });
  return new Task(definition, folder, label, TASK_SOURCE, execution);
}

/**
 * The `rigor: check` task for one managed folder, always a pseudoterminal.
 * It waits for the folder's discovery, runs the resolved `rigor check` in
 * the project root and echoes its output. It parses the output itself
 * rather than through a problem matcher, whose owner is static and would
 * make folders clear each other's problems (#2747); a folder's run replaces
 * only that folder's results. After a failed walk it prints why and exits 1,
 * so the task is never missing and never runs a Rigor discovery rejected (a
 * failed pinned bundle must not become an unpinned run). It closes with
 * `rigor check`'s exit code.
 */
export function checkTask(
  folder: WorkspaceFolder,
  label: string,
  output: OutputChannel,
  definition: TaskDefinition = { type: TASK_TYPE, command: "check", folder: definitionKey(folder) },
): Task {
  const root = projectRoot(folder) ?? folder.uri.fsPath;
  const execution = new CustomExecution(async (): Promise<Pseudoterminal> => {
    const write = new EventEmitter<string>();
    const close = new EventEmitter<number>();
    let child: ReturnType<typeof spawnCli> | undefined;
    let closed = false;
    const findings: CheckFinding[] = [];
    // Findings are on stdout; stderr is echoed but not parsed.
    const splitter = new LineSplitter();
    const take = (lines: string[]): void => {
      for (const line of lines) {
        const finding = parseCheckLine(line, root);
        if (finding) {
          findings.push(finding);
        }
      }
    };
    const finish = (code: number): void => {
      if (!closed) {
        closed = true;
        close.fire(code);
      }
    };
    const crlf = (text: string): string => text.replace(/\r?\n/g, "\r\n");
    return {
      onDidWrite: write.event,
      onDidClose: close.event,
      open: () => {
        void resolveRigor(folder, output).then((res) => {
          if (closed) {
            return;
          }
          if (!res.probe.ok && !res.probe.tooOld) {
            write.fire(crlf(`${failureLines(folder, res).join("\n")}\n`));
            finish(1);
            return;
          }
          const server = res.server;
          const args = [...server.prefixArgs, "check", ...configArgs(folder)];
          child = spawnCli(server.command, args, root, {
            shell: useShell(server),
            env: server.env,
          });
          // Decode as UTF-8 here, so a character split across chunks is whole.
          child.stdout?.setEncoding("utf8");
          child.stderr?.setEncoding("utf8");
          child.stdout?.on("data", (text: string) => {
            write.fire(crlf(text));
            take(splitter.push(text));
          });
          child.stderr?.on("data", (text: string) => write.fire(crlf(text)));
          child.on("error", (err) => {
            write.fire(crlf(`${String(err)}\n`));
            finish(1);
          });
          child.on("close", (code) => {
            // Only a run that finished replaces the folder's results (exit
            // 0 or 1). A cancel, a spawn or discovery failure, a signal, or
            // a usage/internal error (64, 70) or 127 keeps the earlier ones.
            if (!closed && completedRun(code)) {
              take(splitter.flush());
              // `rigor check` prints byte columns; VS Code counts UTF-16
              // code units. Each file is read as the run just read it.
              results?.replace(folderKey(folder), groupFindings(toUtf16Columns(findings, readBytes, openText)));
            }
            finish(code ?? 1);
          });
        });
      },
      close: () => {
        if (child) {
          killTree(child);
        }
        finish(130);
      },
    };
  });
  return new Task(
    definition,
    folder,
    label,
    TASK_SOURCE,
    execution,
  );
}

/**
 * One `rigor: check` task per folder the extension manages. Untrusted
 * workspaces get none: the task spawns `bundle exec rigor` from the
 * workspace, as the language server does.
 */
export class RigorCheckTaskProvider implements TaskProvider {
  private readonly warned = new Set<string>();

  constructor(private readonly output: OutputChannel) {}

  /**
   * Never waits for a discovery walk, which can take seconds per
   * candidate: the task waits for it when it runs.
   */
  provideTasks(): Task[] {
    if (!workspace.isTrusted) {
      return [];
    }
    const folders = (workspace.workspaceFolders ?? []).filter((folder) =>
      shouldManageFolder(folder),
    );
    const out: Task[] = [];
    for (const folder of folders) {
      const label = folders.length > 1 ? `check (${folder.name})` : "check";
      // Starts the folder's walk; the task itself waits for it.
      peekResolution(folder, this.output);
      out.push(checkTask(folder, label, this.output));
    }
    return out;
  }

  /**
   * A `tasks.json` entry `{ "type": "rigor", "command": "check" }` in a
   * managed folder. Without a `folder` property it runs as a shell or
   * process execution with the `$rigor` matcher, as before #2747 (see
   * `shellCheckTask`); with one it is the per-folder pseudoterminal. Either
   * way the task keeps its own definition, which is what VS Code matches
   * it by. The shell form needs the resolved rigor, so this waits for the
   * folder's discovery; it falls back to the pseudoterminal, which reports
   * a failed walk, when no rigor runs.
   */
  async resolveTask(task: Task): Promise<Task | undefined> {
    const folder = taskFolder(task);
    if (
      !workspace.isTrusted ||
      !folder ||
      task.definition.type !== TASK_TYPE ||
      task.definition.command !== "check" ||
      !shouldManageFolder(folder)
    ) {
      return undefined;
    }
    // Only an entry whose `folder` is its own folder's key may be the
    // pseudoterminal: any other has a definition another entry can share.
    if (task.definition.folder === definitionKey(folder)) {
      return checkTask(folder, task.name, this.output, task.definition);
    }
    if (task.definition.folder !== undefined) {
      const note = `${folder.name}:${String(task.definition.folder)}`;
      if (!this.warned.has(note)) {
        this.warned.add(note);
        this.output.appendLine(
          `Rigor: the rigor task "${task.name}" in ${folder.name} has folder "${String(task.definition.folder)}", ` +
            `which is not this folder's key "${definitionKey(folder)}"; it runs without per-folder results.`,
        );
      }
    }
    const res = await resolveRigor(folder, this.output);
    if (res.probe.ok || res.probe.tooOld) {
      return shellCheckTask(folder, task.name, res.server, task.definition);
    }
    return failureTask(folder, task.name, task.definition, failureLines(folder, res));
  }
}

/** The folder a provided task is scoped to; `TaskScope` numbers are not one. */
function taskFolder(task: Task): WorkspaceFolder | undefined {
  const scope = task.scope;
  return typeof scope === "object" ? scope : undefined;
}

/**
 * Run the check for the folder of the active editor, or ask which folder
 * when the active file is in none of them.
 */
async function checkWorkspace(): Promise<void> {
  if (!workspace.isTrusted) {
    void window.showWarningMessage(
      "Rigor: this workspace is not trusted, so rigor check does not run here. Trust the workspace to check it.",
    );
    return;
  }
  // A command may wait: finish each managed folder's discovery first, so
  // the provider below has every folder's task.
  if (output) {
    const managed = (workspace.workspaceFolders ?? []).filter((folder) =>
      shouldManageFolder(folder),
    );
    const resolutions = await Promise.all(
      managed.map((folder) => resolveRigor(folder, output!)),
    );
    const failedNames = managed
      .filter((_, i) => !resolutions[i].probe.ok && !resolutions[i].probe.tooOld)
      .map((folder) => folder.name);
    if (failedNames.length > 0) {
      void window
        .showErrorMessage(
          `Rigor: could not run Rigor in ${failedNames.join(", ")}, so rigor check cannot check ` +
            `${failedNames.length === 1 ? "it" : "them"}. The Rigor output lists what was tried; ` +
            'fix the setup, then run "Rigor: Restart Server".',
          "Show Output",
        )
        .then((choice) => choice && output?.show());
      if (failedNames.length === managed.length) {
        return;
      }
    }
  }
  const all = (await tasks.fetchTasks({ type: TASK_TYPE })).filter(
    (task) => taskFolder(task) !== undefined,
  );
  if (all.length === 0) {
    void window.showInformationMessage(
      "Rigor: no folder in this workspace uses Rigor, so there is nothing to check.",
    );
    return;
  }

  const active = window.activeTextEditor?.document.uri;
  const activeFolder = active ? workspace.getWorkspaceFolder(active) : undefined;
  let chosen: Task | undefined;
  if (all.length === 1) {
    chosen = all[0];
  } else {
    const match = all.find(
      (task) =>
        activeFolder !== undefined &&
        taskFolder(task)?.uri.toString() === activeFolder.uri.toString(),
    );
    if (match) {
      chosen = match;
    } else {
      const items: (QuickPickItem & { task: Task })[] = all.map((task) => ({
        label: task.name,
        description: taskFolder(task)?.name,
        task,
      }));
      const picked = await window.showQuickPick(items, {
        placeHolder: "Run rigor check for which folder?",
      });
      chosen = picked?.task;
    }
  }
  if (chosen) {
    await tasks.executeTask(chosen);
  }
}

/**
 * Register the `rigor` task provider and the `Rigor: Check Workspace`
 * command. Called once from `activate`.
 */
let output: OutputChannel | undefined;

export function registerTasks(
  context: ExtensionContext,
  channel: OutputChannel,
): void {
  output = channel;
  const collection = createCheckCollection();
  results = new CheckResults(collectionSink(collection));
  const provider: Disposable = tasks.registerTaskProvider(
    TASK_TYPE,
    new RigorCheckTaskProvider(channel),
  );
  context.subscriptions.push(
    provider,
    collection,
    { dispose: () => (results = undefined) },
    commands.registerCommand("rigor.checkWorkspace", () => checkWorkspace()),
    commands.registerCommand("rigor.clearCheckResults", () => results?.clearAll()),
    workspace.onDidChangeWorkspaceFolders(() => pruneCheckResults()),
  );
}

/**
 * Drop the results of folders that left the workspace or are no longer
 * managed. Called when the workspace folders change and after each sync.
 */
export function pruneCheckResults(): void {
  if (!results) {
    return;
  }
  const managed = new Set(
    (workspace.workspaceFolders ?? [])
      .filter((folder) => shouldManageFolder(folder))
      .map(folderKey),
  );
  for (const key of results.folders()) {
    if (!managed.has(key)) {
      results.clear(key);
    }
  }
}

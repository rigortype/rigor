// The server's advertised commands across several folders' servers (#2728).

import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";

import { Uri, commands, window } from "vscode";
import {
  SharedExecuteCommandFeature,
  pickOwner,
  resetSharedCommands,
} from "../src/serverCommands";
import { RigorLanguageClient } from "../src/extension";
import { stub } from "./vscode-stub";

const COMMAND = "rigor.server.openRuleDocumentation";

/** A client standing in for one folder's `LanguageClient`. */
function fakeClient(name: string, sent: string[]) {
  return {
    clientOptions: {},
    sendRequest: (_type: unknown, params: { command: string; arguments: unknown[] }) => {
      sent.push(`${name}:${params.command}:${String(params.arguments[0])}`);
      return Promise.resolve(null);
    },
    handleFailedRequest: <T>(_t: unknown, _k: undefined, _e: unknown, fallback: T) => fallback,
  };
}

function startServer(name: string, root: string, sent: string[]) {
  const feature = new SharedExecuteCommandFeature(fakeClient(name, sent) as never, () => root);
  feature.initialize({ executeCommandProvider: { commands: [COMMAND] } });
  return feature;
}

function activate(file: string | undefined): void {
  (window as { activeTextEditor: unknown }).activeTextEditor =
    file === undefined ? undefined : { document: { uri: Uri.file(file) } };
}

beforeEach(() => {
  stub.strictCommands = true;
});

afterEach(() => {
  resetSharedCommands();
  activate(undefined);
  stub.reset();
});

describe("SharedExecuteCommandFeature", () => {
  it("lets two folders' servers advertise the same command without colliding", async () => {
    // The stub refuses a second registration of one id, as VS Code does.
    stub.commandHandlers.set("x", () => undefined);
    assert.throws(() => commands.registerCommand("x", () => undefined), /already exists/);
    stub.commandHandlers.delete("x");

    const sent: string[] = [];
    startServer("a", "/ws/a", sent);
    assert.doesNotThrow(() => startServer("b", "/ws/b", sent));

    activate("/ws/b/lib/x.rb");
    await stub.commandHandlers.get(COMMAND)!("call.undefined-method");
    activate("/ws/a/x.rb");
    await stub.commandHandlers.get(COMMAND)!("flow.dead-assignment");

    assert.deepEqual(sent, [
      `b:${COMMAND}:call.undefined-method`,
      `a:${COMMAND}:flow.dead-assignment`,
    ]);
  });

  it("keeps the command while another server still has it, and drops it with the last", () => {
    const sent: string[] = [];
    const a = startServer("a", "/ws/a", sent);
    const b = startServer("b", "/ws/b", sent);

    a.clear();
    assert.ok(stub.commandHandlers.has(COMMAND));
    b.clear();
    assert.ok(!stub.commandHandlers.has(COMMAND));
    assert.doesNotThrow(() => startServer("c", "/ws/c", sent));
  });

  it("asks for dynamic registration", () => {
    const capabilities: { workspace?: { executeCommand?: { dynamicRegistration?: boolean } } } = {};
    new SharedExecuteCommandFeature(fakeClient("a", []) as never, () => "/ws/a").fillClientCapabilities(
      capabilities as never,
    );
    assert.equal(capabilities.workspace?.executeCommand?.dynamicRegistration, true);
  });
});

describe("pickOwner", () => {
  const owners = [{ root: "/ws" }, { root: "/ws/nested" }, { root: "/other" }];

  it("picks the innermost root holding the active file", () => {
    activate("/ws/nested/a.rb");
    assert.equal(pickOwner(owners), owners[1]);
    activate("/ws/a.rb");
    assert.equal(pickOwner(owners), owners[0]);
  });

  it("falls back to the first owner when no root holds the active file, or nothing is active", () => {
    activate("/elsewhere/a.rb");
    assert.equal(pickOwner(owners), owners[0]);
    activate("/ws-sibling/a.rb");
    assert.equal(pickOwner(owners), owners[0]);
    activate(undefined);
    assert.equal(pickOwner(owners), owners[0]);
  });
});

describe("RigorLanguageClient", () => {
  it("registers the shared execute-command feature in place of the stock one, and every other feature as given", () => {
    const client = new (RigorLanguageClient as unknown as new () => {
      features: unknown[];
      registerFeature(feature: unknown): void;
    })();
    const stock = { registrationType: { method: "workspace/executeCommand" } };
    const hover = { registrationType: { method: "textDocument/hover" } };
    client.registerFeature(stock);
    client.registerFeature(hover);

    assert.equal(client.features.length, 2);
    assert.ok(client.features[0] instanceof SharedExecuteCommandFeature);
    assert.equal(client.features[1], hover);
  });
});

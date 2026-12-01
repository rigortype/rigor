// The editor-presentation settings sent to the language server (#2726):
// their wire shape, and when a change is pushed.

import assert from "node:assert/strict";
import { beforeEach, describe, it } from "node:test";

import {
  ConfigurationPushGate,
  configurationParams,
  editorSettings,
  folderSettings,
  initializationOptions,
} from "../src/editorSettings";
import { onConfigChange, pushGate } from "../src/extension";
import { Uri, addFolder, stub } from "./vscode-stub";

const reader = (values: Record<string, unknown>) => ({
  get<T>(key: string, fallback?: T): T | undefined {
    return (key in values ? values[key] : fallback) as T | undefined;
  },
});

describe("editorSettings", () => {
  it("reads only the presentation keys, with their defaults", () => {
    const cfg = reader({ "server.path": "/bin/rigor", enable: true });
    assert.deepEqual(editorSettings(cfg), {
      diagnostics: { minimumSeverity: "hint" },
      inlayHints: {
        variableTypes: false,
        blockParameterTypes: false,
        returnTypes: false,
        parameterNames: false,
      },
    });
  });

  // spec/rigor/language_server/server_spec.rb § "editor settings" pins the
  // server reading this shape.
  it("wraps the section in `rigor` for initialize and didChangeConfiguration", () => {
    const cfg = reader({
      "diagnostics.minimumSeverity": "error",
      "inlayHints.parameterNames": true,
    });
    const section = {
      diagnostics: { minimumSeverity: "error" },
      inlayHints: {
        variableTypes: false,
        blockParameterTypes: false,
        returnTypes: false,
        parameterNames: true,
      },
    };
    assert.deepEqual(initializationOptions(cfg), { rigor: section });
    assert.deepEqual(configurationParams(cfg), { settings: { rigor: section } });
  });
});

describe("the toggle's override", () => {
  it("sends every kind as the override says, whatever the settings", () => {
    const cfg = reader({ "inlayHints.parameterNames": true });
    assert.deepEqual(configurationParams(cfg, true).settings.rigor.inlayHints, {
      variableTypes: true,
      blockParameterTypes: true,
      returnTypes: true,
      parameterNames: true,
    });
    assert.deepEqual(
      Object.values(initializationOptions(cfg, false).rigor.inlayHints),
      [false, false, false, false],
    );
  });
});

describe("ConfigurationPushGate", () => {
  const warning = editorSettings(reader({ "diagnostics.minimumSeverity": "warning" }));
  const error = editorSettings(reader({ "diagnostics.minimumSeverity": "error" }));

  it("skips the push that repeats what initialize carried", () => {
    const gate = new ConfigurationPushGate();
    gate.started("a", warning);
    assert.equal(gate.shouldPush("a", warning), false);
    assert.equal(gate.shouldPush("a", error), true);
    assert.equal(gate.shouldPush("a", error), false);
  });

  it("keeps each folder's server apart", () => {
    const gate = new ConfigurationPushGate();
    gate.started("a", warning);
    assert.equal(gate.shouldPush("b", warning), true);
  });

  it("holds every push while a restart is pending, from the moment it begins", async () => {
    const gate = new ConfigurationPushGate();
    gate.started("a", warning);
    let finish!: () => void;
    const restart = gate.duringRestart(() => new Promise<void>((r) => (finish = r)));
    assert.equal(gate.shouldPush("a", error), false);
    finish();
    await restart;
    assert.equal(gate.shouldPush("a", error), true);
  });

  it("releases the hold when the restart fails", async () => {
    const gate = new ConfigurationPushGate();
    await assert.rejects(gate.duringRestart(() => Promise.reject(new Error("x"))));
    assert.equal(gate.restartPending(), false);
  });
});

describe("folderSettings", () => {
  type Sent = { method: string; params: unknown };
  let sent: Sent[];
  const notify = async (method: string, params: unknown): Promise<void> => {
    sent.push({ method, params });
  };
  const severity = (folder: { uri: Uri }, value: string) =>
    stub.setFor(folder.uri, "rigor.diagnostics.minimumSeverity", value);
  const pushed = (value: string) => ({
    method: "workspace/didChangeConfiguration",
    params: {
      settings: {
        rigor: {
          diagnostics: { minimumSeverity: value },
          inlayHints: {
            variableTypes: false,
            blockParameterTypes: false,
            returnTypes: false,
            parameterNames: false,
          },
        },
      },
    },
  });

  beforeEach(() => {
    stub.reset();
    sent = [];
  });

  it("reads initializationOptions for its own folder", () => {
    const a = addFolder("/w/a");
    const b = addFolder("/w/b");
    severity(a, "error");
    severity(b, "warning");
    const gate = new ConfigurationPushGate();
    const options = (f: typeof a) =>
      folderSettings(f, f.uri.toString(), gate, notify).clientOptions.initializationOptions();
    assert.equal(options(a).rigor.diagnostics.minimumSeverity, "error");
    assert.equal(options(b).rigor.diagnostics.minimumSeverity, "warning");
  });

  it("pushes its own folder's settings, and only when they changed", async () => {
    const a = addFolder("/w/a");
    const b = addFolder("/w/b");
    severity(a, "error");
    severity(b, "info");
    const gate = new ConfigurationPushGate();
    const settings = folderSettings(a, a.uri.toString(), gate, notify);
    settings.clientOptions.initializationOptions();
    const middleware = settings.clientOptions.middleware.workspace.didChangeConfiguration;

    await middleware();
    assert.deepEqual(sent, []);
    severity(a, "warning");
    await middleware();
    assert.deepEqual(sent, [pushed("warning")]);
  });

  it("pushes a change held during a restart once the restart settles", async () => {
    const a = addFolder("/w/a");
    const gate = new ConfigurationPushGate();
    const settings = folderSettings(a, a.uri.toString(), gate, notify);
    gate.register(a.uri.toString(), settings.push);
    let finish!: () => void;
    const restart = gate.duringRestart(() => new Promise<void>((r) => (finish = r)));
    // The restarted server read its initializationOptions, then the setting changed.
    settings.clientOptions.initializationOptions();
    severity(a, "error");
    await settings.clientOptions.middleware.workspace.didChangeConfiguration();
    assert.deepEqual(sent, []);

    finish();
    await restart;
    await new Promise((r) => setImmediate(r));
    assert.deepEqual(sent, [pushed("error")]);
  });

  it("forgets a folder whose registration is disposed", async () => {
    const a = addFolder("/w/a");
    const gate = new ConfigurationPushGate();
    const settings = folderSettings(a, a.uri.toString(), gate, notify);
    gate.register(a.uri.toString(), settings.push).dispose();
    severity(a, "error");
    await gate.duringRestart(async () => undefined);
    await new Promise((r) => setImmediate(r));
    assert.deepEqual(sent, []);
  });
});

describe("onConfigChange", () => {
  it("holds the configuration push from the moment a restart setting changes", async () => {
    stub.reset();
    stub.trusted = false;
    onConfigChange({
      affectsConfiguration: (section: string) => section === "rigor.server.path",
    } as never);
    assert.equal(pushGate.restartPending(), true);
    // The gate calls every registered push when the restart settles; bounded so a broken gate fails, not hangs.
    await new Promise<void>((resolve) => {
      const timer = setTimeout(resolve, 10000);
      const registration = pushGate.register("probe", async () => {
        clearTimeout(timer);
        registration.dispose();
        resolve();
      });
    });
    assert.equal(pushGate.restartPending(), false);
  });

  it("does not hold pushes for a presentation-only change", () => {
    stub.reset();
    onConfigChange({
      affectsConfiguration: (section: string) => section === "rigor.diagnostics.minimumSeverity",
    } as never);
    assert.equal(pushGate.restartPending(), false);
  });
});

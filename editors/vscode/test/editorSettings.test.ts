// The editor-presentation settings sent to the language server (#2726):
// their wire shape, and when a change is pushed.

import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  ConfigurationPushGate,
  configurationParams,
  editorSettings,
  initializationOptions,
} from "../src/editorSettings";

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
      inlayHints: {},
    });
  });

  // spec/rigor/language_server/server_spec.rb § "editor settings" pins the
  // server reading this shape.
  it("wraps the section in `rigor` for initialize and didChangeConfiguration", () => {
    const cfg = reader({
      "diagnostics.minimumSeverity": "error",
      inlayHints: { parameterNames: false },
    });
    const section = {
      diagnostics: { minimumSeverity: "error" },
      inlayHints: { parameterNames: false },
    };
    assert.deepEqual(initializationOptions(cfg), { rigor: section });
    assert.deepEqual(configurationParams(cfg), { settings: { rigor: section } });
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

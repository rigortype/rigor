// `Rigor: Toggle Inlay Hints` and the per-kind settings (#2727).

import assert from "node:assert/strict";
import { describe, it } from "node:test";

import {
  INLAY_HINT_KINDS,
  InlayHintToggle,
  anyKindOn,
  inlayHintKinds,
} from "../src/inlayHints";

const pkg = require("../package.json");

describe("inlayHintKinds", () => {
  it("sends every kind, each defaulting as package.json does", () => {
    const properties = pkg.contributes.configuration.properties;
    const declared = Object.keys(properties)
      .filter((key) => key.startsWith("rigor.inlayHints."))
      .map((key) => key.slice("rigor.inlayHints.".length));
    assert.deepEqual(declared, [...INLAY_HINT_KINDS]);

    const kinds = inlayHintKinds({ get: <T>(_key: string, fallback?: T) => fallback });
    for (const kind of INLAY_HINT_KINDS) {
      assert.equal(kinds[kind], properties[`rigor.inlayHints.${kind}`].default);
    }
  });

  it("declares the toggle command", () => {
    assert.ok(
      pkg.contributes.commands.some(
        (c: { command: string; title: string }) =>
          c.command === "rigor.toggleInlayHints" && c.title === "Toggle Inlay Hints",
      ),
    );
  });
});

describe("InlayHintToggle", () => {
  const next = () => ["hint"];
  const ask = (toggle: InlayHintToggle) =>
    toggle.provideInlayHints("doc", "range", "token", next);

  it("turns every kind off first under the defaults, which show every kind", () => {
    const toggle = new InlayHintToggle();
    const defaults = { get: <T>(_key: string, fallback?: T) => fallback };
    assert.equal(anyKindOn(defaults), true);

    assert.equal(toggle.toggle(anyKindOn(defaults)), false);
    assert.deepEqual(ask(toggle), []);
  });

  it("turns every kind on first when the settings show none, then flips", () => {
    const toggle = new InlayHintToggle();
    const none = {
      get: <T>(key: string, fallback?: T) =>
        (key.startsWith("inlayHints.") ? false : fallback) as T | undefined,
    };
    assert.equal(toggle.override, undefined);
    assert.deepEqual(ask(toggle), ["hint"]);

    assert.equal(toggle.toggle(anyKindOn(none)), true);
    assert.deepEqual(inlayHintKinds(none, toggle.override), {
      variableTypes: true,
      blockParameterTypes: true,
      returnTypes: true,
      parameterNames: true,
    });
    assert.deepEqual(ask(toggle), ["hint"]);

    assert.equal(toggle.toggle(anyKindOn(none)), false);
    assert.deepEqual(Object.values(inlayHintKinds(none, toggle.override)), [false, false, false, false]);
    assert.deepEqual(ask(toggle), []);
  });

  it("turns them off first when the settings show some", () => {
    const toggle = new InlayHintToggle();
    const some = {
      get: <T>(key: string, fallback?: T) =>
        (key === "inlayHints.returnTypes" ? true : fallback) as T | undefined,
    };
    assert.equal(toggle.toggle(anyKindOn(some)), false);
    assert.deepEqual(ask(toggle), []);
  });

  it("asks every registered client to re-request on a flip, until it is removed", () => {
    const toggle = new InlayHintToggle();
    let refreshed = 0;
    const registration = toggle.register(() => refreshed++);

    toggle.toggle(false);
    registration.dispose();
    toggle.toggle(false);

    assert.equal(refreshed, 1);
  });
});

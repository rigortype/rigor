// `Rigor: Toggle Inlay Hints` and the per-kind settings (#2727).

import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { INLAY_HINT_KINDS, InlayHintToggle, inlayHintKinds } from "../src/inlayHints";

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

  it("passes the request to the server while shown and answers none while hidden", () => {
    const toggle = new InlayHintToggle();
    assert.deepEqual(toggle.provideInlayHints("doc", "range", "token", next), ["hint"]);

    assert.equal(toggle.toggle(), false);
    assert.deepEqual(toggle.provideInlayHints("doc", "range", "token", next), []);

    assert.equal(toggle.toggle(), true);
    assert.deepEqual(toggle.provideInlayHints("doc", "range", "token", next), ["hint"]);
  });

  it("asks every registered client to re-request on a flip, until it is removed", () => {
    const toggle = new InlayHintToggle();
    let refreshed = 0;
    const registration = toggle.register(() => refreshed++);

    toggle.toggle();
    registration.dispose();
    toggle.toggle();

    assert.equal(refreshed, 1);
  });
});

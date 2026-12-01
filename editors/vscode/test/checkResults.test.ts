// The `rigor check` output parser and the per-folder results index.

import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import { describe, it } from "node:test";

import {
  CHECK_LINE_PATTERN,
  CheckFinding,
  LineSplitter,
  parseCheckLine,
  declaredDecoder,
  sourceDecoder,
  toUtf16Columns,
  utf16Column,
} from "../src/checkOutput";
import { CheckResults, collectionSink, createCheckCollection, groupFindings } from "../src/checkResults";
import { DiagnosticSeverity } from "./vscode-stub";

const ROOT = "/work/app";

// Issue #2795 — `rigor check` prints byte columns, VS Code counts UTF-16
// code units. Every expected column is counted by hand: `あ` is 3 bytes and
// 1 unit, `😀` 4 bytes and 2 units, the combining U+0301 2 bytes and 1 unit,
// a tab 1 byte and 1 unit.
describe("utf16Column", () => {
  const utf8 = (text: string): Uint8Array => new TextEncoder().encode(text);

  it("counts a BMP multibyte character as one unit", () => {
    // `s = "日本語"; x`: `x` is at byte 17 (5 + 9 + 3) and unit 11 (5 + 3 + 3).
    assert.equal(utf16Column(utf8('s = "日本語"; x\n'), 0, 17), 11);
  });

  it("counts an astral character as two units", () => {
    // `x = "あ😀".foo`: `foo` is at byte 14 and unit 10.
    assert.equal(utf16Column(utf8('x = "あ😀".foo\n'), 0, 14), 10);
  });

  it("counts a combining mark and a tab as one unit each", () => {
    // `"é"\tx` with `e` + U+0301: `x` is at byte 6 (1 + 1 + 2 + 1 + 1) and unit 5.
    assert.equal(utf16Column(utf8('"e\u0301"\tx\n'), 0, 6), 5);
  });

  it("converts against the finding's own line, after CRLF lines", () => {
    // Line 1 is `  "😀" + y`: `y` is at byte 11 and unit 9.
    assert.equal(utf16Column(utf8('a = "あああ"\r\n  "😀" + y\r\n'), 1, 11), 9);
  });

  it("clamps a column past the end of the line, before its CR", () => {
    assert.equal(utf16Column(utf8("あ😀\r\nnext\r\n"), 0, 99), 3);
  });

  it("rounds a column inside a character down to its start", () => {
    // Byte 7 is inside `あ` (bytes 5..7, unit 5).
    assert.equal(utf16Column(utf8('x = "あ".foo\n'), 0, 7), 5);
  });

  it("leaves the column of a line the file does not have as it is", () => {
    assert.equal(utf16Column(utf8("a\n"), 4, 7), 7);
  });

  it("counts one unit per maximal invalid subpart", () => {
    // `\xF0\x9F\x98` is a truncated `😀`: one U+FFFD, so `y` at byte 4 is unit 2.
    assert.equal(utf16Column(Uint8Array.from([0x78, 0xf0, 0x9f, 0x98, 0x79, 0x0a]), 0, 4), 2);
  });

  it("skips a leading BOM, which rigor counts and VS Code does not show", () => {
    // `foo` in `<BOM>x.foo` is at byte 5 and unit 2.
    assert.equal(utf16Column(Uint8Array.from([0xef, 0xbb, 0xbf, ...utf8("x.foo\n")]), 0, 5), 2);
  });

  // Review of #3499 — VS Code decodes by its own settings (UTF-8 by default),
  // not by the magic comment. `foo` in Shift_JIS `x = "あ".foo` is at byte 9:
  // unit 8 in a document VS Code decoded as Shift_JIS, unit 9 in one it
  // decoded as UTF-8 (`x = "��".foo`).
  const sjis = Uint8Array.from([...utf8('# encoding: Shift_JIS\nx = "'), 0x82, 0xa0, ...utf8('".foo\n')]);

  it("decodes in the declared encoding when that gives the open document's text", () => {
    const decoder = sourceDecoder(sjis, '# encoding: Shift_JIS\nx = "あ".foo\n');
    assert.equal(decoder.encoding, "shift_jis");
    assert.equal(utf16Column(sjis, 1, 9, decoder), 8);
  });

  it("decodes as UTF-8 when the open document was decoded as UTF-8, and for a file not open", () => {
    const decoder = sourceDecoder(sjis, '# encoding: Shift_JIS\nx = "\uFFFD\uFFFD".foo\n');
    assert.equal(decoder.encoding, "utf-8");
    assert.equal(utf16Column(sjis, 1, 9, decoder), 9);
    assert.equal(utf16Column(sjis, 1, 9, sourceDecoder(sjis)), 9);
  });

  // Review round 2 — each byte pair is one cp932 character, so `foo` after
  // it is at byte 9: unit 8 in a document decoded as Shift_JIS, unit 9 in
  // one decoded as UTF-8. A mixed-EOL file's document has them normalised.
  const cases: Array<[string, number[], string, string, string]> = [
    ["～ (0x8160)", [0x81, 0x60], "\n", "～", "\uFFFD`"],
    ["① (0x8740)", [0x87, 0x40], "\n", "①", "\uFFFD@"],
    ["mixed line endings", [0x82, 0xa0], "\r\n", "あ", "\uFFFD\uFFFD"],
  ];
  for (const [name, pair, eol, sjisText, utf8Text] of cases) {
    it(`matches a Shift_JIS document and a UTF-8 document of a file with ${name}`, () => {
      const bytes = Uint8Array.from([...utf8(`# encoding: Shift_JIS${eol}x = "`), ...pair, ...utf8('".foo\n')]);
      const doc = (text: string): string => `# encoding: Shift_JIS\nx = "${text}".foo\n`;
      assert.equal(utf16Column(bytes, 1, 9, sourceDecoder(bytes, doc(sjisText))), 8);
      assert.equal(utf16Column(bytes, 1, 9, sourceDecoder(bytes, doc(utf8Text))), 9);
    });
  }

  it("reads a document with more lines than the file decodes to as UTF-8", () => {
    const bytes = Uint8Array.from([...utf8('# encoding: Shift_JIS\nx = "'), 0x82, 0xa0, ...utf8('".foo\n')]);
    const doc = '# encoding: Shift_JIS\nx = "あ".foo\n\nmore\n';
    assert.equal(utf16Column(bytes, 1, 9, sourceDecoder(bytes, doc)), 9);
  });

  it("reads a magic comment after leading blanks, as Prism does", () => {
    assert.equal(declaredDecoder(utf8("  # encoding: euc-jp\n"))?.encoding, "euc-jp");
  });

  it("reads the magic comment on the second line after a shebang only, and only for a WHATWG label", () => {
    assert.equal(declaredDecoder(utf8("#!/usr/bin/env ruby\n# -*- coding: euc-jp -*-\n"))?.encoding, "euc-jp");
    assert.equal(declaredDecoder(utf8("x = 1\n# encoding: euc-jp\n")), undefined);
    assert.equal(declaredDecoder(utf8("# encoding: cp932\n")), undefined);
    assert.equal(declaredDecoder(utf8("# encoding: ASCII-8BIT\n")), undefined);
  });
});

describe("toUtf16Columns", () => {
  const finding = (file: string, line: number, column: number): CheckFinding => ({
    file,
    line,
    column,
    severity: "error",
    message: "m",
  });

  it("converts each finding against its file, reading each file once, and keeps an unreadable file's columns", () => {
    const reads: string[] = [];
    const files: Record<string, string> = { "/a.rb": 'x = "あ😀".foo\n', "/b.rb": "ascii.foo\n" };
    const read = (file: string): Uint8Array | undefined => {
      reads.push(file);
      return file in files ? new TextEncoder().encode(files[file]) : undefined;
    };

    const out = toUtf16Columns(
      [finding("/a.rb", 0, 14), finding("/a.rb", 0, 4), finding("/b.rb", 0, 6), finding("/gone.rb", 0, 14)],
      read,
    );

    assert.deepEqual(
      out.map((f) => f.column),
      [10, 4, 6, 14],
    );
    assert.deepEqual(reads, ["/a.rb", "/b.rb", "/gone.rb"]);
  });

  it("decodes an open file as its document was decoded", () => {
    const sjis = Uint8Array.from([...new TextEncoder().encode('# encoding: Shift_JIS\nx = "'), 0x82, 0xa0, 0x22, 0x2e]);
    const open = (file: string): string | undefined =>
      file === "/open.rb" ? '# encoding: Shift_JIS\nx = "あ".' : undefined;

    const out = toUtf16Columns([finding("/open.rb", 1, 9), finding("/closed.rb", 1, 9)], () => sjis, open);

    assert.deepEqual(
      out.map((f) => f.column),
      [8, 9],
    );
  });
});

describe("parseCheckLine", () => {
  it("reads position, severity, message and rule; positions become 0-based", () => {
    assert.deepEqual(parseCheckLine("/abs/a.rb:3:7: error: Undefined method foo [undefined-method]", ROOT), {
      file: "/abs/a.rb",
      line: 2,
      column: 6,
      severity: "error",
      message: "Undefined method foo",
      rule: "undefined-method",
    });
  });

  it("the rule is optional", () => {
    const f = parseCheckLine("/a.rb:1:1: warning: odd", ROOT);
    assert.equal(f?.rule, undefined);
    assert.equal(f?.message, "odd");
    assert.equal(f?.severity, "warning");
    assert.equal(parseCheckLine("/a.rb:1:1: info: fyi", ROOT)?.severity, "info");
  });

  it("the last bracket is the rule", () => {
    const f = parseCheckLine("/a.rb:2:5: error: want Array [String] got Hash [Integer] [argument-type]", ROOT);
    assert.equal(f?.rule, "argument-type");
    assert.equal(f?.message, "want Array [String] got Hash [Integer]");
  });

  it("ignores a trailing CR", () => {
    const f = parseCheckLine("/a.rb:1:1: error: boom [r]\r", ROOT);
    assert.equal(f?.rule, "r");
    assert.equal(f?.message, "boom");
  });

  it("keeps an absolute path as given, including a Windows drive path", () => {
    assert.equal(parseCheckLine("/abs/a.rb:1:1: error: x", ROOT)?.file, "/abs/a.rb");
    assert.equal(parseCheckLine("C:\\work\\a.rb:1:1: error: x", ROOT)?.file, "C:\\work\\a.rb");
  });

  it("resolves a relative path against the project root", () => {
    assert.equal(parseCheckLine("lib/a.rb:1:1: error: x", ROOT)?.file, path.resolve(ROOT, "lib/a.rb"));
    assert.equal(parseCheckLine(".rigor.yml:1:1: error: x", "/w/app/sub")?.file, path.resolve("/w/app/sub", ".rigor.yml"));
  });

  it("ignores summary, statistics and stderr lines", () => {
    for (const line of ["3 error(s) in 2 file(s)", "No diagnostics", "", "  Ruby source files: 12", "rigor: unknown option"]) {
      assert.equal(parseCheckLine(line, ROOT), undefined, line);
    }
  });

  it("uses the same pattern as the contributed $rigor matcher", () => {
    const manifest = JSON.parse(fs.readFileSync(path.join(__dirname, "..", "..", "package.json"), "utf8"));
    const matcher = manifest.contributes.problemMatchers.find((m: { name: string }) => m.name === "rigor");
    assert.equal(CHECK_LINE_PATTERN, matcher.pattern.regexp);
  });
});

describe("LineSplitter", () => {
  it("joins a line split across chunks and flushes the unterminated tail", () => {
    const s = new LineSplitter();
    assert.deepEqual(s.push("a:1:1: er"), []);
    assert.deepEqual(s.push("ror: x\nsecond\nthi"), ["a:1:1: error: x", "second"]);
    assert.deepEqual(s.flush(), ["thi"]);
    assert.deepEqual(s.flush(), []);
  });
});

describe("groupFindings", () => {
  it("builds diagnostics with the check source, severity and rule", () => {
    const f = parseCheckLine("/a.rb:4:2: info: hi [rule-a]", ROOT)!;
    const w = parseCheckLine("/a.rb:5:1: warning: w", ROOT)!;
    const e = parseCheckLine("/a.rb:6:1: error: e", ROOT)!;
    const d = groupFindings([f, w, e]).get("/a.rb")!;
    assert.equal(d.length, 3);
    assert.equal(d[0].source, "rigor check");
    assert.equal(d[0].code, "rule-a");
    assert.equal(d[0].severity, DiagnosticSeverity.Information);
    assert.equal(d[0].range.start.line, 3);
    assert.equal(d[0].range.start.character, 1);
    assert.equal(d[1].severity, DiagnosticSeverity.Warning);
    assert.equal(d[1].code, undefined);
    assert.equal(d[2].severity, DiagnosticSeverity.Error);
  });
});

describe("CheckResults", () => {
  const setup = () => {
    const published = new Map<string, string[]>();
    const results = new CheckResults<string>({
      set: (file, d) => void published.set(file, d),
      delete: (file) => void published.delete(file),
    });
    return { published, results };
  };
  const run = (...pairs: [string, string[]][]) => new Map(pairs);

  it("a run for folder B keeps folder A's results", () => {
    const { published, results } = setup();
    results.replace("A", run(["/a/x.rb", ["a1"]]));
    results.replace("B", run(["/b/y.rb", ["b1"]]));
    assert.deepEqual([...published.keys()].sort(), ["/a/x.rb", "/b/y.rb"]);
  });

  it("a re-run of A replaces only A's files, including files it no longer reports", () => {
    const { published, results } = setup();
    results.replace("A", run(["/a/x.rb", ["a1"]], ["/a/z.rb", ["a2"]]));
    results.replace("B", run(["/b/y.rb", ["b1"]]));
    results.replace("A", run(["/a/x.rb", ["a3"]]));
    assert.deepEqual(published.get("/a/x.rb"), ["a3"]);
    assert.equal(published.has("/a/z.rb"), false);
    assert.deepEqual(published.get("/b/y.rb"), ["b1"]);
  });

  it("a file two folders report holds both folders' findings", () => {
    const { published, results } = setup();
    results.replace("A", run(["/shared.rb", ["a"]]));
    results.replace("B", run(["/shared.rb", ["b"]]));
    assert.deepEqual(published.get("/shared.rb"), ["a", "b"]);
    results.replace("A", run(["/shared.rb", ["a2"]]));
    assert.deepEqual(published.get("/shared.rb"), ["a2", "b"]);
    results.clear("B");
    assert.deepEqual(published.get("/shared.rb"), ["a2"]);
  });

  it("clear drops one folder, clearAll every folder", () => {
    const { published, results } = setup();
    results.replace("A", run(["/a.rb", ["a"]]));
    results.replace("B", run(["/b.rb", ["b"]]));
    results.clear("A");
    assert.deepEqual([...published.keys()], ["/b.rb"]);
    assert.deepEqual(results.folders(), ["B"]);
    results.clearAll();
    assert.equal(published.size, 0);
    assert.deepEqual(results.folders(), []);
  });

  it("publishes into a DiagnosticCollection by file", () => {
    const collection = createCheckCollection() as unknown as { name: string; entries: Map<string, unknown[]> };
    const results = new CheckResults(collectionSink(collection as never));
    results.replace("A", groupFindings([parseCheckLine("/a.rb:1:1: error: x", ROOT)!]));
    assert.equal(collection.name, "rigor check");
    assert.equal(collection.entries.get("/a.rb")?.length, 1);
    results.clear("A");
    assert.equal(collection.entries.size, 0);
  });
});

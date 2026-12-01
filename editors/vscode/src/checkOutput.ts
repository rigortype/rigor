// Parsing `rigor check` text output, one line at a time. Pure: no `vscode`
// import, so the unit tests run it directly. The pattern is the `$rigor`
// problem matcher's (package.json), which a test holds equal.

import * as path from "path";
import { TextDecoder } from "util";

/** `PATH:LINE:COL: SEVERITY: MESSAGE [RULE]`; the trailing rule is optional. */
export const CHECK_LINE_PATTERN =
  "^(.+?):(\\d+):(\\d+): (error|warning|info): (.*?)(?: \\[([^\\[\\]\\s]+)\\])?$";

const CHECK_LINE = new RegExp(CHECK_LINE_PATTERN);

export type CheckSeverity = "error" | "warning" | "info";

export interface CheckFinding {
  /** Absolute path (a relative one is resolved against the project root). */
  file: string;
  /** 0-based. */
  line: number;
  /** 0-based: bytes as `rigor check` prints it, UTF-16 code units after `toUtf16Columns`. */
  column: number;
  severity: CheckSeverity;
  message: string;
  rule?: string;
}

/** Absolute in either path flavour: output may carry `C:\` paths on any host. */
function isAbsolute(file: string): boolean {
  return path.posix.isAbsolute(file) || path.win32.isAbsolute(file);
}

/**
 * The finding on one output line, or undefined for anything else (summary
 * and statistics lines, the CLI's own stderr). A trailing `\r` is ignored.
 */
export function parseCheckLine(rawLine: string, root: string): CheckFinding | undefined {
  const m = CHECK_LINE.exec(rawLine.replace(/\r$/, ""));
  if (!m) {
    return undefined;
  }
  const file = isAbsolute(m[1]) ? m[1] : path.resolve(root, m[1]);
  return {
    file,
    line: Math.max(0, Number(m[2]) - 1),
    column: Math.max(0, Number(m[3]) - 1),
    severity: m[4] as CheckSeverity,
    message: m[5],
    rule: m[6],
  };
}

/** A file's bytes, or undefined when it cannot be read. */
export type ReadBytes = (file: string) => Uint8Array | undefined;

const NEWLINE = 0x0a;
const CR = 0x0d;

// A Ruby magic comment naming the source encoding (`# encoding: Shift_JIS`,
// `# -*- coding: euc-jp -*-`), read where Ruby reads it: the first line, or
// the second after a shebang.
const MAGIC_ENCODING = /^#.*coding[:=]\s*([\w.-]+)/;

/**
 * The decoder for the encoding a Ruby source declares, as `rigor check` read
 * it: UTF-8 when the file declares none or one this runtime cannot decode.
 */
export function sourceDecoder(bytes: Uint8Array): TextDecoder {
  const head = new TextDecoder("latin1").decode(bytes.subarray(0, 512)).split("\n", 2);
  const lines = head[0]?.startsWith("#!") ? head.slice(0, 2) : head.slice(0, 1);
  for (const line of lines) {
    const m = MAGIC_ENCODING.exec(line);
    if (m) {
      try {
        return new TextDecoder(m[1]);
      } catch {
        break; // not a label this runtime knows (`binary`, `ASCII-8BIT`)
      }
    }
  }
  return new TextDecoder("utf-8");
}

/**
 * The UTF-16 column (VS Code's) of the 0-based byte `column` (rigor's) on the
 * 0-based `line` of `bytes`. Lines end at `\n`, as Rigor counts them, and a
 * `\r` before it is not part of the line. A column past the end of its line
 * clamps to the line's end, and one inside a character rounds down to the
 * character's start. A line the file does not have leaves the column as it is.
 */
export function utf16Column(bytes: Uint8Array, line: number, column: number, decoder = sourceDecoder(bytes)): number {
  let start = 0;
  for (let n = 0; n < line; n++) {
    const newline = bytes.indexOf(NEWLINE, start);
    if (newline < 0) {
      return column;
    }
    start = newline + 1;
  }
  let end = bytes.indexOf(NEWLINE, start);
  if (end < 0) {
    end = bytes.length;
  }
  if (end > start && bytes[end - 1] === CR) {
    end -= 1;
  }
  const prefix = bytes.subarray(start, start + Math.min(Math.max(column, 0), end - start));
  // `stream: true` holds back a character the prefix cuts off, so a column
  // inside one counts up to its start.
  const text = decoder.decode(prefix, { stream: true });
  decoder.decode(); // reset
  return text.length;
}

/**
 * The findings with every column converted from bytes to UTF-16 code units
 * against its file's text, read once per file. A file that cannot be read
 * keeps its byte columns.
 */
export function toUtf16Columns(findings: CheckFinding[], readBytes: ReadBytes): CheckFinding[] {
  const files = new Map<string, { bytes: Uint8Array; decoder: TextDecoder } | undefined>();
  return findings.map((finding) => {
    if (!files.has(finding.file)) {
      const bytes = readBytes(finding.file);
      files.set(finding.file, bytes && { bytes, decoder: sourceDecoder(bytes) });
    }
    const source = files.get(finding.file);
    if (!source) {
      return finding;
    }
    return { ...finding, column: utf16Column(source.bytes, finding.line, finding.column, source.decoder) };
  });
}

/** Splits a chunked stream into lines; `flush` returns the unterminated tail. */
export class LineSplitter {
  private tail = "";

  push(chunk: string): string[] {
    const parts = (this.tail + chunk).split("\n");
    this.tail = parts.pop() ?? "";
    return parts;
  }

  flush(): string[] {
    const rest = this.tail;
    this.tail = "";
    return rest === "" ? [] : [rest];
  }
}

/**
 * Whether a `rigor check` exit status means the run finished and its
 * findings are the folder's results: 0 (clean) or 1 (findings). Anything
 * else (64 usage or config error, 70 internal error, 127, a signal) is a
 * run that did not complete.
 */
export function completedRun(code: number | null): boolean {
  return code === 0 || code === 1;
}

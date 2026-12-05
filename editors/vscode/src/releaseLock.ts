// The release lockfile (issue #2754, ADR-27 WD10): each rigortype release
// from v0.5.0 on carries, as GitHub release assets, the Gemfile and the
// Gemfile.lock its release workflow resolved and installed frozen
// (`.github/workflows/release-lockfile.yml`, `tool/release_lockfile.rb`),
// and a SHA256SUMS over both. The managed install fetches them for the exact
// version and checks them here; `runtime.ts` then installs with
// BUNDLE_FROZEN, so every machine gets the same gems, and Bundler checks each
// gem it downloads against the lockfile's CHECKSUMS.
//
// The checks are the ones `tool/release_lockfile.rb` makes, on the same
// grammar: the Gemfile holds nothing but `source`, `ruby` and the one
// `gem "rigortype", "= X"` line (it is Ruby, and Bundler evaluates it), the
// lockfile pins exactly that version from rubygems.org alone with a SHA256
// for every gem, and both match the SHA256SUMS.

import * as crypto from "crypto";
import * as http from "http";
import * as https from "https";

export const RELEASE_DOWNLOAD_BASE = "https://github.com/rigortype/rigor/releases/download";
const SOURCE = "https://rubygems.org";
const REQUIREMENT = /^(?:(?:[<>]=?|!=|~>|=) ?)?\d+(?:\.\d+)*$/;
const SHA256 = /^[0-9a-f]{64}$/;
/** No release asset comes near this; a larger answer is not one. */
const MAX_BYTES = 1024 * 1024;
const MAX_REDIRECTS = 5;

export interface ReleaseAssetNames {
  gemfile: string;
  lockfile: string;
  sums: string;
}

export function releaseAssetNames(version: string): ReleaseAssetNames {
  const base = `rigortype-${version}`;
  return { gemfile: `${base}.Gemfile`, lockfile: `${base}.Gemfile.lock`, sums: `${base}.SHA256SUMS` };
}

/** What a download answered. */
export type Fetched =
  | { status: "ok"; body: Buffer }
  | { status: "not-found" }
  | { status: "error"; reason: string };

export type Fetch = (url: string) => Promise<Fetched>;

/**
 * - `verified`: the files to install from, frozen.
 * - `missing`: the release has no lockfile (one released before v0.5.0),
 *   or GitHub did not answer. The install resolves as before.
 * - `mismatch`: the release has files that do not verify. Nothing from
 *   them is used; the install resolves as before, and the user is told.
 */
export type ReleaseLock =
  | { kind: "verified"; gemfile: Buffer; lockfile: Buffer }
  | { kind: "missing"; reason: string }
  | { kind: "mismatch"; reason: string };

/** Download the release lockfile of `version` and check it. */
export async function fetchReleaseLock(
  version: string,
  fetch: Fetch = download,
): Promise<ReleaseLock> {
  const names = releaseAssetNames(version);
  const url = (name: string): string => `${RELEASE_DOWNLOAD_BASE}/v${version}/${name}`;
  const lockfile = await fetch(url(names.lockfile));
  if (lockfile.status === "not-found") {
    return { kind: "missing", reason: `the v${version} release has no ${names.lockfile}` };
  }
  if (lockfile.status === "error") {
    return { kind: "missing", reason: `${names.lockfile} could not be downloaded: ${lockfile.reason}` };
  }
  const [gemfile, sums] = await Promise.all([fetch(url(names.gemfile)), fetch(url(names.sums))]);
  for (const [name, got] of [[names.gemfile, gemfile], [names.sums, sums]] as const) {
    if (got.status === "error") {
      return { kind: "missing", reason: `${name} could not be downloaded: ${got.reason}` };
    }
  }
  // What is left is a 404: a release that has the lockfile but not the
  // files that vouch for it.
  if (gemfile.status !== "ok" || sums.status !== "ok") {
    const name = gemfile.status !== "ok" ? names.gemfile : names.sums;
    return { kind: "mismatch", reason: `the v${version} release has ${names.lockfile} but no ${name}` };
  }
  const problems = releaseLockProblems(version, {
    gemfile: gemfile.body,
    lockfile: lockfile.body,
    sums: sums.body,
  });
  if (problems.length > 0) {
    return { kind: "mismatch", reason: problems.join("; ") };
  }
  return { kind: "verified", gemfile: gemfile.body, lockfile: lockfile.body };
}

/** Why the three files are not a release lockfile for `version`; empty when they are. */
export function releaseLockProblems(
  version: string,
  files: { gemfile: Buffer; lockfile: Buffer; sums: Buffer },
): string[] {
  const names = releaseAssetNames(version);
  return [
    ...sumsProblems(files.sums.toString("utf8"), {
      [names.gemfile]: files.gemfile,
      [names.lockfile]: files.lockfile,
    }),
    ...gemfileProblems(files.gemfile.toString("utf8"), version),
    ...lockfileProblems(files.lockfile.toString("utf8"), version),
  ];
}

function lines(text: string): string[] {
  return text.split(/\r?\n/);
}

/** Why `text` is not a Gemfile the release workflow writes for `version`. */
export function gemfileProblems(text: string, version: string): string[] {
  const counts = new Map<string, number>();
  const problems: string[] = [];
  for (const line of lines(text)) {
    if (line.trim() === "" || line.startsWith("#")) {
      continue;
    }
    const kind = gemfileLineKind(line, version);
    if (kind) {
      counts.set(kind, (counts.get(kind) ?? 0) + 1);
    } else {
      problems.push(`unexpected line ${JSON.stringify(line)}`);
    }
  }
  if (!counts.get("gem")) {
    problems.push(`no \`gem "rigortype", "= ${version}"\` line`);
  }
  if (!counts.get("source")) {
    problems.push(`no \`source "${SOURCE}"\` line`);
  }
  for (const [kind, n] of counts) {
    if (n > 1) {
      problems.push(`more than one ${kind} line`);
    }
  }
  return problems;
}

function gemfileLineKind(line: string, version: string): string | undefined {
  if (line === `source "${SOURCE}"`) {
    return "source";
  }
  if (line === `gem "rigortype", "= ${version}"`) {
    return "gem";
  }
  if (line.startsWith("ruby ")) {
    const requirements = line.slice("ruby ".length).split(", ");
    const quoted = requirements.every(
      (r) => r.length > 2 && r.startsWith('"') && r.endsWith('"') && REQUIREMENT.test(r.slice(1, -1)),
    );
    return quoted ? "ruby" : undefined;
  }
  return undefined;
}

/**
 * The lockfile's sections, header to body lines, or undefined when a body
 * line comes before every header or a header repeats.
 */
export function lockfileSections(text: string): Map<string, string[]> | undefined {
  const sections = new Map<string, string[]>();
  let current: string[] | undefined;
  for (const line of lines(text)) {
    if (line.trim() === "") {
      continue;
    }
    if (line.startsWith(" ")) {
      if (!current) {
        return undefined;
      }
      current.push(line);
    } else {
      if (sections.has(line)) {
        return undefined;
      }
      current = [];
      sections.set(line, current);
    }
  }
  return sections;
}

/**
 * Why `text` is not a lockfile that pins exactly `rigortype (= version)`,
 * from rubygems.org alone, with a SHA256 checksum for every gem.
 */
export function lockfileProblems(text: string, version: string): string[] {
  const sections = lockfileSections(text);
  if (!sections) {
    return ["not a lockfile (a body line before any section, or a repeated section)"];
  }
  const problems = ["GIT", "PATH", "PLUGIN SOURCE"]
    .filter((name) => sections.has(name))
    .map((name) => `a ${name} source`);
  const gem = sections.get("GEM") ?? [];
  const remotes = gem.filter((l) => l.startsWith("  remote: ")).map((l) => l.slice("  remote: ".length));
  if (remotes.length !== 1 || remotes[0] !== `${SOURCE}/`) {
    problems.push(`the remotes are ${JSON.stringify(remotes)}, not ["${SOURCE}/"]`);
  }
  const specs = gem.flatMap((l) => /^ {4}(\S+ \([^)]+\))$/.exec(l)?.[1] ?? []);
  if (!specs.includes(`rigortype (${version})`)) {
    problems.push(`no rigortype (${version}) among the locked gems`);
  }
  const dependencies = (sections.get("DEPENDENCIES") ?? []).map((l) => l.trim());
  if (dependencies.length !== 1 || dependencies[0] !== `rigortype (= ${version})`) {
    problems.push(
      `the dependencies are ${JSON.stringify(dependencies)}, not ["rigortype (= ${version})"]`,
    );
  }
  const checksums = sections.get("CHECKSUMS");
  if (!checksums) {
    problems.push("no CHECKSUMS section");
    return problems;
  }
  const sums = new Map<string, string[]>();
  for (const line of checksums) {
    const match = /^(\S+ \([^)]+\)) (.*)$/.exec(line.trim());
    if (match) {
      sums.set(
        match[1],
        match[2].split(",").flatMap((d) => (d.startsWith("sha256=") ? [d.slice("sha256=".length)] : [])),
      );
    }
  }
  for (const spec of specs) {
    if (!(sums.get(spec) ?? []).some((d) => SHA256.test(d))) {
      problems.push(`no SHA256 checksum for ${spec}`);
    }
  }
  return problems;
}

/** Why `text` (`sha256sum` format) does not hold the digest of each of `files`. */
export function sumsProblems(text: string, files: Record<string, Buffer>): string[] {
  const listed = new Map<string, string>();
  for (const line of lines(text)) {
    const match = /^([0-9a-f]{64}) [ *](.+)$/.exec(line);
    if (match) {
      listed.set(match[2], match[1]);
    }
  }
  const problems: string[] = [];
  for (const [name, contents] of Object.entries(files)) {
    const digest = listed.get(name);
    if (digest === undefined) {
      problems.push(`${name} is not listed in the SHA256SUMS`);
    } else if (digest !== crypto.createHash("sha256").update(contents).digest("hex")) {
      problems.push(`${name} does not match its SHA256`);
    }
  }
  return problems;
}

/**
 * Where a redirect from `from` to `location` goes, or undefined when it
 * would leave HTTPS.
 */
export function redirectTarget(from: string, location: string): string | undefined {
  let target: URL;
  try {
    target = new URL(location, from);
  } catch {
    return undefined;
  }
  if (new URL(from).protocol === "https:" && target.protocol !== "https:") {
    return undefined;
  }
  return target.protocol === "https:" || target.protocol === "http:" ? target.toString() : undefined;
}

/**
 * GET `url`, following up to five redirects (a release asset redirects to
 * GitHub's storage host), never from HTTPS to anything else. A 404 is
 * `not-found`; any other failure, a timeout or a body over 1 MiB is an
 * `error`. A reason names the URL asked for, not the signed storage URL
 * it redirected to.
 */
export function download(
  url: string,
  options: { timeoutMs?: number; maxBytes?: number; redirects?: number; shown?: string } = {},
): Promise<Fetched> {
  const { timeoutMs = 15000, maxBytes = MAX_BYTES, redirects = MAX_REDIRECTS, shown = url } = options;
  return new Promise((resolve) => {
    let settled = false;
    const settle = (result: Fetched): void => {
      if (!settled) {
        settled = true;
        resolve(result);
      }
    };
    let parsed: URL;
    try {
      parsed = new URL(url);
    } catch {
      settle({ status: "error", reason: `not a URL: ${shown}` });
      return;
    }
    const client = parsed.protocol === "https:" ? https : parsed.protocol === "http:" ? http : undefined;
    if (!client) {
      settle({ status: "error", reason: `not an HTTP URL: ${shown}` });
      return;
    }
    const request = client.get(parsed, { timeout: timeoutMs }, (response) => {
      const code = response.statusCode ?? 0;
      const location = response.headers.location;
      if (code >= 300 && code < 400 && location) {
        response.resume();
        const next = redirectTarget(url, location);
        if (!next) {
          settle({ status: "error", reason: `${shown} redirected to ${location}, which is not HTTPS` });
        } else if (redirects <= 0) {
          settle({ status: "error", reason: `${shown} redirected too many times` });
        } else {
          void download(next, { timeoutMs, maxBytes, redirects: redirects - 1, shown }).then(settle);
        }
        return;
      }
      if (code === 404) {
        response.resume();
        settle({ status: "not-found" });
        return;
      }
      if (code !== 200) {
        response.resume();
        settle({ status: "error", reason: `${shown} answered ${code}` });
        return;
      }
      const chunks: Buffer[] = [];
      let size = 0;
      response.on("data", (chunk: Buffer) => {
        size += chunk.length;
        if (size > maxBytes) {
          settle({ status: "error", reason: `${shown} is larger than ${maxBytes} bytes` });
          request.destroy();
        } else {
          chunks.push(chunk);
        }
      });
      response.on("end", () => settle({ status: "ok", body: Buffer.concat(chunks) }));
      response.on("error", (err) => settle({ status: "error", reason: String(err) }));
    });
    request.on("timeout", () => request.destroy(new Error("timed out")));
    request.on("error", (err) => settle({ status: "error", reason: String(err) }));
  });
}

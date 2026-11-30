import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join, resolve, sep } from "node:path";
import { packAddonDir, type Manifest, type PackedAddon } from "./pack.ts";
import { validateJsonSchema } from "./schema.ts";

export interface RegistryEntry {
  id: string;
  version: string;
  repository: string;
  folder: string;
  commit: string;
  license: string;
}

export interface ReviewRules {
  license_file: {
    name: string;
    more_than_bytes: number;
    placeholders: string[];
    apache_placeholders: string[];
    apache_terms: string;
    todo: string;
    missing_code: string;
    stub_code: string;
  };
  placeholder_author: { code: string; name: string };
  placeholder_host: { code: string; domains: string[] };
  placeholder_id: { code: string; prefixes: string[] };
}

export interface ValidationContext {
  schema: Record<string, unknown>;
  checkedLicenses: string[];
  reviewRules: ReviewRules;
  includedIds: Set<string>;
  includedNames: Set<string>;
}

export interface ValidationResult {
  ok: boolean;
  entry: RegistryEntry;
  errors: string[];
  packed?: PackedAddon;
}

const REGISTRY_KEYS = new Set(["id", "version", "repository", "folder", "commit", "license"]);
const ID_RE = /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?){1,5}$/;
const SEMVER_RE = /^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$/;
const COMMIT_RE = /^[0-9a-f]{40}$/;
const GITHUB_REPO_RE = /^https:\/\/github\.com\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)$/;
const FOLDER_SEGMENT_RE = /^[A-Za-z0-9._-]+$/;

function isValidGitHubRepoUrl(url: string): boolean {
  const m = GITHUB_REPO_RE.exec(url);
  if (!m || url.endsWith(".git")) return false;
  const [, owner, repo] = m;
  return owner !== "." && owner !== ".." && repo !== "." && repo !== "..";
}

/**
 * Validates a repository-relative `folder` path using a strict character allowlist per segment,
 * preventing newline injection, glob/sparse-checkout wildcards (`*`, `?`, `[...]`), Git pathspec
 * magic (`:(...)`), backslashes, traversal (`..`), and leading `-` option flags.
 */
export function isValidRepoSubfolder(folder: string): boolean {
  if (folder === "") return true;
  if (folder.length > 200 || folder.startsWith("/") || folder.endsWith("/")) return false;
  const segments = folder.split("/");
  if (segments.length > 8) return false;
  return segments.every(
    (seg) =>
      seg.length > 0 &&
      seg !== "." &&
      seg !== ".." &&
      !seg.startsWith("-") &&
      FOLDER_SEGMENT_RE.test(seg),
  );
}

/**
 * Resolves symlinks on the deepest existing ancestor of `targetPath` and appends any
 * not-yet-created trailing segments, so containment checks cannot be bypassed via `/tmp` ->
 * `/private/tmp`, parent directory symlinks, or Windows/macOS case differences.
 */
export function resolveCanonicalPath(targetPath: string): string {
  const abs = resolve(targetPath);
  const trailing: string[] = [];
  let cur = abs;
  while (!existsSync(cur)) {
    const parent = dirname(cur);
    if (parent === cur) break;
    trailing.unshift(basename(cur));
    cur = parent;
  }
  const baseReal = existsSync(cur) ? realpathSync(cur) : cur;
  return trailing.length > 0 ? join(baseReal, ...trailing) : baseReal;
}

export function isPathInsideOrEqual(candidatePath: string, containerPath: string): boolean {
  const cand = resolveCanonicalPath(candidatePath);
  const cont = resolveCanonicalPath(containerPath);
  const norm = (s: string) =>
    process.platform === "win32" || process.platform === "darwin" ? s.toLowerCase() : s;
  const a = norm(cand);
  const b = norm(cont);
  const prefix = b.endsWith(sep) ? b : `${b}${sep}`;
  return a === b || a.startsWith(prefix);
}

/**
 * Simple folded name key for detecting obvious collisions with Koona or included add-ons.
 */
export function foldNameKey(text: string): string {
  return text
    .normalize("NFKD")
    .replace(/[\u0300-\u036f]/g, "")
    .replace(/[аА]/g, "a")
    .replace(/[еЕ]/g, "e")
    .replace(/[оО]/g, "o")
    .replace(/[рР]/g, "p")
    .replace(/[сС]/g, "c")
    .replace(/[уУ]/g, "y")
    .replace(/[хХ]/g, "x")
    .replace(/[кК]/g, "k")
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "");
}

export function saysKoona(text: string): boolean {
  return foldNameKey(text).includes("koona");
}

export function loadValidationContext(repoRoot: string): ValidationContext {
  const schemaDir = join(repoRoot, "schema");
  const schema = JSON.parse(readFileSync(join(schemaDir, "addon.schema.json"), "utf8")) as Record<string, unknown>;
  const checkedLicenses = JSON.parse(readFileSync(join(schemaDir, "checked-licenses.json"), "utf8")) as string[];
  const reviewRules = JSON.parse(readFileSync(join(schemaDir, "review-rules.json"), "utf8")) as ReviewRules;

  const includedIds = new Set<string>();
  const includedNames = new Set<string>();
  const examplesDir = join(repoRoot, "examples");
  if (existsSync(examplesDir)) {
    for (const name of readdirSync(examplesDir)) {
      const manifestPath = join(examplesDir, name, "addon.json");
      if (!existsSync(manifestPath)) continue;
      const m = JSON.parse(readFileSync(manifestPath, "utf8")) as Manifest;
      if (m.id) includedIds.add(m.id);
      if (m.name && typeof m.name === "object") {
        for (const label of Object.values(m.name)) {
          if (typeof label === "string") {
            const folded = foldNameKey(label);
            if (folded) includedNames.add(folded);
          }
        }
      }
    }
  }

  return { schema, checkedLicenses, reviewRules, includedIds, includedNames };
}

/**
 * Validates the shape and fields of a `registry/<id>.json` file.
 */
export function validateRegistryEntry(
  raw: unknown,
  fileName: string,
  checkedLicenses: readonly string[],
): { entry?: RegistryEntry; errors: string[] } {
  const errors: string[] = [];
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { errors: [`${fileName}: must be a JSON object`] };
  }
  const obj = raw as Record<string, unknown>;
  for (const key of Object.keys(obj)) {
    if (!REGISTRY_KEYS.has(key)) {
      errors.push(`${fileName}: unknown field "${key}"`);
    }
  }
  for (const key of REGISTRY_KEYS) {
    if (typeof obj[key] !== "string") {
      errors.push(`${fileName}: "${key}" must be a string`);
    }
  }
  if (errors.length > 0) return { errors };

  const entry: RegistryEntry = {
    id: obj.id as string,
    version: obj.version as string,
    repository: obj.repository as string,
    folder: obj.folder as string,
    commit: obj.commit as string,
    license: obj.license as string,
  };

  const expectedId = basename(fileName, ".json");
  if (entry.id !== expectedId) {
    errors.push(`${fileName}: "id" ("${entry.id}") must match filename ("${expectedId}")`);
  }
  if (!ID_RE.test(entry.id) || entry.id.length > 100) {
    errors.push(`${fileName}: invalid add-on id "${entry.id}"`);
  }
  if (entry.id === "app.koona" || entry.id.startsWith("app.koona.")) {
    errors.push(`${fileName}: id "${entry.id}" is reserved for Koona`);
  }
  if (!SEMVER_RE.test(entry.version) || entry.version.length > 32) {
    errors.push(`${fileName}: invalid semver version "${entry.version}"`);
  }
  if (!isValidGitHubRepoUrl(entry.repository)) {
    errors.push(
      `${fileName}: "repository" must be a public https://github.com/<owner>/<repo> URL (without .git)`,
    );
  }
  if (!isValidRepoSubfolder(entry.folder)) {
    errors.push(`${fileName}: invalid "folder" path "${entry.folder}"`);
  }
  if (!COMMIT_RE.test(entry.commit)) {
    errors.push(`${fileName}: "commit" must be a full 40-character lowercase hex SHA`);
  }
  if (!checkedLicenses.includes(entry.license)) {
    errors.push(
      `${fileName}: "license" ("${entry.license}") is not allowed (must be one of: ${checkedLicenses.join(", ")})`,
    );
  }

  return { entry: errors.length === 0 ? entry : undefined, errors };
}

/**
 * Checks a license file's bytes against `schema/review-rules.json` (matching Rust `pack.rs::licence_text_problem`).
 */
export function checkLicenseText(bytes: Uint8Array | undefined, rules: ReviewRules["license_file"]): string | null {
  if (!bytes) return `${rules.name} is missing (${rules.missing_code})`;
  let text: string;
  try {
    text = new TextDecoder("utf-8", { fatal: true }).decode(bytes).trim();
  } catch {
    return `${rules.name} is not valid UTF-8 (${rules.missing_code})`;
  }
  if (!text) return `${rules.name} is blank (${rules.missing_code})`;

  const byteLen = new TextEncoder().encode(text).length;
  if (byteLen <= rules.more_than_bytes) {
    return `${rules.name} is too short (${byteLen} <= ${rules.more_than_bytes} bytes, ${rules.stub_code})`;
  }

  const lower = text.toLowerCase();
  const hasApacheTerms = lower.includes(rules.apache_terms.toLowerCase());
  const placeholders = hasApacheTerms
    ? rules.placeholders
    : [...rules.placeholders, ...rules.apache_placeholders];

  for (const p of placeholders) {
    if (lower.includes(p.toLowerCase())) {
      return `${rules.name} contains unfilled template placeholder "${p}" (${rules.stub_code})`;
    }
  }

  const todoRe = new RegExp(`(?<![A-Za-z0-9_])${rules.todo}(?![A-Za-z0-9_])`);
  if (todoRe.test(text)) {
    return `${rules.name} contains "${rules.todo}" (${rules.stub_code})`;
  }

  return null;
}

/**
 * Checks starter placeholders against `schema/review-rules.json` (matching Rust `pack.rs::placeholders`).
 */
export function checkPlaceholders(manifest: Manifest, rules: ReviewRules): string[] {
  const errors: string[] = [];

  if (typeof manifest.id === "string") {
    for (const prefix of rules.placeholder_id.prefixes) {
      const bare = prefix.endsWith(".") ? prefix.slice(0, -1) : prefix;
      if (manifest.id.startsWith(prefix) || manifest.id === bare) {
        errors.push(`id "${manifest.id}" uses reserved example prefix (${rules.placeholder_id.code})`);
        break;
      }
    }
  }

  if (typeof manifest.author?.name === "string" && manifest.author.name.trim().toLowerCase() === rules.placeholder_author.name.toLowerCase()) {
    errors.push(`author.name cannot be "${rules.placeholder_author.name}" (${rules.placeholder_author.code})`);
  }

  const hosts: string[] = [];
  const addHost = (h?: unknown) => {
    if (typeof h !== "string" || !h) return;
    hosts.push(h.startsWith("*.") ? h.slice(2) : h);
  };
  const addUrlHost = (u?: unknown) => {
    if (typeof u !== "string" || !u) return;
    try {
      hosts.push(new URL(u).hostname);
    } catch {
      // Schema validation reports invalid URLs
    }
  };

  if (Array.isArray(manifest.permissions?.network?.hosts)) {
    for (const h of manifest.permissions.network.hosts) addHost(h);
  }
  if (Array.isArray(manifest.permissions?.links?.hosts)) {
    for (const h of manifest.permissions.links.hosts) addHost(h);
  }
  if (Array.isArray(manifest.provides)) {
    for (const p of manifest.provides) {
      if (p && p.type === "book_action" && typeof p.host === "string") addHost(p.host);
    }
  }
  if (manifest.permissions?.sign_in) {
    const s = manifest.permissions.sign_in;
    addUrlHost(s.issuer);
    addUrlHost(s.authorize);
    addUrlHost(s.token);
    addUrlHost(s.revoke);
  }
  addUrlHost(manifest.homepage);
  addUrlHost(manifest.source);
  addUrlHost(manifest.support);
  addUrlHost(manifest.author?.url);

  const seen = new Set<string>();
  for (const rawHost of hosts) {
    const host = rawHost.toLowerCase();
    if (seen.has(host)) continue;
    const reserved = rules.placeholder_host.domains.some((d) => host === d || host.endsWith(`.${d}`));
    if (reserved) {
      seen.add(host);
      errors.push(`host "${host}" is a reserved example/local domain (${rules.placeholder_host.code})`);
    }
  }

  return errors;
}

/**
 * Clones a git repository at an exact 40-char commit SHA into a fresh temp directory,
 * with hardened git flags against LFS smudge, symlink materialization, submodules,
 * file:// redirects, host gitconfig, CRLF mutation, oversized blobs, and flag injection.
 */
export function cloneAtCommit(repository: string, commit: string, folder: string = ""): string {
  if (!isValidGitHubRepoUrl(repository)) {
    throw new Error(`Refusing to clone non-GitHub repository URL: "${repository}"`);
  }
  if (!COMMIT_RE.test(commit)) {
    throw new Error(`Refusing to clone non-40-hex commit SHA: "${commit}"`);
  }
  if (!isValidRepoSubfolder(folder)) {
    throw new Error(`Refusing invalid folder path: "${folder}"`);
  }

  const maxBlobBytes = 2 * 1024 * 1024;
  const blobFilterSpec = `blob:limit=${maxBlobBytes + 1}`;
  const dir = mkdtempSync(join(tmpdir(), "books-addons-clone-"));
  const nullConfig = process.platform === "win32" ? "NUL" : "/dev/null";
  try {
    const run = (
      args: string[],
      opts: { noLazyFetch?: boolean; literalPathspecs?: boolean; stdin?: Uint8Array } = {},
    ) => {
      const gitGlobalFlags = [
        ...(opts.noLazyFetch ? ["--no-lazy-fetch"] : []),
        ...(opts.literalPathspecs ? ["--literal-pathspecs"] : []),
        "-c",
        "protocol.allow=never",
        "-c",
        "protocol.https.allow=always",
        "-c",
        "core.symlinks=false",
        "-c",
        "core.autocrlf=false",
        "-c",
        "core.quotepath=false",
        "-c",
        "filter.lfs.smudge=",
        "-c",
        "filter.lfs.process=",
        "-c",
        "filter.lfs.required=false",
      ];
      const res = Bun.spawnSync(["git", ...gitGlobalFlags, ...args], {
        cwd: dir,
        stdin: opts.stdin,
        stdout: "pipe",
        stderr: "pipe",
        timeout: 60_000,
        env: {
          ...process.env,
          GIT_TERMINAL_PROMPT: "0",
          GIT_LFS_SKIP_SMUDGE: "1",
          GIT_CONFIG_NOSYSTEM: "1",
          GIT_CONFIG_GLOBAL: nullConfig,
          ...(opts.noLazyFetch ? { GIT_NO_LAZY_FETCH: "1" } : {}),
          ...(opts.literalPathspecs ? { GIT_LITERAL_PATHSPECS: "1" } : {}),
        },
      });
      const subcmd = args[0] ?? "command";
      if (res.signalCode) {
        throw new Error(`git ${subcmd} timed out or was killed (${res.signalCode})`);
      }
      return res;
    };

    let res = run(["init", "-q"]);
    if (res.exitCode !== 0) throw new Error(`git init failed: ${res.stderr.toString().trim()}`);

    res = run(["remote", "add", "--", "origin", repository]);
    if (res.exitCode !== 0) throw new Error(`git remote add failed: ${res.stderr.toString().trim()}`);

    // Try shallow partial fetch of exact commit first (omits blobs > 2 MB at transport layer).
    let usedBlobFilter = true;
    res = run(["fetch", "--depth", "1", `--filter=${blobFilterSpec}`, "--no-recurse-submodules", "origin", commit]);
    if (res.exitCode !== 0) {
      const firstErr = res.stderr.toString().trim();
      // Only fall back to full-branch partial fetch if server explicitly disallows fetching unadvertised SHA.
      if (/unadvertised object/i.test(firstErr)) {
        res = run(["fetch", `--filter=${blobFilterSpec}`, "--no-recurse-submodules", "origin"]);
        if (res.exitCode !== 0) {
          throw new Error(`git fetch ${repository} failed: ${res.stderr.toString().trim()}`);
        }
      } else if (/filter|invalid filter-spec/i.test(firstErr)) {
        usedBlobFilter = false;
        res = run(["fetch", "--depth", "1", "--no-recurse-submodules", "origin", commit]);
        if (res.exitCode !== 0) {
          throw new Error(`git fetch ${repository} @ ${commit} failed: ${res.stderr.toString().trim()}`);
        }
      } else {
        throw new Error(`git fetch ${repository} @ ${commit} failed: ${firstErr}`);
      }
    }

    // Verify commit object exists locally without lazy-fetching
    res = run(["cat-file", "-e", `${commit}^{commit}`], { noLazyFetch: true });
    if (res.exitCode !== 0) {
      throw new Error(`Commit ${commit} was not found in ${repository}`);
    }

    // Inspect the target tree BEFORE checkout with `--no-lazy-fetch` and `-z` (no `-l` here so Git
    // never triggers promisor downloads of omitted >2 MB blobs). Reject symlinks (120000),
    // submodules (160000), empty/missing subfolders, and blobs over 2 MB.
    const lsArgs = ["ls-tree", "-r", "-z", commit];
    if (folder) lsArgs.push("--", folder);
    res = run(lsArgs, { noLazyFetch: true, literalPathspecs: true });
    if (res.exitCode !== 0) {
      throw new Error(`git ls-tree ${commit} failed: ${res.stderr.toString().trim()}`);
    }
    const records = res.stdout.toString("utf8").split("\0").filter(Boolean);
    if (records.length === 0) {
      throw new Error(`Add-on folder "${folder || "."}" does not exist or is empty at commit ${commit}`);
    }

    const blobs: Array<{ oid: string; relPath: string }> = [];
    for (const rec of records) {
      const tab = rec.indexOf("\t");
      if (tab < 0) continue;
      const meta = rec.slice(0, tab).trim().split(/\s+/);
      const relPath = rec.slice(tab + 1);
      const mode = meta[0];
      const type = meta[1];
      const oid = meta[2];
      if (mode === "120000") {
        throw new Error(`Symlinks are not allowed in an add-on repository: "${relPath}"`);
      }
      if (mode === "160000") {
        throw new Error(`Git submodules are not allowed in an add-on repository: "${relPath}"`);
      }
      if (type === "blob" && oid) {
        blobs.push({ oid, relPath });
      }
    }

    if (blobs.length > 0) {
      const batchInput = new TextEncoder().encode(`${blobs.map((b) => b.oid).join("\n")}\n`);
      res = run(["cat-file", "--batch-check"], { noLazyFetch: true, stdin: batchInput });
      if (res.exitCode !== 0) {
        throw new Error(`git cat-file --batch-check failed: ${res.stderr.toString().trim()}`);
      }
      const lines = res.stdout.toString("utf8").trim().split(/\r?\n/);
      if (lines.length !== blobs.length) {
        throw new Error(`Unexpected git cat-file output count (${lines.length} != ${blobs.length})`);
      }
      for (let i = 0; i < blobs.length; i++) {
        const { oid, relPath } = blobs[i]!;
        const parts = lines[i]!.trim().split(/\s+/);
        if (parts[1] === "missing") {
          if (usedBlobFilter) {
            throw new Error(`File "${relPath}" exceeds 2 MB limit (omitted by partial clone filter)`);
          }
          throw new Error(`Missing git blob ${oid} for "${relPath}"`);
        }
        const blobSize = Number(parts[2]);
        if (!Number.isFinite(blobSize) || blobSize > maxBlobBytes) {
          throw new Error(`File "${relPath}" exceeds 2 MB limit (${blobSize} bytes)`);
        }
      }
    }

    // Checkout only the target folder when specified, avoiding unrelated files in monorepos.
    if (folder) {
      res = run(["sparse-checkout", "init", "--no-cone"]);
      if (res.exitCode !== 0) throw new Error(`git sparse-checkout init failed: ${res.stderr.toString().trim()}`);
      res = run(["sparse-checkout", "set", "--", `/${folder}/`]);
      if (res.exitCode !== 0) throw new Error(`git sparse-checkout set failed: ${res.stderr.toString().trim()}`);
    }

    res = run(["checkout", "--detach", "--no-recurse-submodules", commit], { noLazyFetch: true });
    if (res.exitCode !== 0) {
      throw new Error(`git checkout ${commit} failed: ${res.stderr.toString().trim()}`);
    }

    const head = run(["rev-parse", "HEAD"]);
    const actual = head.stdout.toString().trim();
    if (actual !== commit) {
      throw new Error(`Checked out commit ${actual} does not match expected ${commit}`);
    }
    return dir;
  } catch (err) {
    rmSync(dir, { recursive: true, force: true });
    throw err;
  }
}

/**
 * Checks syntax of every `.lua` file in a packed add-on using `luau-compile`, when available.
 */
export function checkLuauSyntax(
  files: ReadonlyMap<string, Uint8Array>,
  luauCompileBin?: string,
): string[] {
  if (!luauCompileBin) return [];
  const luaFiles = [...files.entries()].filter(([name]) => name.endsWith(".lua"));
  if (luaFiles.length === 0) return [];

  const tmp = mkdtempSync(join(tmpdir(), "books-addons-luau-"));
  const tmpReal = realpathSync(tmp);
  const errors: string[] = [];
  try {
    for (const [name, bytes] of luaFiles) {
      const target = resolve(tmpReal, name);
      if (!target.startsWith(`${tmpReal}${sep}`)) {
        errors.push(`Luau check refused unsafe path "${name}"`);
        continue;
      }
      mkdirSync(dirname(target), { recursive: true });
      writeFileSync(target, bytes);
      let res: ReturnType<typeof Bun.spawnSync>;
      try {
        res = Bun.spawnSync([luauCompileBin, "--binary", target], {
          stdout: "pipe",
          stderr: "pipe",
          timeout: 15_000,
        });
      } catch (err) {
        errors.push(`Failed to run luau-compile (${luauCompileBin}): ${(err as Error).message}`);
        break;
      }
      if (res.signalCode) {
        errors.push(`Luau compile timed out on "${name}"`);
      } else if (res.exitCode !== 0) {
        const msg = (res.stderr.toString().trim() || res.stdout.toString().trim() || `exit ${res.exitCode}`).replaceAll(
          target,
          name,
        );
        errors.push(`Luau syntax error in "${name}": ${msg}`);
      }
    }
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
  return errors;
}

/**
 * Validates an unpacked add-on directory against a registry entry and all checked-list rules.
 */
export function validateAddonFolder(
  addonDir: string,
  entry: RegistryEntry,
  ctx: ValidationContext,
  opts: { luauCompile?: string; standalone?: boolean } = {},
): ValidationResult {
  const errors: string[] = [];

  if (!existsSync(addonDir) || !statSync(addonDir).isDirectory()) {
    return { ok: false, entry, errors: [`Add-on folder "${entry.folder || "."}" does not exist in repository`] };
  }

  const manifestPath = join(addonDir, "addon.json");
  if (!existsSync(manifestPath)) {
    return { ok: false, entry, errors: ["Missing addon.json in add-on folder"] };
  }

  let parsedRaw: unknown;
  try {
    parsedRaw = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (err) {
    return { ok: false, entry, errors: [`Invalid JSON in addon.json: ${(err as Error).message}`] };
  }
  if (!parsedRaw || typeof parsedRaw !== "object" || Array.isArray(parsedRaw)) {
    return { ok: false, entry, errors: ["addon.json must contain a JSON object"] };
  }
  const manifest = parsedRaw as Manifest;

  // 1. JSON Schema validation
  for (const p of validateJsonSchema(ctx.schema, manifest)) {
    errors.push(`addon.json ${p.path}: ${p.message}`);
  }

  // 2. Registry <-> manifest consistency (registry submissions only)
  if (!opts.standalone) {
    if (manifest.id !== entry.id) {
      errors.push(`addon.json id ("${manifest.id}") does not match registry id ("${entry.id}")`);
    }
    if (manifest.version !== entry.version) {
      errors.push(`addon.json version ("${manifest.version}") does not match registry version ("${entry.version}")`);
    }
    if (manifest.license !== entry.license) {
      errors.push(`addon.json license ("${manifest.license}") does not match registry license ("${entry.license}")`);
    }
  }

  // 3. Reserved IDs and Koona names
  if (
    typeof manifest.id === "string" &&
    (manifest.id === "app.koona" || manifest.id.startsWith("app.koona.") || ctx.includedIds.has(manifest.id))
  ) {
    errors.push(`id "${manifest.id}" is reserved (reserved_id)`);
  }
  if (typeof manifest.author?.name === "string" && saysKoona(manifest.author.name)) {
    errors.push(`author.name "${manifest.author.name}" cannot contain "Koona" (reserved_name)`);
  }
  if (manifest.name && typeof manifest.name === "object" && !Array.isArray(manifest.name)) {
    for (const [lang, label] of Object.entries(manifest.name)) {
      if (typeof label !== "string") continue;
      if (saysKoona(label)) {
        errors.push(`name.${lang} "${label}" cannot contain "Koona" (reserved_name)`);
      }
      const folded = foldNameKey(label);
      if (folded && ctx.includedNames.has(folded)) {
        errors.push(`name.${lang} "${label}" conflicts with an included add-on name (name_taken)`);
      }
    }
  }

  // 4. Checked license allowlist
  if (typeof manifest.license === "string" && !ctx.checkedLicenses.includes(manifest.license)) {
    errors.push(`license "${manifest.license}" is not allowed (licence_not_allowed)`);
  }

  // 5. Placeholders (review-rules.json)
  errors.push(...checkPlaceholders(manifest, ctx.reviewRules));

  // 6. Test pack (enforces allowed extensions, file limits, UTF-8, no symlinks, manifest files)
  let packed: PackedAddon | undefined;
  try {
    packed = packAddonDir(addonDir);
  } catch (err) {
    errors.push(`Package check failed: ${(err as Error).message}`);
  }

  // 7. LICENSE.md check (from packed files if available, else directly from folder)
  const licenseName = ctx.reviewRules.license_file.name;
  let licenseBytes: Uint8Array | undefined;
  if (packed) {
    licenseBytes = packed.files.get(licenseName);
  } else {
    const licensePath = join(addonDir, licenseName);
    if (existsSync(licensePath) && statSync(licensePath).isFile()) {
      licenseBytes = new Uint8Array(readFileSync(licensePath));
    }
  }
  const licenseProblem = checkLicenseText(licenseBytes, ctx.reviewRules.license_file);
  if (licenseProblem) {
    errors.push(licenseProblem);
  }

  // 8. Optional Luau syntax check (via luau-compile in CI or locally)
  if (packed && opts.luauCompile) {
    errors.push(...checkLuauSyntax(packed.files, opts.luauCompile));
  }

  return { ok: errors.length === 0, entry, errors, packed };
}

/**
 * Validates a standalone local add-on folder (such as `external/<folder>` or an author's local checkout)
 * without requiring a `registry/<id>.json` pointer file.
 */
export function validateStandaloneAddonDir(
  addonDir: string,
  ctx: ValidationContext,
  opts: { luauCompile?: string } = {},
): ValidationResult {
  const emptyEntry: RegistryEntry = {
    id: "",
    version: "",
    repository: "",
    folder: basename(addonDir),
    commit: "",
    license: "",
  };
  if (!existsSync(addonDir) || !statSync(addonDir).isDirectory()) {
    return { ok: false, entry: emptyEntry, errors: [`Add-on folder "${addonDir}" does not exist`] };
  }
  const manifestPath = join(addonDir, "addon.json");
  if (!existsSync(manifestPath)) {
    return { ok: false, entry: emptyEntry, errors: ["Missing addon.json in add-on folder"] };
  }
  let rawManifest: unknown;
  try {
    rawManifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  } catch (err) {
    return { ok: false, entry: emptyEntry, errors: [`Invalid JSON in addon.json: ${(err as Error).message}`] };
  }
  if (!rawManifest || typeof rawManifest !== "object" || Array.isArray(rawManifest)) {
    return { ok: false, entry: emptyEntry, errors: ["addon.json must contain a JSON object"] };
  }
  const manifest = rawManifest as Partial<Manifest>;

  const entry: RegistryEntry = {
    id: typeof manifest.id === "string" ? manifest.id : "",
    version: typeof manifest.version === "string" ? manifest.version : "",
    repository: "",
    folder: basename(addonDir),
    commit: "",
    license: typeof manifest.license === "string" ? manifest.license : "",
  };
  return validateAddonFolder(addonDir, entry, ctx, { ...opts, standalone: true });
}

/**
 * Full end-to-end validation of a `registry/<id>.json` file (including cloning at the exact commit).
 */
export function validateRegistryFile(
  filePath: string,
  ctx: ValidationContext,
  opts: { clone?: (repo: string, commit: string, folder?: string) => string; luauCompile?: string } = {},
): ValidationResult {
  const fileName = basename(filePath);
  let raw: unknown;
  try {
    raw = JSON.parse(readFileSync(filePath, "utf8"));
  } catch (err) {
    return {
      ok: false,
      entry: { id: basename(fileName, ".json"), version: "", repository: "", folder: "", commit: "", license: "" },
      errors: [`${fileName}: invalid JSON (${(err as Error).message})`],
    };
  }

  const parsed = validateRegistryEntry(raw, fileName, ctx.checkedLicenses);
  if (!parsed.entry || parsed.errors.length > 0) {
    return {
      ok: false,
      entry: parsed.entry ?? {
        id: basename(fileName, ".json"),
        version: "",
        repository: "",
        folder: "",
        commit: "",
        license: "",
      },
      errors: parsed.errors,
    };
  }

  const entry = parsed.entry;
  const cloneFn = opts.clone ?? cloneAtCommit;
  let clonedDir: string;
  try {
    clonedDir = cloneFn(entry.repository, entry.commit, entry.folder);
  } catch (err) {
    return {
      ok: false,
      entry,
      errors: [`Failed to clone ${entry.repository} @ ${entry.commit}: ${(err as Error).message}`],
    };
  }

  try {
    const rootReal = realpathSync(clonedDir);
    const candidate = entry.folder ? resolve(rootReal, entry.folder) : rootReal;
    if (!existsSync(candidate)) {
      return { ok: false, entry, errors: [`Add-on folder "${entry.folder || "."}" does not exist in repository`] };
    }
    const addonReal = realpathSync(candidate);
    if (addonReal !== rootReal && !addonReal.startsWith(`${rootReal}${sep}`)) {
      return { ok: false, entry, errors: [`Folder "${entry.folder}" escapes repository root`] };
    }
    return validateAddonFolder(addonReal, entry, ctx, { luauCompile: opts.luauCompile });
  } finally {
    if (!opts.clone) {
      rmSync(clonedDir, { recursive: true, force: true });
    }
  }
}

export interface LiveIndexLike {
  addons: Array<{
    id: string;
    versions: Array<{ version: string; sha256: string }>;
  }>;
}

/**
 * Checks that an already-published `id@version` in the live index is not being mutated
 * (e.g. by changing `external/<folder>` or `registry/<id>.json` without bumping `version`).
 */
export function checkAgainstLiveIndex(
  entry: Pick<RegistryEntry, "id" | "version"> & { commit?: string },
  packed: PackedAddon,
  liveIndex: LiveIndexLike | null,
): string | null {
  if (!liveIndex) return null;
  const liveAddon = liveIndex.addons.find((a) => a.id === entry.id);
  const liveVersion = liveAddon?.versions.find((v) => v.version === entry.version);
  if (!liveVersion) return null;
  if (liveVersion.sha256 !== packed.sha256) {
    const where = entry.commit ? `commit ${entry.commit}` : "current files";
    return `Immutability violation: ${entry.id}@${entry.version} is already published with sha256=${liveVersion.sha256}, but ${where} packs to ${packed.sha256}. Bump version instead of mutating a published version.`;
  }
  return null;
}

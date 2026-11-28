import { existsSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { packAddonDir } from "./lib/pack.ts";
import { DEFAULT_BASE_URL, fetchLiveJson, type IndexFile } from "./lib/publish.ts";
import {
  checkAgainstLiveIndex,
  checkLuauSyntax,
  foldNameKey,
  loadValidationContext,
  validateRegistryFile,
  validateStandaloneAddonDir,
} from "./lib/validate.ts";

const USAGE = "Usage: bun scripts/validate-pr.ts [--live-url <url>] [--offline] [--require-luau] [registry-file...]";
const repoRoot = resolve(import.meta.dir, "..");
const ctx = loadValidationContext(repoRoot);

let liveUrl = DEFAULT_BASE_URL;
let offline = false;
let requireLuau = false;
const fileArgs: string[] = [];

const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i++) {
  const token = argv[i]!;
  if (token === "--help" || token === "-h") {
    console.log(USAGE);
    process.exit(0);
  } else if (token === "--live-url") {
    const val = argv[++i];
    if (!val || val.startsWith("-")) {
      console.error(`--live-url requires a URL\n${USAGE}`);
      process.exit(2);
    }
    liveUrl = val;
  } else if (token === "--offline") {
    offline = true;
  } else if (token === "--require-luau") {
    requireLuau = true;
  } else if (token.startsWith("-")) {
    console.error(`Unknown option: ${token}\n${USAGE}`);
    process.exit(2);
  } else {
    fileArgs.push(token);
  }
}

const luauCompile = process.env.LUAU_COMPILE || Bun.which("luau-compile") || undefined;
if (requireLuau && !luauCompile) {
  console.error("FAIL: --require-luau was passed but luau-compile is not available on PATH or LUAU_COMPILE.");
  process.exit(1);
}
if (luauCompile) {
  console.log(`Using Luau compiler: ${luauCompile}`);
}

let filesToCheck: string[] = [];
if (fileArgs.length > 0) {
  filesToCheck = fileArgs.map((p) => resolve(process.cwd(), p));
} else {
  const registryDir = join(repoRoot, "registry");
  if (existsSync(registryDir)) {
    filesToCheck = readdirSync(registryDir)
      .filter((f) => f.endsWith(".json"))
      .sort()
      .map((f) => join(registryDir, f));
  }
}

let liveIndex: IndexFile | null = null;
if (!offline) {
  const url = `${liveUrl.replace(/\/?$/, "/")}index.json`;
  liveIndex = await fetchLiveJson<IndexFile>(url, fetch);
}

let failed = false;
const seenIds = new Map<string, string>();
const seenNames = new Map<string, string>();

function checkNames(id: string, names: Record<string, string> | undefined, sourceLabel: string): string[] {
  const errs: string[] = [];
  if (!names) return errs;
  for (const [lang, label] of Object.entries(names)) {
    if (typeof label !== "string") continue;
    const key = foldNameKey(label);
    if (!key) continue;
    const prev = seenNames.get(key);
    if (prev && prev !== id) {
      errs.push(`name.${lang} "${label}" conflicts with already listed add-on "${prev}" (name_taken)`);
    } else {
      seenNames.set(key, id);
    }
  }
  return errs;
}

// 1. Verify all included examples pack cleanly and respect live immutability
const examplesDir = join(repoRoot, "examples");
if (existsSync(examplesDir)) {
  const examples = readdirSync(examplesDir).sort();
  let packedCount = 0;
  for (const name of examples) {
    const dir = join(examplesDir, name);
    if (!existsSync(join(dir, "addon.json"))) continue;
    try {
      const p = packAddonDir(dir);
      const dup = seenIds.get(p.id);
      const nameErrors = checkNames(p.id, p.manifest.name, `examples/${name}`);
      const luaErrors = checkLuauSyntax(p.files, luauCompile);
      const immutabilityError = checkAgainstLiveIndex({ id: p.id, version: p.version }, p, liveIndex);
      if (dup || nameErrors.length > 0 || luaErrors.length > 0 || immutabilityError) {
        failed = true;
        console.error(`FAIL example ${name}:`);
        if (dup) console.error(`  - Duplicate add-on id "${p.id}" already defined by ${dup}`);
        for (const err of nameErrors) console.error(`  - ${err}`);
        for (const err of luaErrors) console.error(`  - ${err}`);
        if (immutabilityError) console.error(`  - ${immutabilityError}`);
        continue;
      }
      seenIds.set(p.id, `examples/${name}`);
      packedCount++;
      console.log(`OK example: ${p.id}@${p.version} (${p.size} bytes)`);
    } catch (err) {
      failed = true;
      console.error(`FAIL example ${name}: ${(err as Error).message}`);
    }
  }
  console.log(`Checked ${packedCount} included example(s).`);
}

// 2. Verify all first-party checked add-ons under external/*
const externalDir = join(repoRoot, "external");
if (existsSync(externalDir)) {
  const externals = readdirSync(externalDir).sort();
  let extCount = 0;
  for (const name of externals) {
    const dir = join(externalDir, name);
    if (!existsSync(join(dir, "addon.json"))) continue;
    const result = validateStandaloneAddonDir(dir, ctx, { luauCompile });
    if (result.ok && result.packed) {
      const dup = seenIds.get(result.packed.id);
      const nameErrors = checkNames(result.packed.id, result.packed.manifest.name, `external/${name}`);
      const immutabilityError = checkAgainstLiveIndex(result.entry, result.packed, liveIndex);
      if (dup || nameErrors.length > 0 || immutabilityError) {
        failed = true;
        console.error(`FAIL external/${name}:`);
        if (dup) console.error(`  - Duplicate add-on id "${result.packed.id}" already defined by ${dup}`);
        for (const err of nameErrors) console.error(`  - ${err}`);
        if (immutabilityError) console.error(`  - ${immutabilityError}`);
      } else {
        seenIds.set(result.packed.id, `external/${name}`);
        extCount++;
        console.log(
          `OK external: ${result.packed.id}@${result.packed.version} (${result.packed.size} bytes, sha256=${result.packed.sha256.slice(0, 12)}…)`,
        );
      }
    } else {
      failed = true;
      console.error(`FAIL external/${name}:`);
      for (const err of result.errors) {
        console.error(`  - ${err}`);
      }
    }
  }
  console.log(`Checked ${extCount} first-party external add-on(s).`);
}

// 3. Verify third-party registry/*.json entries
if (filesToCheck.length === 0) {
  console.log("No registry/*.json entries to validate.");
} else {
  for (const filePath of filesToCheck) {
    const result = validateRegistryFile(filePath, ctx, { luauCompile });
    if (result.ok && result.packed) {
      const dup = seenIds.get(result.entry.id);
      const nameErrors = checkNames(result.entry.id, result.packed.manifest.name, filePath);
      const immutabilityError = checkAgainstLiveIndex(result.entry, result.packed, liveIndex);
      if (dup || nameErrors.length > 0 || immutabilityError) {
        failed = true;
        console.error(`FAIL registry ${filePath}:`);
        if (dup) console.error(`  - Duplicate add-on id "${result.entry.id}" already defined by ${dup}`);
        for (const err of nameErrors) console.error(`  - ${err}`);
        if (immutabilityError) console.error(`  - ${immutabilityError}`);
      } else {
        seenIds.set(result.entry.id, filePath);
        console.log(
          `OK registry: ${result.entry.id}@${result.entry.version} (${result.packed.size} bytes, sha256=${result.packed.sha256.slice(0, 12)}…)`,
        );
      }
    } else {
      failed = true;
      console.error(`FAIL registry ${filePath}:`);
      for (const err of result.errors) {
        console.error(`  - ${err}`);
      }
    }
  }
}

if (failed) {
  process.exit(1);
}

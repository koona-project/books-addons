/**
 * Validates a local add-on folder against Koona's checked-list rules and optionally writes
 * the deterministic `.kbooksaddon` package.
 *
 *   bun run check-local <folder> [--out <dir>]
 */
import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join, resolve, sep } from "node:path";
import { plainEnglishKinds, plainEnglishPermissions } from "./lib/pack.ts";
import { loadValidationContext, validateStandaloneAddonDir } from "./lib/validate.ts";

const USAGE = "Usage: bun run check-local <addon-folder> [--out <dir>]";
const args = process.argv.slice(2);
if (args.includes("--help") || args.includes("-h")) {
  console.log(USAGE);
  process.exit(0);
}

let folderArg = "";
let outDir: string | undefined;
for (let i = 0; i < args.length; i++) {
  const token = args[i]!;
  if (token === "--out") {
    const val = args[++i];
    if (!val || val.startsWith("-")) {
      console.error(`--out expects a folder path\n${USAGE}`);
      process.exit(2);
    }
    outDir = val;
  } else if (token.startsWith("--out=")) {
    outDir = token.slice("--out=".length);
    if (!outDir) {
      console.error(`--out expects a folder path\n${USAGE}`);
      process.exit(2);
    }
  } else if (token.startsWith("-")) {
    console.error(`Unknown option: ${token}\n${USAGE}`);
    process.exit(2);
  } else if (!folderArg) {
    folderArg = token;
  } else {
    console.error(`Unexpected extra argument: ${token}\n${USAGE}`);
    process.exit(2);
  }
}

if (!folderArg) {
  console.error(USAGE);
  process.exit(2);
}

const callerCwd = process.env.INIT_CWD || process.cwd();
const repoRoot = resolve(import.meta.dir, "..");
const ctx = loadValidationContext(repoRoot);
const targetDir = resolve(callerCwd, folderArg);
const luauCompile = process.env.LUAU_COMPILE || Bun.which("luau-compile") || undefined;

const result = validateStandaloneAddonDir(targetDir, ctx, { luauCompile });
if (!result.ok || !result.packed) {
  console.error(`FAIL ${targetDir}:`);
  for (const err of result.errors) {
    console.error(`  - ${err}`);
  }
  process.exit(1);
}

const packed = result.packed;
console.log(`OK ${packed.id}@${packed.version}`);
console.log(`  Name:        ${packed.manifest.name.en ?? packed.id}`);
console.log(`  Kinds:       ${plainEnglishKinds(packed.manifest).join(", ")}`);
console.log(`  License:     ${packed.manifest.license}`);
console.log(`  Package:     ${packed.file} (${packed.size} bytes)`);
console.log(`  SHA-256:     ${packed.sha256}`);
console.log(`  Permissions: ${plainEnglishPermissions(packed.manifest).join("; ")}`);
if (!luauCompile) {
  console.log("  Note:        luau-compile not found on PATH (Luau syntax check skipped locally)");
}

if (outDir) {
  const destDir = resolve(callerCwd, outDir);
  const targetReal = realpathSync(targetDir);
  if (destDir === targetReal || destDir.startsWith(`${targetReal}${sep}`)) {
    console.error(
      `FAIL: refusing to write ${packed.file} inside the add-on folder (${targetReal}), because .kbooksaddon files are not allowed inside an add-on folder.`,
    );
    process.exit(2);
  }
  mkdirSync(destDir, { recursive: true });
  const destFile = join(destDir, packed.file);
  writeFileSync(destFile, packed.bytes);
  console.log(`  Wrote:       ${destFile}`);
}

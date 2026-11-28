/**
 * Validates a local add-on folder against Koona's checked-list rules and optionally writes
 * the deterministic `.kbooksaddon` package.
 *
 *   bun run check-local <folder> [--out <dir>]
 */
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { plainEnglishKinds, plainEnglishPermissions } from "./lib/pack.ts";
import { loadValidationContext, validateStandaloneAddonDir } from "./lib/validate.ts";

const args = process.argv.slice(2);
if (args.length === 0 || args[0] === "--help" || args[0] === "-h") {
  console.error("Usage: bun run check-local <addon-folder> [--out <dir>]");
  process.exit(args.length === 0 ? 2 : 0);
}

let folderArg = "";
let outDir: string | undefined;
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--out") {
    outDir = args[++i];
    if (!outDir) {
      console.error("--out expects a folder path");
      process.exit(2);
    }
  } else if (!folderArg) {
    folderArg = args[i]!;
  }
}

if (!folderArg) {
  console.error("Usage: bun run check-local <addon-folder> [--out <dir>]");
  process.exit(2);
}

const repoRoot = resolve(import.meta.dir, "..");
const ctx = loadValidationContext(repoRoot);
const targetDir = resolve(process.cwd(), folderArg);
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
  const destDir = resolve(process.cwd(), outDir);
  mkdirSync(destDir, { recursive: true });
  const destFile = join(destDir, packed.file);
  writeFileSync(destFile, packed.bytes);
  console.log(`  Wrote:       ${destFile}`);
}

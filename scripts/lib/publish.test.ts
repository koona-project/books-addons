import { describe, expect, test } from "bun:test";
import { generateKeyPairSync } from "node:crypto";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import {
  fetchLiveJson,
  INDEX_CACHE_CONTROL,
  PACKAGE_CACHE_CONTROL,
  runPublish,
  serialOfUtc,
  verifyIndexSignature,
  verifyRemoteBytes,
  type FetchLike,
  type R2Client,
} from "./publish.ts";

const repoRoot = resolve(import.meta.dir, "../..");
const EXAMPLE_COUNT = readdirSync(join(repoRoot, "examples")).length;

/** Copies `examples/`, `schema/`, and `withdrawn.json` with an empty `registry/` so unit tests stay offline. */
function makeExamplesRepo(tmp: string): string {
  const dir = join(tmp, "examples-repo");
  mkdirSync(join(dir, "registry"), { recursive: true });
  cpSync(join(repoRoot, "examples"), join(dir, "examples"), { recursive: true });
  cpSync(join(repoRoot, "schema"), join(dir, "schema"), { recursive: true });
  cpSync(join(repoRoot, "withdrawn.json"), join(dir, "withdrawn.json"));
  return dir;
}

function makeTestKeyPair() {
  const { privateKey, publicKey } = generateKeyPairSync("ed25519");
  const privatePem = privateKey.export({ format: "pem", type: "pkcs8" }).toString();
  const spki = publicKey.export({ format: "der", type: "spki" }) as Buffer;
  // Last 32 bytes of Ed25519 SPKI DER are the raw public key
  const rawPubB64 = spki.subarray(spki.length - 32).toString("base64");
  return { privatePem, rawPubB64 };
}

function createMockR2() {
  const store = new Map<string, { data: Uint8Array; type?: string; cacheControl?: string }>();
  const writes: Array<{ key: string; cacheControl?: string }> = [];

  const s3: R2Client = {
    async list({ prefix = "" }) {
      const contents = [...store.entries()]
        .filter(([k]) => k.startsWith(prefix))
        .map(([key, v]) => ({ key, size: v.data.length }));
      return { contents, isTruncated: false };
    },
    async write(key, data, opts) {
      const bytes = typeof data === "string" ? new TextEncoder().encode(data) : new Uint8Array(data);
      store.set(key, { data: bytes, type: opts?.type, cacheControl: opts?.cacheControl });
      writes.push({ key, cacheControl: opts?.cacheControl });
      return bytes.length;
    },
  };

  const seenHeaders: Array<{
    url: string;
    ua: string | null;
    ae: string | null;
    decompress?: boolean;
    redirect?: RequestRedirect;
    cache?: RequestCache;
  }> = [];
  const fetchFn: FetchLike = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    seenHeaders.push({
      url,
      ua: headers.get("User-Agent"),
      ae: headers.get("Accept-Encoding"),
      decompress: init?.decompress,
      redirect: init?.redirect,
      cache: init?.cache,
    });
    const rel = url.replace("https://addons.test/books/v1/", "books/v1/");
    const item = store.get(rel);
    if (!item) return new Response("Not Found", { status: 404 });
    return new Response(item.data, { status: 200 });
  };

  return { store, writes, seenHeaders, s3, fetchFn };
}

describe("publish", () => {
  test("fresh bucket publishes all examples, skips unchanged on second run, refuses mutation", async () => {
    const tmp = mkdtempSync(join(tmpdir(), "books-addons-pub-test-"));
    try {
      const examplesRepo = makeExamplesRepo(tmp);
      const { privatePem, rawPubB64 } = makeTestKeyPair();
      const keysPath = join(tmp, "addons-keys.json");
      writeFileSync(keysPath, JSON.stringify({ keys: [rawPubB64] }));

      const mock = createMockR2();
      const logs: string[] = [];

      // 1. First publish to fresh bucket
      const res1 = await runPublish({
        repoRoot: examplesRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        now: new Date("2026-11-21T14:00:00Z"),
        log: (m) => logs.push(m),
      });

      expect(res1.changed).toBe(true);
      expect(res1.serial).toBe(202611211400);
      expect(res1.uploadedPackages.length).toBe(EXAMPLE_COUNT);
      expect(res1.skippedPackages.length).toBe(0);

      // Verify Cache-Control headers
      const pkgWrites = mock.writes.filter((w) => w.key.endsWith(".kbooksaddon"));
      expect(pkgWrites.length).toBe(EXAMPLE_COUNT);
      for (const w of pkgWrites) {
        expect(w.cacheControl).toBe(PACKAGE_CACHE_CONTROL);
      }
      const metaWrites = mock.writes.filter((w) => !w.key.endsWith(".kbooksaddon"));
      expect(metaWrites.map((w) => w.key)).toEqual([
        "books/v1/index.json.sig",
        "books/v1/index.json",
        "books/v1/catalog.json",
      ]);
      for (const w of metaWrites) {
        expect(w.cacheControl).toBe(INDEX_CACHE_CONTROL);
      }

      // Verify HTTPS verification used KoonaBooks headers + decompress: false + redirect: error + cache: no-store
      expect(
        mock.seenHeaders.every(
          (h) =>
            h.ua === "KoonaBooks" &&
            h.ae === "identity" &&
            h.decompress === false &&
            h.redirect === "error" &&
            h.cache === "no-store",
        ),
      ).toBe(true);

      // Verify signature
      expect(verifyIndexSignature(new TextEncoder().encode(res1.indexJson), res1.signature, [rawPubB64])).toBe(true);

      // 2. Second publish with no changes -> skips everything, 0 writes!
      const writesBefore = mock.writes.length;
      const logs2: string[] = [];
      const res2 = await runPublish({
        repoRoot: examplesRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        now: new Date("2026-11-21T15:00:00Z"),
        log: (m) => logs2.push(m),
      });

      expect(res2.changed).toBe(false);
      expect(res2.uploadedPackages).toEqual([]);
      expect(res2.skippedPackages.length).toBe(EXAMPLE_COUNT);
      expect(mock.writes.length).toBe(writesBefore);
      expect(logs2.some((l) => l.includes("Already up to date"))).toBe(true);

      // 3. Immutability check: tamper with live index SHA-256 for one version -> must throw!
      const liveIdx = JSON.parse(new TextDecoder().decode(mock.store.get("books/v1/index.json")!.data));
      liveIdx.addons[0].versions[0].sha256 = "0".repeat(64);
      mock.store.set("books/v1/index.json", {
        data: new TextEncoder().encode(JSON.stringify(liveIdx)),
      });

      await expect(
        runPublish({
          repoRoot: examplesRepo,
          baseUrl: "https://addons.test/books/v1/",
          signingKeyPem: privatePem,
          keysFilePath: keysPath,
          s3: mock.s3,
          fetchFn: mock.fetchFn,
          log: () => {},
        }),
      ).rejects.toThrow(/Immutability violation/);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });

  test("aborts before uploading anything when signing key does not match addons-keys.json", async () => {
    const tmp = mkdtempSync(join(tmpdir(), "books-addons-badkey-"));
    try {
      const examplesRepo = makeExamplesRepo(tmp);
      const k1 = makeTestKeyPair();
      const k2 = makeTestKeyPair();
      const keysPath = join(tmp, "addons-keys.json");
      writeFileSync(keysPath, JSON.stringify({ keys: [k2.rawPubB64] }));

      const mock = createMockR2();
      await expect(
        runPublish({
          repoRoot: examplesRepo,
          baseUrl: "https://addons.test/books/v1/",
          signingKeyPem: k1.privatePem,
          keysFilePath: keysPath,
          s3: mock.s3,
          fetchFn: mock.fetchFn,
          log: () => {},
        }),
      ).rejects.toThrow(/Signature self-verification FAILED/);
      expect(mock.writes.length).toBe(0);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });

  test("supports --dry-run and --out local folder mode", async () => {
    const tmp = mkdtempSync(join(tmpdir(), "books-addons-out-"));
    try {
      const examplesRepo = makeExamplesRepo(tmp);
      const { privatePem, rawPubB64 } = makeTestKeyPair();
      const keysPath = join(tmp, "addons-keys.json");
      writeFileSync(keysPath, JSON.stringify({ keys: [rawPubB64] }));

      const outDir = join(tmp, "dist");
      const res = await runPublish({
        repoRoot: examplesRepo,
        outDir,
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        log: () => {},
      });

      expect(res.uploadedPackages.length).toBe(EXAMPLE_COUNT);
      expect(existsSync(join(outDir, "index.json"))).toBe(true);
      expect(existsSync(join(outDir, "index.json.sig"))).toBe(true);
      expect(existsSync(join(outDir, "catalog.json"))).toBe(true);

      const cat = JSON.parse(readFileSync(join(outDir, "catalog.json"), "utf8"));
      expect(cat.format).toBe(1);
      expect(cat.addons.length).toBe(EXAMPLE_COUNT);

      // Dry-run touches nothing
      const mock = createMockR2();
      const dryRes = await runPublish({
        repoRoot: examplesRepo,
        baseUrl: "https://addons.test/books/v1/",
        dryRun: true,
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        log: () => {},
      });
      expect(dryRes.changed).toBe(true);
      expect(mock.writes.length).toBe(0);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });

  test("publishes third-party registry entry with listing & codes and skips re-cloning when unchanged", async () => {
    const tmp = mkdtempSync(join(tmpdir(), "books-addons-reg-pub-"));
    try {
      // Minimal fake repo with schema + registry + 1 third-party add-on
      const fakeRepo = join(tmp, "repo");
      mkdirSync(join(fakeRepo, "registry"), { recursive: true });
      mkdirSync(join(fakeRepo, "schema"), { recursive: true });
      mkdirSync(join(fakeRepo, "examples"), { recursive: true });
      for (const f of ["addon.schema.json", "checked-licenses.json", "review-rules.json"]) {
        writeFileSync(join(fakeRepo, "schema", f), readFileSync(join(repoRoot, "schema", f)));
      }
      writeFileSync(join(fakeRepo, "withdrawn.json"), "[]\n");

      const { privatePem, rawPubB64 } = makeTestKeyPair();
      const keysPath = join(fakeRepo, "schema", "addons-keys.json");
      writeFileSync(keysPath, JSON.stringify({ keys: [rawPubB64] }));

      // Third-party add-on directory (returned by mock cloneFn)
      const addonSrc = join(tmp, "author-repo");
      mkdirSync(join(addonSrc, "locales"), { recursive: true });
      writeFileSync(
        join(addonSrc, "addon.json"),
        JSON.stringify({
          schema: 1,
          id: "dev.janedoe.notes",
          version: "1.0.0",
          api: 1,
          min_app: "1.0.0",
          name: { en: "Shelf Notes" },
          summary: { en: "Copy book citations as Markdown" },
          category: "tools",
          author: { name: "Jane Doe", url: "https://janedoe.dev" },
          source: "https://janedoe.dev",
          license: "MIT",
          permissions: { book_details: true },
          privacy: { sends: [], collects: [] },
          provides: [{ type: "book_action", id: "copy_note", entry: "notes.lua", gives: "text" }],
        }),
      );
      writeFileSync(join(addonSrc, "notes.lua"), "return {}\n");
      writeFileSync(join(addonSrc, "locales", "en.json"), JSON.stringify({ "action.copy_note.label": "Copy note" }));
      writeFileSync(
        join(addonSrc, "LICENSE.md"),
        `MIT License\n\nCopyright (c) 2026 Jane Doe\n\nPermission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files.\n`,
      );

      writeFileSync(
        join(fakeRepo, "registry", "dev.janedoe.notes.json"),
        JSON.stringify({
          id: "dev.janedoe.notes",
          version: "1.0.0",
          repository: "https://github.com/janedoe/notes",
          folder: "",
          commit: "0123456789abcdef0123456789abcdef01234567",
          license: "MIT",
        }),
      );

      let cloneCalls = 0;
      const cloneFn = () => {
        cloneCalls++;
        return addonSrc;
      };

      const mock = createMockR2();
      const res1 = await runPublish({
        repoRoot: fakeRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        cloneFn,
        log: () => {},
      });

      expect(cloneCalls).toBe(1);
      expect(res1.uploadedPackages).toEqual(["dev.janedoe.notes-1.0.0.kbooksaddon"]);
      const idx = JSON.parse(res1.indexJson);
      expect(idx.addons[0].listing.name.en).toBe("Shelf Notes");
      expect(idx.addons[0].versions[0].may).toContain("book_details");
      expect(idx.addons[0].versions[0].author).toBe("Jane Doe");
      const cat = JSON.parse(res1.catalogJson);
      expect(cat.addons[0].group).toBe("checked");
      expect(cat.addons[0].source).toBe("https://janedoe.dev/");

      // Second run: unchanged -> MUST NOT re-clone or spuriously republish normalized source URL!
      const res2 = await runPublish({
        repoRoot: fakeRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        cloneFn,
        log: () => {},
      });
      expect(res2.changed).toBe(false);
      expect(cloneCalls).toBe(1);

      // Maintenance patch (publishing 0.9.1 when 1.0.0 is already live) keeps 1.0.0 in catalog.json
      writeFileSync(
        join(addonSrc, "addon.json"),
        JSON.stringify({
          schema: 1,
          id: "dev.janedoe.notes",
          version: "0.9.1",
          api: 1,
          min_app: "1.0.0",
          name: { en: "Old Shelf Notes" },
          summary: { en: "Older maintenance release" },
          category: "tools",
          author: { name: "Jane Doe", url: "https://janedoe.dev" },
          source: "https://janedoe.dev",
          license: "MIT",
          permissions: { book_details: true },
          privacy: { sends: [], collects: [] },
          provides: [{ type: "book_action", id: "copy_note", entry: "notes.lua", gives: "text" }],
        }),
      );
      writeFileSync(
        join(fakeRepo, "registry", "dev.janedoe.notes.json"),
        JSON.stringify({
          id: "dev.janedoe.notes",
          version: "0.9.1",
          repository: "https://github.com/janedoe/notes",
          folder: "",
          commit: "fedcba9876543210fedcba9876543210fedcba98",
          license: "MIT",
        }),
      );
      const res3 = await runPublish({
        repoRoot: fakeRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        cloneFn,
        now: new Date("2026-11-29T10:00:00Z"),
        log: () => {},
      });
      expect(res3.changed).toBe(true);
      expect(res3.uploadedPackages).toEqual(["dev.janedoe.notes-0.9.1.kbooksaddon"]);
      const cat3 = JSON.parse(res3.catalogJson);
      expect(cat3.addons[0].version).toBe("1.0.0");
      expect(cat3.addons[0].name).toBe("Shelf Notes");
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });

  test("supports pre-DNS cutover with separate --live-url (VPS) and --verify-url (R2)", async () => {
    const tmp = mkdtempSync(join(tmpdir(), "books-addons-cutover-"));
    try {
      const examplesRepo = makeExamplesRepo(tmp);
      const { privatePem, rawPubB64 } = makeTestKeyPair();
      const keysPath = join(tmp, "addons-keys.json");
      writeFileSync(keysPath, JSON.stringify({ keys: [rawPubB64] }));

      // Seed an existing VPS live index at serial 5 with 1 published add-on
      const vpsStore = new Map<string, Uint8Array>();
      const r2 = createMockR2();

      // First pack locally to get exact hash for book-links
      const initialOut = join(tmp, "init");
      const initRes = await runPublish({
        repoRoot: examplesRepo,
        outDir: initialOut,
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        log: () => {},
      });
      const initIdx = JSON.parse(initRes.indexJson);
      const vpsIndex = {
        ...initIdx,
        serial: 202611211530,
        addons: initIdx.addons.filter((a: any) => a.id !== "app.koona.google-books" && a.id !== "app.koona.wikidata"),
      };
      vpsStore.set("index.json", new TextEncoder().encode(JSON.stringify(vpsIndex)));

      const cutoverFetch: FetchLike = async (input, init) => {
        const url = String(input);
        if (url.startsWith("https://vps.test/books/v1/")) {
          const rel = url.slice("https://vps.test/books/v1/".length);
          const data = vpsStore.get(rel);
          return data ? new Response(data, { status: 200 }) : new Response("Not Found", { status: 404 });
        }
        if (url.startsWith("https://r2.test/books/v1/")) {
          const rel = `books/v1/${url.slice("https://r2.test/books/v1/".length)}`;
          const item = r2.store.get(rel);
          return item ? new Response(item.data, { status: 200 }) : new Response("Not Found", { status: 404 });
        }
        return new Response("Not Found", { status: 404 });
      };

      const res = await runPublish({
        repoRoot: examplesRepo,
        liveUrl: "https://vps.test/books/v1/",
        verifyUrl: "https://r2.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: r2.s3,
        fetchFn: cutoverFetch,
        now: new Date("2026-11-21T15:30:00Z"),
        verifyRetryDelayMs: 0,
        log: () => {},
      });

      // Serial incremented from VPS (202611211530 -> 202611211531), all example packages seeded into fresh R2 & verified on r2.test!
      expect(res.serial).toBe(202611211531);
      expect(res.uploadedPackages.length).toBe(EXAMPLE_COUNT);
      expect(r2.store.has("books/v1/index.json")).toBe(true);
      expect(r2.store.has("books/v1/index.json.sig")).toBe(true);
      expect(r2.store.has("books/v1/catalog.json")).toBe(true);
      expect(r2.store.has("books/v1/app.koona.wikidata-2.0.0.kbooksaddon")).toBe(true);
      expect(r2.store.has("books/v1/app.koona.book-links-1.0.0.kbooksaddon")).toBe(true);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });

  test("serialOfUtc formats UTC YYYYMMDDHHMM as safe integer", () => {
    expect(serialOfUtc(new Date("2026-11-21T09:05:42Z"))).toBe(202611210905);
  });

  test("rejects non-identity Content-Encoding and retries transient errors in verifyRemoteBytes", async () => {
    const payload = new TextEncoder().encode('{"ok":true}');

    // fetchLiveJson rejects gzip Content-Encoding
    const gzipFetch: FetchLike = async () =>
      new Response(payload, { status: 200, headers: { "Content-Encoding": "gzip" } });
    await expect(fetchLiveJson("https://addons.test/books/v1/index.json", gzipFetch)).rejects.toThrow(
      /Unexpected Content-Encoding "gzip"/,
    );

    // verifyRemoteBytes rejects non-identity Content-Encoding
    await expect(
      verifyRemoteBytes("https://addons.test/books/v1/index.json", payload, gzipFetch, {
        maxAttempts: 2,
        retryDelayMs: 0,
      }),
    ).rejects.toThrow(/Unexpected Content-Encoding "gzip"/);

    // verifyRemoteBytes accepts explicit identity Content-Encoding
    const identityFetch: FetchLike = async () =>
      new Response(payload, { status: 200, headers: { "Content-Encoding": "identity" } });
    await expect(
      verifyRemoteBytes("https://addons.test/books/v1/index.json", payload, identityFetch, {
        retryDelayMs: 0,
      }),
    ).resolves.toBeUndefined();

    // verifyRemoteBytes retries transient HTTP 503 and stale-byte mismatch, succeeding on attempt 3
    let attempts = 0;
    const flakyFetch: FetchLike = async () => {
      attempts++;
      if (attempts === 1) return new Response("Service Unavailable", { status: 503 });
      if (attempts === 2) return new Response(new TextEncoder().encode("stale"), { status: 200 });
      return new Response(payload, { status: 200 });
    };
    await verifyRemoteBytes("https://addons.test/books/v1/index.json", payload, flakyFetch, {
      maxAttempts: 3,
      retryDelayMs: 0,
    });
    expect(attempts).toBe(3);

    // Fails after exhausting maxAttempts
    let failAttempts = 0;
    const always503: FetchLike = async () => {
      failAttempts++;
      return new Response("Unavailable", { status: 503 });
    };
    await expect(
      verifyRemoteBytes("https://addons.test/books/v1/index.json", payload, always503, {
        maxAttempts: 3,
        retryDelayMs: 0,
      }),
    ).rejects.toThrow(/HTTP 503/);
    expect(failAttempts).toBe(3);
  });

  test("publishes external/* add-ons directly as checked, stays idempotent, and rejects duplicate registry ids", async () => {
    const tmp = mkdtempSync(join(tmpdir(), "books-addons-ext-pub-"));
    try {
      const fakeRepo = makeExamplesRepo(tmp);
      cpSync(join(repoRoot, "external"), join(fakeRepo, "external"), { recursive: true });
      const { privatePem, rawPubB64 } = makeTestKeyPair();
      const keysPath = join(tmp, "addons-keys.json");
      writeFileSync(keysPath, JSON.stringify({ keys: [rawPubB64] }));

      const mock = createMockR2();
      const res1 = await runPublish({
        repoRoot: fakeRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        now: new Date("2026-11-28T20:00:00Z"),
        log: () => {},
      });

      expect(res1.changed).toBe(true);
      expect(res1.uploadedPackages).toContain("dev.addme.goodreads-1.0.1.kbooksaddon");
      expect(res1.uploadedPackages).toContain("dev.addme.xteink-card-1.0.0.kbooksaddon");
      expect(res1.uploadedPackages).toContain("dev.addme.shanling-q2-1.0.0.kbooksaddon");

      const idx = JSON.parse(res1.indexJson);
      const gr = idx.addons.find((a: any) => a.id === "dev.addme.goodreads");
      const xt = idx.addons.find((a: any) => a.id === "dev.addme.xteink-card");
      expect(gr?.listing?.name?.en).toBe("Goodreads");
      expect(gr?.versions?.[0]?.may).toContain("library_organize");
      expect(xt?.listing?.name?.en).toBe("Xteink memory card");

      const cat = JSON.parse(res1.catalogJson);
      expect(cat.addons.find((a: any) => a.id === "dev.addme.goodreads")?.group).toBe("checked");
      expect(cat.addons.find((a: any) => a.id === "dev.addme.xteink-card")?.group).toBe("checked");

      // Second run is a no-op
      const res2 = await runPublish({
        repoRoot: fakeRepo,
        baseUrl: "https://addons.test/books/v1/",
        signingKeyPem: privatePem,
        keysFilePath: keysPath,
        s3: mock.s3,
        fetchFn: mock.fetchFn,
        now: new Date("2026-11-28T21:00:00Z"),
        log: () => {},
      });
      expect(res2.changed).toBe(false);

      // Duplicate ID in registry/ alongside external/ must fail
      writeFileSync(
        join(fakeRepo, "registry", "dev.addme.goodreads.json"),
        JSON.stringify({
          id: "dev.addme.goodreads",
          version: "1.0.0",
          repository: "https://github.com/koona-project/books-addons",
          folder: "external/goodreads",
          commit: "0123456789abcdef0123456789abcdef01234567",
          license: "MIT",
        }),
      );
      await expect(
        runPublish({
          repoRoot: fakeRepo,
          baseUrl: "https://addons.test/books/v1/",
          signingKeyPem: privatePem,
          keysFilePath: keysPath,
          s3: mock.s3,
          fetchFn: mock.fetchFn,
          log: () => {},
        }),
      ).rejects.toThrow(/Duplicate add-on id "dev\.addme\.goodreads"/);
    } finally {
      rmSync(tmp, { recursive: true, force: true });
    }
  });
});

import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import express from "express";
import { once } from "node:events";
import { mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { describe, it } from "node:test";
import {
  contentTypeForStatic,
  deleteStaticFile,
  listStaticFiles,
  normalizeStaticRelative,
  resolveStaticFile,
  staticContentDisposition,
  staticDir,
  validFileGrant,
  issueFileLink,
  downloadHandler,
  releaseGrant,
  validReleaseGrant,
  staticDownloadUrl,
  staticFilesPrompt,
} from "../src/static-files.js";

describe("static files", () => {
  it("keeps the directory beside books under the workspace", () => {
    const previous = process.env.WENXIANG_STATIC_DIR;
    delete process.env.WENXIANG_STATIC_DIR;
    try {
      assert.equal(staticDir("C:\\问象"), path.join("C:\\问象", "static"));
    } finally {
      if (previous === undefined) delete process.env.WENXIANG_STATIC_DIR;
      else process.env.WENXIANG_STATIC_DIR = previous;
    }
  });

  it("rejects traversal and hidden segments", () => {
    const root = path.join(os.tmpdir(), "wenxiang-static-root");
    assert.throws(() => resolveStaticFile(root, "../secret"), /路径无效/);
    assert.throws(() => resolveStaticFile(root, "pkg/%2e%2e/secret"), /路径无效/);
    assert.throws(() => resolveStaticFile(root, ".env"), /路径无效/);
    assert.throws(() => normalizeStaticRelative("a/../../b"), /路径无效/);
    const ok = resolveStaticFile(root, "demo/app release.apk");
    assert.equal(ok.relative, "demo/app release.apk");
    assert.equal(ok.abs, path.resolve(root, "demo", "app release.apk"));
  });

  it("binds a signature to one file for ten minutes without disclosing the key", () => {
    const now = 1800000000000;
    const relative = "demo/问象 (100%).pdf";
    const key = "library-secret";
    const url = new URL(staticDownloadUrl("https://example.test/", relative, key,
      { size: 10, mtimeMs: 1, ctimeMs: 1 }, now));
    assert.equal(decodeURIComponent(url.pathname), "/files/" + relative);
    assert.ok(!url.href.includes(key));
    const q = Object.fromEntries(url.searchParams);
    const end = now + 600000;
    assert.equal(Number(q.expires) * 1000, end);
    // A retired seven-day signature must stay invalid even during its last ten minutes.
    const oldGrant = createHmac("sha256", key)
      .update(JSON.stringify(["static-file-v1", relative, q.expires, q.rev])).digest("hex");
    assert.ok(!validFileGrant(relative, { ...q, grant: oldGrant }, key, end - 1));
    assert.ok(validFileGrant(relative, q, key, end - 1));
    assert.ok(!validFileGrant(relative, q, key, end));
    assert.ok(!validFileGrant(relative, q, key, now - 1000));
    assert.ok(!validFileGrant(relative, q, "other", now));
    assert.ok(!validFileGrant(relative + ".zip", q, key, now));
    assert.ok(!validFileGrant(relative, { ...q, expires: String(+q.expires - 1) }, key, now));
    assert.ok(!validFileGrant(relative, { ...q, rev: "0".repeat(32) }, key, now));
  });

  it("serves only a signed version, supports range requests and rejects directory links", async () => {
    const root = await mkdtemp(path.join(os.tmpdir(), "wx-share-"));
    const previous = process.env.WENXIANG_STATIC_DIR;
    const dir = path.join(root, "assets");
    process.env.WENXIANG_STATIC_DIR = dir;
    const config = { workspaceRoot: root, downloadSigningKey: "key", staticToken: "legacy", apiKey: "api" };
    const app = express();
    app.get(/^\/files\/.+$/, downloadHandler(config));
    const server = app.listen(0, "127.0.0.1");
    try {
      await once(server, "listening");
      config.publicUrl = "http://127.0.0.1:" + server.address().port;
      await mkdir(path.join(dir, "a"), { recursive: true });
      const name = "a/行情 (100%) #1.pdf";
      await writeFile(path.join(dir, name), "abcdef");
      await writeFile(path.join(dir, "a/b.txt"), "other");
      const url = await issueFileLink(config, name);
      const r = await fetch(url);
      assert.equal(r.status, 200);
      assert.equal(await r.text(), "abcdef");
      assert.match(r.headers.get("cache-control"), /no-store/);
      assert.equal((await fetch(url, { method: "HEAD" })).status, 200);
      const range = await fetch(url, { headers: { Range: "bytes=1-2" } });
      assert.equal(range.status, 206);
      assert.equal(await range.text(), "bc");
      for (const path of ["a/b.txt", "a", ".env", "a%2F..%2Fb.txt"]) {
        const target = new URL(url);
        target.pathname = "/files/" + path;
        assert.equal((await fetch(target)).status, 403);
      }
      assert.equal((await fetch(url + "&grant=fake")).status, 403);
      assert.equal((await fetch(url.split("?")[0] + "?token=legacy",
        { headers: { "X-Wenxiang-Key": "api" } })).status, 403);
      await writeFile(path.join(dir, name), "replacement");
      assert.equal((await fetch(url)).status, 410);
      await assert.rejects(issueFileLink(config, "a"));
      await symlink(root, path.join(dir, "other"), "junction");
      await assert.rejects(issueFileLink(config, "other/assets/a/b.txt"));
    } finally {
      server.close();
      if (previous === undefined) delete process.env.WENXIANG_STATIC_DIR;
      else process.env.WENXIANG_STATIC_DIR = previous;
      await rm(root, { recursive: true, force: true });
    }
  });

  it("marks apk as a download and images as inline", () => {
    assert.equal(contentTypeForStatic("app.apk"), "application/vnd.android.package-archive");
    assert.match(staticContentDisposition("问象.apk", "问象.apk"), /^attachment;/);
    assert.match(staticContentDisposition("shot.png", "shot.png"), /^inline;/);
    assert.equal(contentTypeForStatic("page.html"), "text/html; charset=utf-8");
    assert.match(staticContentDisposition("page.html", "page.html"), /^inline;/);
  });

  it("lists nested files and skips hidden ones", async () => {
    const workspace = await mkdtemp(path.join(os.tmpdir(), "wenxiang-static-"));
    const previous = process.env.WENXIANG_STATIC_DIR;
    const dir = path.join(workspace, "drop");
    process.env.WENXIANG_STATIC_DIR = dir;
    try {
      await mkdir(path.join(dir, "demo"), { recursive: true });
      await writeFile(path.join(dir, "demo", "app.apk"), "apk");
      await writeFile(path.join(dir, ".secret"), "nope");
      const listed = await listStaticFiles(workspace, {
        publicUrl: "https://example.ngrok.dev",
        downloadSigningKey: "tok",
      });
      assert.equal(listed.files.length, 1);
      assert.equal(listed.files[0].path, "demo/app.apk");
      assert.equal(listed.files[0].size, 3);
      assert.match(listed.files[0].downloadUrl, /\/files\/demo\/app\.apk\?expires=\d+&rev=\w+&grant=\w+$/);
    } finally {
      if (previous === undefined) delete process.env.WENXIANG_STATIC_DIR;
      else process.env.WENXIANG_STATIC_DIR = previous;
    }
  });

  it("deletes a file and rejects traversal", async () => {
    const workspace = await mkdtemp(path.join(os.tmpdir(), "wenxiang-static-del-"));
    const previous = process.env.WENXIANG_STATIC_DIR;
    const dir = path.join(workspace, "drop");
    process.env.WENXIANG_STATIC_DIR = dir;
    try {
      await mkdir(path.join(dir, "demo"), { recursive: true });
      const target = path.join(dir, "demo", "app.apk");
      await writeFile(target, "apk");
      const out = await deleteStaticFile(workspace, "demo/app.apk");
      assert.equal(out.path, "demo/app.apk");
      assert.equal(out.ok, true);
      await assert.rejects(() => deleteStaticFile(workspace, "demo/app.apk"), /文件不存在/);
      await assert.rejects(() => deleteStaticFile(workspace, "../secret"), /路径无效/);
    } finally {
      if (previous === undefined) delete process.env.WENXIANG_STATIC_DIR;
      else process.env.WENXIANG_STATIC_DIR = previous;
    }
  });

  it("gives the agent a directory and a signer path without credentials", () => {
    const previous = process.env.WENXIANG_STATIC_DIR;
    delete process.env.WENXIANG_STATIC_DIR;
    try {
      const prompt = staticFilesPrompt({
        workspaceRoot: path.join(os.tmpdir(), "问象"),
        publicUrl: "https://example.ngrok.dev/",
        staticToken: "abc",
      });
      assert.match(prompt.dir, /static$/);
      assert.match(prompt.signer, /share-file\.mjs$/);
      assert.ok(!JSON.stringify(prompt).includes("token=abc"));
    } finally {
      if (previous === undefined) delete process.env.WENXIANG_STATIC_DIR;
      else process.env.WENXIANG_STATIC_DIR = previous;
    }
  });
});

it("limits bootstrap grants to one unexpired installation package", () => {
  const now = 1800000000000;
  const name = "问象-v0.1.0-234.apk";
  const expires = "1800000060";
  const query = { expires, grant: releaseGrant(name, expires, "fixture") };
  const valid = (file, when = now) => validReleaseGrant(encodeURIComponent(file), query, "fixture", when);
  assert.ok(valid(name));
  assert.ok(!valid(name, now + 60000));
  assert.ok(!valid("../" + name));
  assert.ok(!valid(name.replace("234", "235")));
  assert.ok(!valid("notes.txt"));
});

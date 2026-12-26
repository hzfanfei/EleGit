import { createHash, createHmac, timingSafeEqual } from "node:crypto";
import { fileURLToPath } from "node:url";
import { lstat, mkdir, readdir, realpath, stat, unlink } from "node:fs/promises";
import path from "node:path";

const SKIP_DIR = new Set(["node_modules"]);
const MAX_FILES = 200;
export const temporaryArtifactsFolder = "temporary-artifacts";

const CONTENT_TYPES = {
  ".apk": "application/vnd.android.package-archive",
  ".aab": "application/octet-stream",
  ".png": "image/png",
  ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg",
  ".gif": "image/gif",
  ".webp": "image/webp",
  ".svg": "image/svg+xml",
  ".pdf": "application/pdf",
  ".zip": "application/zip",
  ".txt": "text/plain; charset=utf-8",
  ".html": "text/html; charset=utf-8",
  ".htm": "text/html; charset=utf-8",
  ".md": "text/markdown; charset=utf-8",
  ".json": "application/json",
  ".mp4": "video/mp4",
  ".mp3": "audio/mpeg",
  ".wav": "audio/wav",
};

const INLINE_EXT = new Set([
  ".png",
  ".jpg",
  ".jpeg",
  ".gif",
  ".webp",
  ".svg",
  ".html",
  ".htm",
  ".txt",
  ".md",
  ".pdf",
  ".mp4",
  ".mp3",
  ".wav",
]);

export function staticDir(workspaceRoot) {
  const custom = String(process.env.WENXIANG_STATIC_DIR || "").trim();
  if (custom) return path.resolve(custom);
  return path.join(workspaceRoot, "static");
}

export async function ensureStaticDir(workspaceRoot) {
  const dir = staticDir(workspaceRoot);
  await mkdir(dir, { recursive: true });
  return dir;
}

// Browser installs cannot use device TLS yet. Never put the library-wide
// token in a bootstrap link. Each grant is scoped to one release and expiry.
export function releaseGrant(filename, expires, secret) {
  return createHmac("sha256", secret).update(`apk\n${filename}\n${expires}`).digest("hex");
}

export function validReleaseGrant(rawPath, query, secret, now = Date.now()) {
  if (!secret || !/^[a-f0-9]{64}$/.test(String(query.grant)) ||
      typeof query.grant !== "string" || !/^\d{10}$/.test(query.expires)) return false;
  let filename;
  try { filename = decodeURIComponent(rawPath); } catch { return false; }
  if (!/^问象-v\d+\.\d+\.\d+-\d+\.apk$/.test(filename)) return false;
  const ttl = Number(query.expires) * 1000 - now;
  if (!(ttl > 0 && ttl <= 7 * 86400000)) return false;
  return timingSafeEqual(Buffer.from(query.grant), Buffer.from(releaseGrant(filename, query.expires, secret)));
}

export function contentTypeForStatic(filePath) {
  const ext = path.extname(String(filePath || "")).toLowerCase();
  return CONTENT_TYPES[ext] || "application/octet-stream";
}

export function staticContentDisposition(name, filePath) {
  const ext = path.extname(String(filePath || name || "")).toLowerCase();
  const kind = INLINE_EXT.has(ext) ? "inline" : "attachment";
  const base = path.basename(String(name || "download"));
  const ascii = base.replace(/[^\x20-\x7E]/g, "_").replace(/["\\]/g, "_");
  const star = encodeURIComponent(base);
  return `${kind}; filename="${ascii}"; filename*=UTF-8''${star}`;
}

const FILE_LINK_TTL_SECONDS = 10 * 60;

function revision(info) {
  const metadata = [info.dev, info.ino, info.size, info.mtimeMs, info.ctimeMs];
  return createHash("sha256").update(JSON.stringify(metadata)).digest("hex").slice(0, 32);
}

function fileGrant(relative, expires, rev, key) {
  return createHmac("sha256", key)
    .update(JSON.stringify(["static-file-v2", relative, expires, rev])).digest("hex");
}

export function staticDownloadUrl(publicUrl, rel, key, info, now = Date.now()) {
  if (!publicUrl || !key) return "";
  const encoded = rel.split("/").map(segment =>
    encodeURIComponent(segment).replace(/\(/g, "%28").replace(/\)/g, "%29")).join("/");
  if (normalizeStaticRelative(encoded) !== rel) throw invalidPath(rel);
  const expires = String(Math.floor(now / 1000) + FILE_LINK_TTL_SECONDS);
  const rev = revision(info);
  const grant = fileGrant(rel, expires, rev, key);
  return `${publicUrl.replace(/\/+$/, "")}/files/${encoded}?expires=${expires}&rev=${rev}&grant=${grant}`;
}

export function validFileGrant(relative, query, key, now = Date.now()) {
  const { expires, rev, grant } = query;
  if (!key || Object.keys(query).length !== 3 ||
      typeof expires !== "string" || !/^\d{10}$/.test(expires) ||
      typeof rev !== "string" || !/^[a-f0-9]{32}$/.test(rev) ||
      typeof grant !== "string" || !/^[a-f0-9]{64}$/.test(grant)) return false;
  const remaining = Number(expires) * 1000 - now;
  return remaining > 0 && remaining <= FILE_LINK_TTL_SECONDS * 1000 &&
    timingSafeEqual(Buffer.from(grant, "hex"), Buffer.from(fileGrant(relative, expires, rev, key), "hex"));
}

export function staticFilesPrompt(config = {}) {
  return {
    dir: staticDir(config.workspaceRoot),
    signer: fileURLToPath(new URL("../../scripts/share-file.mjs", import.meta.url)),
  };
}

async function checkedFile(root, relative) {
  const base = await realpath(root);
  let abs = base;
  for (const segment of relative.split("/")) {
    abs = path.join(abs, segment);
    if ((await lstat(abs)).isSymbolicLink()) throw invalidPath(relative);
  }
  const actual = await realpath(abs);
  const fromBase = path.relative(base, actual);
  if (fromBase.startsWith(".." + path.sep) || path.isAbsolute(fromBase)) throw invalidPath(relative);
  const info = await stat(actual);
  if (!info.isFile() || info.nlink > 1) throw invalidPath(relative);
  return { abs: actual, info };
}

export async function issueFileLink(config, relative) {
  const root = staticDir(config.workspaceRoot);
  if (normalizeStaticRelative(encodeURIComponent(relative)) !== relative) throw invalidPath(relative);
  const { info } = await checkedFile(root, relative);
  return staticDownloadUrl(config.publicUrl, relative, config.downloadSigningKey, info);
}

// Mount this handler on a separate public router with no business endpoints.
// A header can authorize a file only on the inner, certificate-pinned server.
export function downloadHandler(config, { inner = false } = {}) {
  return async (req, res) => {
    res.set("Cache-Control", "private, no-store");
    res.set("Referrer-Policy", "no-referrer");
    res.set("X-Content-Type-Options", "nosniff");
    try {
      const raw = req.path.slice("/files/".length);
      const relative = normalizeStaticRelative(raw);
      if (relative !== decodeURIComponent(raw)) return res.sendStatus(403);
      const query = req.query;
      const signed = validFileGrant(relative, query, config.downloadSigningKey);
      const release = Object.keys(query).length === 2 && validReleaseGrant(raw, query, config.staticToken);
      const authenticated = inner && config.apiKey && req.get("X-Wenxiang-Key") === config.apiKey;
      if (!signed && !release && !authenticated) return res.sendStatus(403);
      const { abs, info } = await checkedFile(staticDir(config.workspaceRoot), relative);
      if (signed && query.rev !== revision(info)) return res.sendStatus(410);
      res.set("Content-Type", contentTypeForStatic(relative));
      res.set("Content-Disposition", staticContentDisposition(relative, relative));
      if (relative.startsWith(temporaryArtifactsFolder + "/")) {
        res.set("Content-Security-Policy", "sandbox; default-src 'none'; img-src data:; style-src 'unsafe-inline'");
      } else if (/\.(html?|svg)$/i.test(relative)) {
        res.set("Content-Security-Policy", "sandbox allow-scripts; default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:");
      }
      res.sendFile(abs, { cacheControl: false, lastModified: false, acceptRanges: true }, err => {
        if (!err) return;
        if (res.headersSent) res.destroy();
        else res.sendStatus(err.status === 416 ? 416 : 404);
      });
    } catch (err) {
      if (!res.headersSent) res.sendStatus(err.code === "ENOENT" ? 404 : 403);
    }
  };
}

function invalidPath(detail) {
  const err = new Error("路径无效");
  err.status = 400;
  err.code = "static_path";
  err.detail = detail;
  return err;
}

export function normalizeStaticRelative(rel) {
  let text = String(rel || "").trim();
  try {
    text = decodeURIComponent(text);
  } catch {
    throw invalidPath(rel);
  }
  text = text.replace(/\\/g, "/").replace(/^\/+/, "");
  const parts = text.split("/");
  if (
    !text || /[\x00-\x1f\x7f]/.test(text) ||
    parts.some((seg) => !seg || seg === "." || seg === ".." || seg.includes(":") || seg.startsWith(".") || /[. ]$/.test(seg) || SKIP_DIR.has(seg.toLowerCase()))
  ) {
    throw invalidPath(rel);
  }
  return parts.join("/");
}

export function resolveStaticFile(root, rel) {
  const relative = normalizeStaticRelative(rel);
  const base = path.resolve(root);
  const abs = path.resolve(base, relative);
  if (abs !== base && !abs.startsWith(base + path.sep)) {
    throw invalidPath(rel);
  }
  return { relative, abs };
}

export async function listStaticFiles(workspaceRoot, { publicUrl, downloadSigningKey } = {}) {
  const root = staticDir(workspaceRoot);
  const files = [];

  async function walk(rel) {
    const abs = rel ? path.join(root, rel) : root;
    let entries;
    try {
      entries = await readdir(abs, { withFileTypes: true });
    } catch {
      return;
    }
    for (const entry of entries) {
      if (entry.name.startsWith(".") || entry.name.includes(":")) continue;
      const next = rel ? `${rel}/${entry.name}` : entry.name;
      if (entry.isDirectory()) {
        if (SKIP_DIR.has(entry.name)) continue;
        await walk(next);
        continue;
      }
      if (!entry.isFile()) continue;
      const full = path.join(root, next);
      let info;
      try {
        info = await stat(full);
        if (info.nlink > 1 || normalizeStaticRelative(encodeURIComponent(next)) !== next) continue;
      } catch {
        continue;
      }
      const posix = next.replace(/\\/g, "/");
      files.push({
        path: posix,
        name: entry.name,
        size: info.size,
        mtime: info.mtime.toISOString(),
        contentType: contentTypeForStatic(posix),
        downloadUrl: staticDownloadUrl(publicUrl, posix, downloadSigningKey, info),
      });
    }
  }

  await walk("");
  files.sort((a, b) => String(b.mtime || "").localeCompare(String(a.mtime || "")));
  return { dir: root, files: files.slice(0, MAX_FILES) };
}

export async function deleteStaticFile(workspaceRoot, rel) {
  const root = staticDir(workspaceRoot);
  const { relative, abs } = resolveStaticFile(root, rel);
  let info;
  try {
    info = await stat(abs);
  } catch (err) {
    if (err?.code === "ENOENT") {
      const missing = new Error("文件不存在");
      missing.status = 404;
      missing.code = "static_missing";
      throw missing;
    }
    throw err;
  }
  if (!info.isFile()) {
    const err = new Error("只能删除文件");
    err.status = 400;
    err.code = "static_not_file";
    throw err;
  }
  await unlink(abs);
  return { ok: true, path: relative };
}

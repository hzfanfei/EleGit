import { createHmac, timingSafeEqual } from "node:crypto";
import { createReadStream } from "node:fs";
import { mkdir, readdir, stat, unlink } from "node:fs/promises";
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

export function staticDownloadAuthorized({ token, headerKey, staticToken, apiKey } = {}) {
  const provided = String(token || "");
  const header = String(headerKey || "");
  if (staticToken && provided && provided === String(staticToken)) return true;
  if (apiKey && header && header === String(apiKey)) return true;
  return false;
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

export function staticDownloadUrl(publicUrl, rel, token) {
  const base = String(publicUrl || "").replace(/\/+$/, "");
  const encoded = String(rel || "")
    .split("/")
    .filter(Boolean)
    .map((seg) => encodeURIComponent(seg).replace(/\(/g, "%28").replace(/\)/g, "%29"))
    .join("/");
  const url = `${base}/files/${encoded}`;
  const value = String(token || "").trim();
  if (!value) return url;
  return `${url}?token=${encodeURIComponent(value)}`;
}

export function staticFilesPrompt(config = {}) {
  const dir = staticDir(config.workspaceRoot);
  const token = String(config.staticToken || "").trim();
  const publicUrl = String(config.publicUrl || "").replace(/\/+$/, "");
  return {
    dir,
    linkTemplate:
      publicUrl && token ? `${publicUrl}/files/<path>?token=${token}` : "",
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
    !text ||
    parts.some((seg) => !seg || seg === "." || seg === ".." || seg.includes(":") || seg.startsWith("."))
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

export async function listStaticFiles(workspaceRoot, { publicUrl, token } = {}) {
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
        downloadUrl: staticDownloadUrl(publicUrl, posix, token),
      });
    }
  }

  await walk("");
  files.sort((a, b) => String(b.mtime || "").localeCompare(String(a.mtime || "")));
  return { dir: root, files: files.slice(0, MAX_FILES) };
}

export function openStaticFileStream(abs) {
  return createReadStream(abs);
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

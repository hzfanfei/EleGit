// Builds the release APK, bumps the pubspec build number, and copies the
// result into the local static directory used for phone downloads.
//
// Usage:
//   node scripts/build-android.mjs
//   WENXIANG_STATIC_DIR=/path/to/static node scripts/build-android.mjs
//
// Compiles in the app connection settings from repo-root .env by default.
// and builds arm64 only. Each successful run increments the +build in
// app/pubspec.yaml. A failed run puts that number back.
//
// Output naming: 问象-v<versionName>-<buildNumber>.apk
//   e.g. 问象-v0.1.0-2.apk

import {
  readFileSync, writeFileSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, rmSync,
} from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), "..");
const pubspecFile = path.join(root, "app", "pubspec.yaml");

export function parseVersion(text) {
  const m = String(text).match(/^version:\s*([^\s#]+)/m);
  if (!m) throw new Error("pubspec.yaml 找不到 version 字段");
  const raw = m[1].trim();
  const plus = raw.indexOf("+");
  const name = plus < 0 ? raw : raw.slice(0, plus);
  const build = plus < 0 ? "" : raw.slice(plus + 1);
  if (!name) throw new Error("pubspec.yaml version 字段为空");
  return { name, build };
}

export function nextBuildNumber(build) {
  const n = Number.parseInt(String(build || "0"), 10);
  if (!Number.isInteger(n) || n < 0) {
    throw new Error(`pubspec.yaml build 号无法递增：${build}`);
  }
  return String(n + 1);
}

export function replaceVersionLine(text, name, build) {
  const next = String(text).replace(/^version:\s*[^\s#]+/m, `version: ${name}+${build}`);
  if (next === text) throw new Error("pubspec.yaml 未能写回 version");
  return next;
}

function main() {
  const envFile = process.env.WENXIANG_ANDROID_ENV_FILE || path.join(root, ".env");
  if (!existsSync(envFile)) {
    throw new Error(`找不到 ${envFile}。请提供原服务的 WENXIANG_PUBLIC_URL 和 WENXIANG_API_KEY。`);
  }
  const envText = readFileSync(envFile, "utf8");
  function envValue(key) {
    const line = envText.split(/\r?\n/).find((item) => item.startsWith(`${key}=`));
    if (!line) return "";
    return line.slice(key.length + 1).trim().replace(/^['"]|['"]$/g, "");
  }
  const defines = {};
  for (const key of [
    "WENXIANG_PUBLIC_URL", "WENXIANG_API_KEY",
    "WENXIANG_SECONDARY_PUBLIC_URL", "WENXIANG_SECONDARY_API_KEY",
    "WENXIANG_APP_LABEL", "WENXIANG_BACKUP",
  ]) {
    const value = envValue(key);
    if (value) defines[key] = value;
  }
  if (!defines.WENXIANG_PUBLIC_URL || !defines.WENXIANG_API_KEY) {
    throw new Error("打包配置需要填写 WENXIANG_PUBLIC_URL 和 WENXIANG_API_KEY");
  }

  const original = readFileSync(pubspecFile, "utf8");
  const { name, build } = parseVersion(original);
  const previous = build || "0";
  const next = nextBuildNumber(previous);
  const appDir = path.join(root, "app");
  const defaultStaticDir = path.join(process.env.USERPROFILE || process.env.HOME || "", "wenxiang", "static");
  const staticDir = process.env.WENXIANG_STATIC_DIR || defaultStaticDir;
  const dest = path.join(staticDir, `问象-v${name}-${next}.apk`);
  const apkSrc = path.join(appDir, "build", "app", "outputs", "flutter-apk", "app-release.apk");

  const windows = process.platform === "win32";
  const flutter = windows ? path.join("C:", "flutter", "bin", "flutter.bat") : "flutter";
  const definesDir = mkdtempSync(path.join(appDir, ".env.android-"));
  const definesFile = path.join(definesDir, "defines.json");
  const flutterArgs = [
    "build",
    "apk",
    "--release",
    "--target-platform",
    "android-arm64",
    "--build-name",
    name,
    "--build-number",
    next,
    `--dart-define-from-file=${path.relative(appDir, definesFile)}`,
  ];
  try {
    writeFileSync(definesFile, JSON.stringify(defines), { mode: 0o600 });
    writeFileSync(pubspecFile, replaceVersionLine(original, name, next));
    console.log(`[build-android] build ${previous} → ${next}`);
    console.log(`[build-android] 执行：${flutter} ${flutterArgs.join(" ")}`);
    const built = spawnSync(flutter, flutterArgs, {
      cwd: appDir,
      stdio: "inherit",
      shell: windows,
    });
    if (built.error) throw built.error;
    if (built.status !== 0) {
      throw new Error(`flutter build apk 失败 (exit ${built.status ?? built.signal})`);
    }
    if (!existsSync(apkSrc)) throw new Error(`找不到产物：${apkSrc}`);
    mkdirSync(staticDir, { recursive: true });
    copyFileSync(apkSrc, dest);
    console.log(`[build-android] OK → ${dest}`);
  } catch (err) {
    writeFileSync(pubspecFile, original);
    throw err;
  } finally {
    rmSync(definesDir, { recursive: true, force: true });
  }
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  try {
    main();
  } catch (err) {
    console.error(`[build-android] ${err.message}`);
    process.exitCode = 1;
  }
}

import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, renameSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const revision = execFileSync("git", ["rev-parse", "--short=12", "HEAD"], {
  cwd: root,
  encoding: "utf8",
}).trim();
const outputDir = path.resolve(process.env.WENXIANG_STATIC_DIR || path.join(root, "dist"));
const filename = `wenxiang-companion-${process.platform}-${process.arch}-${revision}.tar.gz`;
const archive = path.join(outputDir, filename);
const temporaryArchive = path.join(outputDir, `.${filename}.${process.pid}.tmp`);
const staging = mkdtempSync(path.join(os.tmpdir(), "wenxiang-companion-"));

try {
  const bundle = path.join(staging, "bundle");
  const sourceTar = path.join(staging, "source.tar");
  mkdirSync(bundle);
  execFileSync("git", [
    "archive", "--format=tar", "-o", sourceTar, revision,
    "server/src", "server/scripts", "server/package.json", "server/package-lock.json",
    "tools/local-voice", "scripts/restart-companion.mjs",
    "scripts/prepare-macos-companion-agents.mjs", ".env.example", "配置说明.md", "第二台电脑部署教程.md",
  ], { cwd: root, stdio: "inherit" });
  execFileSync("tar", ["-xf", sourceTar, "-C", bundle], { stdio: "inherit" });
  execFileSync(process.platform === "win32" ? "npm.cmd" : "npm", ["ci", "--omit=dev", "--no-audit", "--no-fund"], {
    cwd: path.join(bundle, "server"),
    env: { ...process.env, PUPPETEER_SKIP_DOWNLOAD: "true" },
    shell: process.platform === "win32",
    stdio: "inherit",
  });
  mkdirSync(outputDir, { recursive: true });
  execFileSync("tar", ["-czf", temporaryArchive, "-C", bundle, "."], {
    env: { ...process.env, COPYFILE_DISABLE: "1" },
    stdio: "inherit",
  });
  renameSync(temporaryArchive, archive);
  console.log(archive);
} finally {
  rmSync(staging, { recursive: true, force: true });
  rmSync(temporaryArchive, { force: true });
}

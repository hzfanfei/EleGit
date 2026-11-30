import { spawn } from "node:child_process";
import { existsSync, lstatSync } from "node:fs";
import { envWithToolchainOnPath, resolveGitExecutable } from "./which.js";
import { mkdir, readdir, readFile, rm, stat } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const SKIP_DIR = new Set([
  ".git",
  "node_modules",
  ".dart_tool",
  "build",
  "dist",
  ".idea",
  ".venv",
  "__pycache__",
]);

export const GITHUB_GIT_FORBIDDEN_ZH =
  "无法访问该仓库：GitHub 返回 403。常见原因：仓库为私有且当前登录无权克隆、OAuth 未授予 repo 权限，或组织启用了 SSO 但尚未授权问象。请在 GitHub 授权中勾选 repo，并完成组织 SSO 授权后重试。";

export const GIT_NOT_INSTALLED_ZH =
  "本机未找到 Git。请安装 Git for Windows，或设置环境变量 WENXIANG_GIT 指向 git.exe，然后重启问象服务。";

export function gitAuthConfigArgs(token) {
  const value = String(token || "");
  if (!value) return [];
  const basic = Buffer.from(`x-access-token:${value}`, "utf8").toString("base64");
  return ["-c", `http.extraHeader=Authorization: Basic ${basic}`];
}

function zhGitError(message, text, extra = {}) {
  const err = new Error(message);
  err.detail = text;
  Object.assign(err, extra);
  return err;
}

export function gitFailure(output, code = 1) {
  const text = String(output || "").trim();
  if (isGithubGitPermissionDenied(text)) {
    return zhGitError(GITHUB_GIT_FORBIDDEN_ZH, text, {
      status: 403,
      code: "github_git_forbidden",
    });
  }
  if (/already exists and is not an empty directory/i.test(text)) {
    return zhGitError("本机目录不完整。请重试。", text, { code: "checkout_dirty" });
  }
  if (/repository .* not found|remote: repository not found/i.test(text)) {
    return zhGitError("找不到这个仓库。", text, { status: 404, code: "repo_not_found" });
  }
  if (/could not resolve host|name or service not known|failed to connect|network is unreachable/i.test(text)) {
    return zhGitError("连不上 GitHub。", text, { code: "git_network" });
  }
  if (/timed out/i.test(text)) {
    return zhGitError("克隆超时。请重试。", text, { code: "git_timeout" });
  }
  if (text === "cancelled" || /operation cancelled|signal: cancelled/i.test(text)) {
    return zhGitError("已取消", text, { code: "cancelled" });
  }
  return zhGitError("克隆失败。请重试。", text || `git exited ${code}`, { code: "git_failed" });
}

function isGithubGitPermissionDenied(text) {
  if (/\b403\b/.test(text)) return true;
  if (/Authentication failed/i.test(text)) return true;
  if (/could not read Username|could not read Password|terminal prompts disabled/i.test(text)) {
    return true;
  }
  if (/Invalid username or token|Write access to repository not granted/i.test(text)) return true;
  if (/SAML|SSO enforcement/i.test(text)) return true;
  return false;
}

export function defaultWorkspaceRoot() {
  return process.env.WENXIANG_WORKSPACE || path.join(os.homedir(), "wenxiang");
}

/** Same root the running companion uses: env, then ~/.wenxiang/config.json, then ~/wenxiang. */
export async function configuredWorkspaceRoot() {
  const fromEnv = String(process.env.WENXIANG_WORKSPACE || "").trim();
  if (fromEnv) return fromEnv;
  const home = process.env.WENXIANG_HOME || path.join(os.homedir(), ".wenxiang");
  try {
    const raw = await readFile(path.join(home, "config.json"), "utf8");
    const root = String(JSON.parse(raw).workspaceRoot || "").trim();
    if (root) return root;
  } catch {
    // Missing or unreadable config falls through to the default directory.
  }
  return defaultWorkspaceRoot();
}

export function safeSegment(name, label) {
  const text = String(name || "");
  if (!/^[A-Za-z0-9._-]+$/.test(text) || text === "." || text === "..") {
    const err = new Error(`Invalid ${label}`);
    err.status = 400;
    throw err;
  }
  return text;
}

const LOCAL_PROJECT_OWNER = "_local";
const LOCAL_REPO_SKIP = new Set(["books", ".book-cache", "static"]);

export function localProjectsRoot() {
  return String(process.env.WENXIANG_LOCAL_PROJECTS_DIR || "").trim();
}

function projectExclusions() {
  return new Set(String(process.env.WENXIANG_LOCAL_PROJECTS_EXCLUDE || "")
    .split(",").map((name) => name.trim()).filter(Boolean));
}

function canListProject(name, excluded) {
  return name.length > 0 && name.trim() === name && !name.startsWith(".") &&
    !/[\/\\?#%:\x00-\x1f\x7f]/.test(name) &&
    !SKIP_DIR.has(name) && !LOCAL_REPO_SKIP.has(name) && !excluded.has(name);
}

function localProjectPath(owner, repo) {
  const root = localProjectsRoot();
  if (!root || owner !== LOCAL_PROJECT_OWNER) return null;
  const name = String(repo || "");
  if (!canListProject(name, projectExclusions())) throw missingLocalProject();
  return path.resolve(root, name);
}

function missingLocalProject() {
  return zhGitError("找不到这个本机项目。", "", { status: 404, code: "repo_not_found" });
}

function localProjectExists(dest) {
  return canListProject(path.basename(dest), projectExclusions()) &&
    lstatSync(dest, { throwIfNoEntry: false })?.isDirectory() === true;
}

function isLocalProjectLocation(dest) {
  const root = localProjectsRoot();
  return Boolean(root) && path.dirname(dest) === path.resolve(root);
}

function isGithubRemote(url) {
  return /github\.com[:/]/i.test(String(url || ""));
}

/** GitHub HTTPS remotes become git@github.com:owner/repo.git. Other URLs stay put. */
export function toGithubSshRemote(url) {
  const text = String(url || "").trim();
  const sshUrl = text.match(/^ssh:\/\/git@github\.com\/([^/]+)\/([^/#?]+?)(?:\.git)?\/?$/i);
  if (sshUrl) return `git@github.com:${sshUrl[1]}/${sshUrl[2].replace(/\.git$/i, "")}.git`;
  const scp = text.match(/^git@github\.com:([^/]+)\/([^/#?]+?)(?:\.git)?$/i);
  if (scp) return `git@github.com:${scp[1]}/${scp[2].replace(/\.git$/i, "")}.git`;
  const https = text.match(
    /^https?:\/\/(?:[^@/]+@)?github\.com\/([^/]+)\/([^/#?]+?)(?:\.git)?\/?$/i,
  );
  if (https) return `git@github.com:${https[1]}/${https[2].replace(/\.git$/i, "")}.git`;
  return text;
}

async function preferGithubSshOrigin(dest, signal) {
  const origin = await readOriginUrl(dest, signal);
  if (!origin || !isGithubRemote(origin)) return origin;
  const ssh = toGithubSshRemote(origin);
  if (ssh === origin) return origin;
  await runGit(["remote", "set-url", "origin", ssh], { cwd: dest, signal });
  return ssh;
}

async function readOriginUrl(dest, signal) {
  try {
    return (await runGit(["remote", "get-url", "origin"], { cwd: dest, signal })).trim();
  } catch {
    return "";
  }
}

export function checkoutPath(workspaceRoot, owner, repo) {
  return localProjectPath(owner, repo) ?? path.join(
    workspaceRoot,
    safeSegment(owner, "owner"),
    safeSegment(repo, "repo"),
  );
}

export function isCheckoutPresent(workspaceRoot, owner, repo) {
  const project = localProjectPath(owner, repo);
  if (project) return localProjectExists(project);
  const dest = checkoutPath(workspaceRoot, owner, repo);
  return existsSync(path.join(dest, ".git"));
}

export async function listLocalRepos(workspaceRoot, q = "") {
  const needle = String(q || "")
    .trim()
    .toLowerCase();
  const projectsRoot = localProjectsRoot();
  if (projectsRoot) {
    const excluded = projectExclusions();
    const entries = await readdir(projectsRoot, { withFileTypes: true });
    const projects = await Promise.all(entries
      .filter((entry) => entry.isDirectory() && canListProject(entry.name, excluded))
      .filter((entry) => `${LOCAL_PROJECT_OWNER}/${entry.name}`.toLowerCase().includes(needle))
      .map(async ({ name }) => {
        const stats = await stat(path.join(projectsRoot, name)).catch(() => null);
        return {
          owner: LOCAL_PROJECT_OWNER,
          name,
          fullName: `${LOCAL_PROJECT_OWNER}/${name}`,
          description: "本机项目",
          private: false,
          language: "",
          pushedAt: stats?.mtime.toISOString() || "",
          local: true,
        };
      }));
    return projects.sort((a, b) => b.pushedAt.localeCompare(a.pushedAt) ||
      a.name.localeCompare(b.name));
  }
  const out = [];
  let owners;
  try {
    owners = await readdir(workspaceRoot, { withFileTypes: true });
  } catch {
    return [];
  }
  for (const ownerDir of owners) {
    if (!ownerDir.isDirectory()) continue;
    const ownerName = ownerDir.name;
    if (ownerName.startsWith(".") || LOCAL_REPO_SKIP.has(ownerName)) continue;
    const ownerPath = path.join(workspaceRoot, ownerName);
    let repoDirs;
    try {
      repoDirs = await readdir(ownerPath, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const repoDir of repoDirs) {
      if (!repoDir.isDirectory() || repoDir.name.startsWith(".")) continue;
      const dest = path.join(ownerPath, repoDir.name);
      if (!existsSync(path.join(dest, ".git"))) continue;
      const fullName = `${ownerName}/${repoDir.name}`;
      if (
        needle &&
        !fullName.toLowerCase().includes(needle) &&
        !repoDir.name.toLowerCase().includes(needle)
      ) {
        continue;
      }
      let pushedAt = "";
      try {
        pushedAt = (await stat(dest)).mtime.toISOString();
      } catch {
        /* ignore */
      }
      out.push({
        owner: ownerName,
        name: repoDir.name,
        fullName,
        description: "本机仓库",
        private: false,
        language: "",
        pushedAt,
        local: true,
      });
    }
  }
  out.sort((a, b) => String(b.pushedAt || "").localeCompare(String(a.pushedAt || "")));
  return out;
}

export async function detectDefaultBranch(dest) {
  try {
    const sym = await runGit(["symbolic-ref", "refs/remotes/origin/HEAD"], { cwd: dest });
    const match = sym.match(/refs\/remotes\/origin\/(.+)/);
    if (match?.[1]) return match[1];
  } catch {
    // fall through
  }
  for (const name of ["main", "master"]) {
    try {
      await runGit(["rev-parse", `origin/${name}`], { cwd: dest });
      return name;
    } catch {
      // try next
    }
  }
  const head = await runGit(["rev-parse", "--abbrev-ref", "HEAD"], { cwd: dest }).catch(
    () => "main",
  );
  return head === "HEAD" ? "main" : head;
}

async function revParseRef(ref, dest) {
  try {
    return await runGit(["rev-parse", ref], { cwd: dest });
  } catch {
    return "";
  }
}

export async function getCheckoutSyncStatus({
  workspaceRoot,
  owner,
  repo,
  defaultBranch = "main",
  token,
  fetchRemote = true,
  signal,
} = {}) {
  const project = localProjectPath(owner, repo);
  if (project) {
    const local = await snapshotCheckoutLite(project);
    return {
      ...local,
      syncState: local.present ? "local" : "missing",
      upToDate: local.present,
      behind: 0,
      ahead: 0,
      defaultBranch,
    };
  }
  const dest = checkoutPath(workspaceRoot, owner, repo);
  const present = existsSync(path.join(dest, ".git"));
  if (!present) {
    return {
      present: false,
      path: dest,
      syncState: "missing",
      upToDate: false,
      behind: 0,
      ahead: 0,
      defaultBranch,
    };
  }

  const branch = (await runGit(["rev-parse", "--abbrev-ref", "HEAD"], { cwd: dest, signal }).catch(
    () => "",
  )) || defaultBranch;
  const headFull = await revParseRef("HEAD", dest);
  const head = headFull ? headFull.slice(0, 7) : "";
  const origin = await preferGithubSshOrigin(dest, signal);

  let fetchError = "";
  if (fetchRemote) {
    const fetchToken = /^https?:\/\//i.test(origin) && isGithubRemote(origin) ? token : undefined;
    try {
      await runGit(["fetch", "--depth", "50", "origin"], { cwd: dest, token: fetchToken, signal });
    } catch (err) {
      fetchError = err?.message || String(err);
      if (err?.code === "github_git_forbidden") {
        return {
          present: true,
          path: dest,
          branch,
          head,
          syncState: "local",
          upToDate: true,
          behind: 0,
          ahead: 0,
          defaultBranch,
          fetchError: "",
        };
      }
    }
  }

  const track = defaultBranch || branch;
  const remoteRef = `origin/${track}`;
  const remoteHeadFull = await revParseRef(remoteRef, dest);
  const remoteHead = remoteHeadFull ? remoteHeadFull.slice(0, 7) : "";

  let ahead = 0;
  let behind = 0;
  if (headFull && remoteHeadFull) {
    const counts = await runGit(["rev-list", "--left-right", "--count", `HEAD...${remoteRef}`], {
      cwd: dest,
      signal,
    }).catch(() => "0\t0");
    const parts = counts.split(/\s+/);
    ahead = Number.parseInt(parts[0], 10) || 0;
    behind = Number.parseInt(parts[1], 10) || 0;
  }

  let syncState = "unknown";
  let upToDate = false;
  if (headFull && remoteHeadFull && headFull === remoteHeadFull) {
    syncState = "current";
    upToDate = true;
  } else if (behind > 0 && ahead === 0) {
    syncState = "behind";
  } else if (ahead > 0 && behind === 0) {
    syncState = "ahead";
    upToDate = true;
  } else if (ahead > 0 && behind > 0) {
    syncState = "diverged";
  } else if (fetchError && !remoteHeadFull) {
    syncState = "unknown";
  } else if (remoteHeadFull) {
    syncState = "current";
    upToDate = behind === 0;
  }

  return {
    present: true,
    path: dest,
    branch,
    head,
    remoteHead,
    syncState,
    upToDate,
    behind,
    ahead,
    defaultBranch: track,
    fetchError: fetchError && syncState === "unknown" ? fetchError : "",
  };
}

export function runGit(args, { cwd, token, timeoutMs = 180_000, signal } = {}) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      const err = new Error("cancelled");
      err.code = "cancelled";
      reject(err);
      return;
    }
    const env = { ...envWithToolchainOnPath(process.env), GIT_TERMINAL_PROMPT: "0" };
    const extra = gitAuthConfigArgs(token);
    const gitExe = resolveGitExecutable();
    const child = spawn(gitExe, [...extra, ...args], {
      cwd,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    let settled = false;
    const done = (err, value) => {
      if (settled) return;
      settled = true;
      signal?.removeEventListener?.("abort", onAbort);
      clearTimeout(timer);
      if (err) reject(err);
      else resolve(value);
    };
    const onAbort = () => {
      child.kill("SIGTERM");
      const err = new Error("cancelled");
      err.code = "cancelled";
      done(err);
    };
    signal?.addEventListener?.("abort", onAbort, { once: true });
    const timer = setTimeout(() => {
      child.kill("SIGTERM");
      done(new Error(`git timed out: ${args.join(" ")}`));
    }, timeoutMs);
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", (err) => {
      if (err?.code === "ENOENT") {
        done(
          zhGitError(GIT_NOT_INSTALLED_ZH, String(err.message || err), {
            code: "git_not_found",
          }),
        );
        return;
      }
      done(err);
    });
    child.on("close", (code) => {
      if (signal?.aborted) {
        const err = new Error("cancelled");
        err.code = "cancelled";
        done(err);
        return;
      }
      if (code !== 0) {
        done(gitFailure(stderr || stdout, code));
        return;
      }
      done(null, stdout.trim());
    });
  });
}

export async function ensureCheckout({
  workspaceRoot,
  owner,
  repo,
  token,
  cloneUrl,
  defaultBranch = "main",
  fetchRemote = true,
  signal,
}) {
  const project = localProjectPath(owner, repo);
  if (project) {
    const local = await snapshotCheckout(project);
    if (!local.present) throw missingLocalProject();
    return { dest: project, existed: true, local };
  }
  const dest = checkoutPath(workspaceRoot, owner, repo);
  await mkdir(path.dirname(dest), { recursive: true });
  let existed = existsSync(path.join(dest, ".git"));
  if (!existed && existsSync(dest)) {
    await rm(dest, { recursive: true, force: true });
  }
  existed = existsSync(path.join(dest, ".git"));
  const existingRemote = existed ? await readOriginUrl(dest, signal) : "";
  const remote = toGithubSshRemote(
    cloneUrl || existingRemote || `git@github.com:${owner}/${repo}.git`,
  );
  if (!existed) {
    try {
      await runGit(["clone", "--depth", "50", remote, dest], { token, signal });
    } catch (err) {
      if (!existsSync(path.join(dest, ".git"))) {
        await rm(dest, { recursive: true, force: true }).catch(() => {});
      }
      throw err;
    }
  } else {
    if (existingRemote !== remote) {
      if (existingRemote) {
        await runGit(["remote", "set-url", "origin", remote], { cwd: dest, signal });
      } else {
        await runGit(["remote", "add", "origin", remote], { cwd: dest, signal });
      }
    }
    const githubRemote = isGithubRemote(remote);
    const sync = await getCheckoutSyncStatus({
      workspaceRoot,
      owner,
      repo,
      defaultBranch,
      token: githubRemote ? token : undefined,
      fetchRemote,
      signal,
    });
    if (!sync.upToDate && sync.behind > 0 && sync.syncState !== "local") {
      try {
        await runGit(["checkout", defaultBranch], { cwd: dest, signal });
        await runGit(["pull", "--ff-only", "origin", defaultBranch], {
          cwd: dest,
          token: githubRemote ? token : undefined,
          signal,
        });
      } catch (err) {
        if (err?.code === "cancelled") throw err;
        // Keep the checkout already on disk when GitHub auth or fast-forward fails.
      }
    }
  }
  const local = await snapshotCheckout(dest);
  if (!local?.present) {
    throw zhGitError("仓库没有完整写到本机。请重试。", dest, { code: "checkout_missing" });
  }
  return { dest, existed, local };
}

async function listTree(root, { maxEntries = 80 } = {}) {
  const out = [];
  async function walk(rel, depth) {
    if (out.length >= maxEntries) return;
    const abs = path.join(root, rel);
    let entries = [];
    try {
      entries = await readdir(abs, { withFileTypes: true });
    } catch {
      return;
    }
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const entry of entries) {
      if (out.length >= maxEntries) return;
      if (SKIP_DIR.has(entry.name) || entry.name.startsWith(".git")) continue;
      const next = rel ? `${rel}/${entry.name}` : entry.name;
      out.push(entry.isDirectory() ? `${next}/` : next);
      if (entry.isDirectory() && depth < 2) await walk(next, depth + 1);
    }
  }
  await walk("", 0);
  return out;
}

export async function snapshotCheckoutLite(dest) {
  const localProject = isLocalProjectLocation(dest);
  if (localProject && !localProjectExists(dest)) return { path: dest, present: false };
  if (!existsSync(path.join(dest, ".git"))) {
    return { path: dest, present: localProject };
  }
  const [branch, head] = await Promise.all([
    runGit(["rev-parse", "--abbrev-ref", "HEAD"], { cwd: dest }).catch(() => ""),
    runGit(["rev-parse", "--short", "HEAD"], { cwd: dest }).catch(() => ""),
  ]);
  return { present: true, path: dest, branch, head };
}

export async function snapshotCheckout(dest) {
  const localProject = isLocalProjectLocation(dest);
  if (localProject && !localProjectExists(dest)) return { path: dest, present: false };
  const git = existsSync(path.join(dest, ".git"));
  if (!git && !localProject) {
    return { path: dest, present: false };
  }
  const [branch, head, log, status] = git ? await Promise.all([
    runGit(["rev-parse", "--abbrev-ref", "HEAD"], { cwd: dest }).catch(() => ""),
    runGit(["rev-parse", "--short", "HEAD"], { cwd: dest }).catch(() => ""),
    runGit(["log", "-15", "--format=%h %ad %an %s", "--date=short"], { cwd: dest }).catch(
      () => "",
    ),
    runGit(localProject ? ["--no-optional-locks", "status", "--short"] : ["status", "--short"],
      { cwd: dest }).catch(() => ""),
  ]) : ["", "", "", ""];
  let readme = "";
  for (const name of ["README.md", "README.MD", "readme.md", "README"]) {
    try {
      readme = (await readFile(path.join(dest, name), "utf8")).slice(0, 4000);
      break;
    } catch {
      // try next
    }
  }
  const files = await listTree(dest);
  return {
    present: true,
    path: dest,
    branch,
    head,
    log,
    status: status.slice(0, 1500),
    files,
    readme,
  };
}

/** Minimal facts for ACP ask mode — the agent reads the tree itself. */
export function formatAcpContext(local, progress) {
  const lines = [];
  if (local?.present) {
    lines.push(
      `Local checkout: ${local.path}`,
      `Branch: ${local.branch || "unknown"} @ ${local.head || "unknown"}`,
    );
  }
  const fullName = progress?.repo?.fullName;
  if (fullName) {
    lines.push(`GitHub: ${fullName} (default ${progress.repo.defaultBranch || "main"})`);
  }
  return lines.join("\n");
}

export function formatLocalContext(local) {
  if (!local?.present) {
    return "Local checkout: not present yet.";
  }
  const lines = [
    `Local checkout: ${local.path}`,
    `Branch: ${local.branch || "unknown"} @ ${local.head || "unknown"}`,
    "",
    "Local git log:",
    local.log || "(empty)",
    "",
    "Working tree (git status --short):",
    local.status || "(clean)",
    "",
    "Files:",
    ...(local.files || []).slice(0, 80).map((f) => `- ${f}`),
  ];
  if (local.readme) {
    lines.push("", "README excerpt:", local.readme);
  }
  return lines.join("\n");
}

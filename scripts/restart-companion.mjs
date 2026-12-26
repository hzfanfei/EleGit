/**
 * Planned companion restart: inbox push (while still up), brief lead time, then kill
 * the process listening on WENXIANG_PORT. keep-alive respawns server.js.
 *
 * Usage: node scripts/restart-companion.mjs [optional reason text]
 */

import { deviceFetch } from "../server/src/device-fetch.js";
import { spawnSync } from "node:child_process";
import { loadLocalEnv } from "../server/src/env.js";
import { listeningPidsFromNetstat } from "../server/src/listen-pid.js";
import { publishRestartNoticeLive } from "../server/src/restart-notice.js";
import { configuredWorkspaceRoot } from "../server/src/workspace.js";

loadLocalEnv();

const port = Number(process.env.WENXIANG_PORT || 8787);
const apiKey = process.env.WENXIANG_API_KEY || "";
const leadMs = Math.max(0, Number(process.env.WENXIANG_RESTART_NOTIFY_MS || 1500));
const reason = process.argv.slice(2).join(" ").trim() || "代码更新后重启";
const baseUrl = `http://127.0.0.1:${port}`;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function killListenerOnPort(p) {
  if (process.platform === "win32") {
    // Get-NetTCPConnection walks every connection and often takes most of a minute.
    const out = spawnSync("netstat", ["-ano", "-p", "tcp"], {
      encoding: "utf8",
      windowsHide: true,
    });
    const pids = listeningPidsFromNetstat(out.stdout, p);
    if (!pids.length) return false;
    for (const pid of pids) {
      spawnSync("taskkill", ["/PID", String(pid), "/F"], { windowsHide: true });
    }
    return true;
  }
  if (process.platform === "darwin") {
    const out = spawnSync("lsof", ["-nP", "-t", "-a", `-iTCP:${p}`, "-sTCP:LISTEN"], {
      encoding: "utf8",
    });
    if (out.error) throw out.error;
    const pids = (out.stdout || "").split(/\s+/).map(Number).filter((pid) => pid > 0);
    for (const pid of pids) {
      try {
        process.kill(pid, "SIGTERM");
      } catch (err) {
        if (err.code !== "ESRCH") throw err;
      }
    }
    return pids.length > 0;
  }
  const out = spawnSync("sh", ["-c", `fuser -k ${p}/tcp 2>/dev/null || lsof -ti :${p} | xargs -r kill -TERM`], {
    encoding: "utf8",
  });
  return out.status === 0;
}

async function handoffTurns(detach) {
  if (!apiKey) return;
  try {
    await deviceFetch(`${baseUrl}/v1/system/handoff-turns`, {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "X-Wenxiang-Key": apiKey,
      },
      body: JSON.stringify({ detach }),
    });
  } catch {
    // Older companion builds have no handoff route.
  }
}

async function main() {
  await handoffTurns(false);
  const notice = await publishRestartNoticeLive({
    baseUrl,
    fetchImpl: deviceFetch,
    apiKey,
    workspaceRoot: await configuredWorkspaceRoot(),
    reason,
    source: "计划内重启",
    delayMs: leadMs,
  });
  console.log(`[restart-companion] notice via ${notice.via}`);
  if (leadMs > 0) await sleep(leadMs);
  await handoffTurns(true);
  console.log(`[restart-companion] stopping listener on :${port}`);
  const killed = killListenerOnPort(port);
  if (!killed) {
    console.warn(`[restart-companion] no listener on port ${port} (keep-alive may still boot it)`);
    process.exit(0);
  }
  console.log(`[restart-companion] stopped companion on :${port}`);
}

main().catch((err) => {
  console.error(`[restart-companion] ${err.message || err}`);
  process.exit(1);
});

import { once } from "node:events";
import { readFileSync } from "node:fs";
import { request } from "node:http";
import { homedir } from "node:os";
import { join } from "node:path";
import { connect } from "node:tls";
import { WebSocket, createWebSocketStream } from "ws";

// Local maintenance clients must use the same pinned transport as the phone.
export async function deviceFetch(url, { method = "GET", headers, body } = {}) {
  const target = new URL(url);
  const publicHost = new URL(process.env.WENXIANG_PUBLIC_URL || "https://wenxiang.nas.cpolar.cn").hostname;
  if (target.hostname !== "127.0.0.1" && target.hostname !== publicHost) {
    throw new Error("Unknown companion");
  }
  const ca = readFileSync(join(homedir(), ".wenxiang", "transport", "wenxiang.crt"));
  const ws = new WebSocket(`ws://127.0.0.1:${Number(process.env.WENXIANG_PORT || 8787)}/_device/tls`,
    { handshakeTimeout: 5000, perMessageDeflate: false });
  try {
    await once(ws, "open");
    const socket = connect({ socket: createWebSocketStream(ws), ca, servername: publicHost,
      minVersion: "TLSv1.3" });
    socket.setTimeout(10000, () => socket.destroy(new Error("Companion timeout")));
    await once(socket, "secureConnect");
    const req = request({ host: publicHost, path: target.pathname + target.search, method,
      headers, createConnection: () => socket });
    const ready = once(req, "response");
    req.end(body);
    const [res] = await ready;
    const parts = [];
    for await (const part of res) parts.push(part);
    return new Response(parts.length ? Buffer.concat(parts) : null, {status: res.statusCode});
  } finally {
    ws.terminate();
  }
}

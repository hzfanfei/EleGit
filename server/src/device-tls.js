import { readFileSync } from "node:fs";
import { createServer as createHttpServer } from "node:http";
import { homedir } from "node:os";
import { join } from "node:path";
import { createServer } from "node:tls";
import { createWebSocketStream, WebSocketServer } from "ws";

// The outer upgrade carries no credentials. Hand only authenticated TLS records
// (HTTP, SSE or another WebSocket) to the existing HTTP parser and auth middleware.
export function deviceGateway(http, publicHandler, base = join(homedir(), ".wenxiang", "transport", "wenxiang")) {
  const gateway = createHttpServer(publicHandler);
  const tls = createServer({
    key: readFileSync(base + ".key"),
    cert: readFileSync(base + ".crt"),
    minVersion: "TLSv1.3",
    handshakeTimeout: 10000,
  }, (socket) => http.emit("connection", socket));
  const server = new WebSocketServer({ noServer: true, maxPayload: 256 * 1024,
    perMessageDeflate: false });
  gateway.on("upgrade", (req, socket, head) => {
    if (req.url !== "/_device/tls") {
      return socket.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
    }
    if (socket.encrypted || server.clients.size >= 128) return socket.destroy();
    server.handleUpgrade(req, socket, head, (ws) => {
      const stream = createWebSocketStream(ws);
      stream.on("error", () => ws.terminate());
      tls.emit("connection", stream);
    });
  });
  gateway.on("close", () => server.close());
  return gateway;
}

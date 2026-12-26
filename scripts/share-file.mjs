import { loadLocalEnv } from "../server/src/env.js";
import { deviceFetch } from "../server/src/device-fetch.js";

loadLocalEnv();
const [relative, ...extra] = process.argv.slice(2);
try {
  if (!relative || extra.length) throw new Error('用法：node scripts/share-file.mjs "目录/文件名"');
  if (!process.env.WENXIANG_API_KEY) throw new Error("未配置本机认证密钥");
  const response = await deviceFetch("http://127.0.0.1/v1/static/link", {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Wenxiang-Key": process.env.WENXIANG_API_KEY },
    body: JSON.stringify({ path: relative.replaceAll("\\", "/") }),
  });
  if (!response.ok) throw new Error("无法签发链接，状态码 " + response.status);
  const { downloadUrl } = await response.json();
  if (!downloadUrl) throw new Error("未配置公网下载地址");
  console.log(downloadUrl);
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}

# EleGit · 问象

手机 App「问象」+ 本机配套服务。打开即浏览器登录 GitHub，选仓库后克隆到 `~/wenxiang`，流式问答。

配置说明（中文）：[配置说明.md](./配置说明.md)

[在第二台 Windows 电脑部署问象并连接独立 Android App](./第二台电脑部署教程.md)

用户计划 / PRD 在 Project store：

- `/cursor/stores/bc-d0755f26-a3ad-4de8-b86a-7c66b6eb5ff3/docs/wenxiang-plan.md`
- `/cursor/stores/bc-d0755f26-a3ad-4de8-b86a-7c66b6eb5ff3/docs/wenxiang-prd.md`

## 配置

```bat
copy .env.example .env
notepad .env
```

只填这一份根目录 `.env`。不要提交。不要把 Client Secret 写进仓库。

## 启动服务

```bat
cd server
npm install
npm start
```

## 启动 App

```bat
node scripts/build-android.mjs
```

手机不用填地址或 Key。对话页 **按住说话** 需在根目录 `.env` 填 `VOLC_APP_ID` / `VOLC_ACCESS_TOKEN`（或后备 `OPENAI_API_KEY`）；火山 **新版控制台**步骤见《配置说明.md》「火山豆包语音（新版控制台）」。

## 测试

```bat
cd server && npm test
cd app && flutter test
```

## 主机专用加密通道

主服务手机端将 HTTP、流式回复、通知、语音、后台收件箱和文件下载封装在独立 TLS 连接中。公网仍走原域名，外层 WebSocket 路径为 `/_device/tls`。从主服务获取的局域网地址也使用同一证书。中转只传输 TLS 记录，内层接口仍执行原身份校验。证书错误或 WebSocket 不通时，加密请求失败，不回退到普通公网接口。外层仍可看到连接地址、时间和流量大小。

服务器读取当前用户 `~/.wenxiang/transport/wenxiang.crt` 和 `wenxiang.key`。缺少证书或私钥时拒绝启动。手机仅信任 `app/lib/transport_identity.dart` 内置的专用证书。迁移时安全复制证书与私钥，私钥不得进入 Git、安装包或静态目录。换证必须更新手机信任证书并重新打包。验收应包括加密状态查询、无认证返回 401、通知 snapshot 和错误证书拒绝。

独立第二台主机、外部浏览器、第三方 OAuth 和浏览器安装包下载不在此通道内。主机文件由 Android 系统选择保存位置。公网仅保留健康检查、OAuth 回调、按文件签发的限时 APK 下载和加密握手。旧版 HTTP 与 WebSocket 业务入口返回 403。内层仍需有效认证。主服务只接受新密钥。

Android 构建 237 起不再打包主机或备用主机认证密钥。请核对已授权 USB 设备的序列号、应用包名和签名后，将 JSON 通过 `adb shell -T content write --uri content://cn.wenxiang.wenxiang.provision/pair` 的标准输入写入，禁止将凭据作为命令行参数。字段 `app` 填包名，`key` 填主机密钥，`secondary` 填备用密钥或空字符串。写入后重新启动应用。应用使用私有的 `no_backup` 目录，覆盖升级保留配对，清除数据或卸载后需重新配对。

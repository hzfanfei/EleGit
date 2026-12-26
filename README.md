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
node scripts/sync-app-env.js
cd app
flutter pub get
flutter run --dart-define-from-file=../.env
```

手机不用填地址或 Key。对话页 **按住说话** 需在根目录 `.env` 填 `VOLC_APP_ID` / `VOLC_ACCESS_TOKEN`（或后备 `OPENAI_API_KEY`）；火山 **新版控制台**步骤见《配置说明.md》「火山豆包语音（新版控制台）」。

## 测试

```bat
cd server && npm test
cd app && flutter test
```

## 主机专用加密通道

主服务手机端将 HTTP、流式回复、通知、语音、后台收件箱和文件下载封装在独立 TLS 连接中。公网仍走原域名，外层 WebSocket 路径为 `/_device/tls`。从主服务获取的局域网地址也使用同一证书。中转只传输 TLS 记录，内层接口仍执行原身份校验。证书错误或 WebSocket 不通时，加密请求失败，不回退到普通公网接口。外层仍可看到连接地址、时间和流量大小。

服务器读取当前用户 `~/.wenxiang/transport/wenxiang.crt` 和 `wenxiang.key`。两文件均缺失时不注册加密通道，其他部署可继续使用既有入口。手机仅信任 `app/lib/transport_identity.dart` 内置的专用证书。迁移时安全复制证书与私钥，私钥不得进入 Git、安装包或静态目录。换证必须更新手机信任证书并重新打包。验收应包括加密状态查询、无认证返回 401、通知 snapshot 和错误证书拒绝。

独立第二台主机、外部浏览器、第三方 OAuth 和浏览器安装包下载不在此通道内。主机文件由 Android 系统选择保存位置。首次安装使用按文件签发的短期链接，不要分享带静态库令牌的链接。安装包内含自用 API 凭据，请勿公开分发。旧入口为升级兼容保留，若历史凭据可能外泄，应在设备升级后限制旧入口并经可信设备更换凭据。

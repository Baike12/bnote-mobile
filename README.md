# bnote Mobile

iPhone 客户端，做两件事：

1. **今天的待办**：直接读 b-todo（Go 服务，只存 AES-256-GCM 密文），与网页版、Mac 桌面端共用同一份每日 `.md` 文档。
2. **远程写代码**：通过自建 relay 连接 Mac 上的 bnote coding 会话，发送指令、流式查看、审批工具、看 Diff、回滚本轮。

## 结构

```
protocol/    协议 v1 + 三端共享的 golden 向量（字节级契约）
relay/       无状态 Go WebSocket relay（房间转发，不解析 payload）
ios/         SwiftUI App（iOS 18+，Swift 6，XcodeGen）
scripts/     证书 pin、向量同步、真机安装/重签、独立校验脚本
```

```
iPhone ──WSS(固定叶子证书)──► nginx 443 /bnote-relay/ ──► Go relay ──WSS──► Mac bnote
   └──────────────── 端到端 X25519 + HKDF + ChaCha20-Poly1305 ────────────────┘
iPhone ──HTTPS(同一叶子证书)──► nginx 443 /b-todo/ ──► b-todo（只有密文）
```

relay 只见 room / device / 帧长；prompt、代码、diff、待办密钥都在端到端层内。

## 安全不变量

- 私钥与 b-todo key 只进 Keychain（`WhenUnlockedThisDeviceOnly`），不写 UserDefaults、不进日志。
- 配对二维码不含 hostToken、b-todo key、长期令牌；`todo.config` 在 E2E 通道建立后才下发。
- Mac 的模型 API Key 永不出 Mac；RPC 里没有读取 provider 配置的方法。
- TLS 固定叶子 SPKI；不关闭校验、不改系统信任库。
- 每个方向单调 `seq` + 64 位重放窗口；`seq/msgId/chunk` 绑定进 AEAD AAD。
- Face ID：冷启动与后台 5 分钟后回前台必须解锁；失败不渲染会话内容。
- 设备吊销只切断 relay/coding；已下发的待办 key 仍可读写，要彻底回收只能更换待办 key（历史密文会因此不可解，见 b-todo 迁移说明）。

## 本地开发

```bash
# relay
cd relay && go vet ./... && go test -race ./...

# 协议向量（Swift，不依赖 Xcode 工程）
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift scripts/vector-check/main.swift -o /tmp/vector-check && /tmp/vector-check

# 待办文档模型（对齐网页 spec）
swiftc ios/BnoteMobile/Core/Todo/TodoDoc.swift scripts/todo-doc-check/main.swift -o /tmp/todo-doc-check && /tmp/todo-doc-check

# 中继帧 / 分片 / 二维码解析
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Transport/RelayWire.swift scripts/wire-check/main.swift -o /tmp/wire-check && /tmp/wire-check

# b-todo 密钥派生与金标
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Todo/TodoCrypto.swift scripts/todo-crypto-check/main.swift -o /tmp/todo-crypto-check && /tmp/todo-crypto-check

# iOS 工程（首次需要下载 iOS 平台：约 8.9 GB）
xcodebuild -downloadPlatform iOS
cd ios && xcodegen generate
xcodebuild test -scheme BnoteMobile -destination 'platform=iOS Simulator,name=iPhone 16'

# 无签名设备构建（验证 arm64 链接）
xcodebuild -project BnoteMobile.xcodeproj -scheme BnoteMobile \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

模拟器默认没有密码，Face ID 门禁会停在系统密码框；要手点界面，先在
Simulator 菜单 Features → Face ID 里 Enrolled + Matching Face。单元测试不需要解锁。

## 真机安装

1. Xcode → Settings → Accounts 登录 Apple ID，记下 Personal Team 的 10 位 ID。
2. iPhone 打开开发者模式，插线并信任这台 Mac。
3. 安装：

```bash
DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh
```

免费签名 7 天有效，到期前运行 `scripts/resign.sh`（同样的参数）。

4. 首次启动后在 iPhone 的 Settings → General → VPN & Device Management 信任开发者证书。

## 配对

1. Mac 的 bnote → 设置 → 远程访问 → 启用 → 生成二维码（5 分钟、一次性）。
2. 手机 → 设置 → 扫描配对二维码；Mac 弹确认，允许。
3. 配对成功后 Mac 自动下发 b-todo 配置（若桌面已配置每日同步）。

## 证书

仓库固定的是当前 443 自签证书的叶子 SPKI。证书轮换时：

```bash
scripts/pin-cert.sh --write     # 重新计算并写入 PinnedCert.swift
```

会同时生成 `build/bnote-cert.mobileconfig`，装到 iPhone 与桌面浏览器后可消除网页警告。

## VPS

- relay：`relay/deploy/deploy.sh`（rsync + docker compose，只监听 127.0.0.1:8095）。
- nginx：`relay/deploy/apply-nginx.sh`（备份、插入 include、`nginx -t` 失败回滚、reload、`curl --cacert` 健康检查）。
- 443 的证书与其它站点不动；不开启 HTTP/2（nginx 1.24 不支持 WebSocket over HTTP/2）。

## 已知边界

- 免费签名没有 push entitlement：审批提醒只在 App 前台/回前台时同步。
- Mac 睡眠即视为离线；手机不排队发送，保留草稿。
- 同一 checkout 同时只允许一个回合（`WORKDIR_BUSY`）。
- 模拟器无法验证扫码、Face ID、蜂窝切换与 7 天重签，这些必须在真机上验收。

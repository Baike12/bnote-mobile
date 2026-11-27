# bnote Mobile

iPhone 客户端，做两件事：

1. **今天的待办**：读写 b-todo 的每日 `.md` 文档（端到端加密，服务器只存密文），与 Mac 桌面端共用同一份文件。
2. **远程写代码**：连接 Mac 上的 bnote coding 会话，发送指令、流式查看、审批工具、看 Diff、回滚本轮。

两者是**同一个服务**：b-todo 在 `https://realbaike.tech/bnote/` 下同时提供
`/todo/api/...`（HTTPS）与 `/relay/ws`（WSS）。手机只配置一个服务基址。

## 结构与链路

```
protocol/    协议 v2 + 三端共享的 golden 向量（字节级契约，唯一来源）
ios/         SwiftUI App（iOS 18+，Swift 6，XcodeGen）
scripts/     向量同步、无 Xcode 校验脚本、真机安装/重签
```

```
iPhone ──HTTPS /bnote/todo/api/... ─┐
                                    ├─► nginx 443 realbaike.tech (LE 证书，系统信任)
iPhone ──WSS   /bnote/relay/ws  ────┘        │
Mac bnote ──WSS /bnote/relay/ws ─────────────┤
                                             ▼
                              b-todo（唯一容器，127.0.0.1:8092）
```

relay 只见 room / device / 帧长；prompt、代码、diff、待办内容都在端到端层内。

## 密钥模型

- **待办 key**：只做待办鉴权与解密，永不轮换；服务器只存它派生 token 的 SHA-256。
- **远程 key**：Mac 生成 32 字节随机值，Mac 与手机都用 Keychain 保存；由它派生
  room 与 PSK。轮换一次即吊销所有手机，不影响待办 key 与历史密文。
- 没有二维码、没有配对审批、没有每设备密钥。手机设置里粘贴 Mac 显示的远程 key。

## 安全不变量

- 两把 key 只进 Keychain（`WhenUnlockedThisDeviceOnly`），不写 UserDefaults、不进日志。
- TLS 用系统信任（ATS 默认策略），没有任何证书固定，换证不需要重打包。
- Mac 的模型 API Key 永不出 Mac；RPC 里没有读取 provider 配置的方法。
- 每个方向单调 `seq` + 64 位重放窗口；`seq` 绑定进 AEAD AAD（`bnote|v2|room|sender|seq`）。
- `presence` 只表示 relay 上存在 host socket；设备名/设备 id 是自报标签，不是认证身份。
- Face ID：冷启动与后台 5 分钟后回前台必须解锁；失败不渲染会话内容。

## 本地开发

```bash
# 协议向量（Swift，不需要 Xcode 工程）
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift scripts/vector-check/main.swift -o /tmp/vector-check && /tmp/vector-check protocol/vectors

# 中继帧 / 分片
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Transport/RelayWire.swift scripts/wire-check/main.swift -o /tmp/wire-check && /tmp/wire-check protocol/vectors

# 待办文档模型与待办密码学
swiftc ios/BnoteMobile/Core/Todo/TodoDoc.swift scripts/todo-doc-check/main.swift -o /tmp/todo-doc-check && /tmp/todo-doc-check
swiftc ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift ios/BnoteMobile/Core/Todo/TodoCrypto.swift scripts/todo-crypto-check/main.swift -o /tmp/todo-crypto-check && /tmp/todo-crypto-check

# 重新生成协议向量（Swift + CryptoKit；输入不变时产出逐字节相同）
./scripts/gen-vectors.sh

# 向量同步到 Rust 与 iOS 测试 bundle（--check 只校验不写）
./scripts/sync-vectors.sh --check

# iOS 工程
cd ios && xcodegen generate
xcodebuild test -scheme BnoteMobile -destination 'platform=iOS Simulator,name=iPhone 16'
```

模拟器默认没有密码，Face ID 门禁会停在系统密码框；要手点界面，先在
Simulator 菜单 Features → Face ID 里 Enrolled + Matching Face。单元测试不需要解锁。

## 真机安装

1. Xcode → Settings → Accounts 登录 Apple ID，记下 Personal Team 的 10 位 ID。
2. iPhone 打开开发者模式，插线并信任这台 Mac。
3. 安装：`DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh`
4. 免费签名 7 天有效，到期前运行 `scripts/resign.sh`。
5. 首次启动后在 iPhone 的 Settings → General → VPN & Device Management 信任开发者证书。

## 首次配置

1. Mac：设置 → 远程访问 → 确认服务基址（默认 `https://realbaike.tech/bnote`）→ 启用 → 复制远程 key。
2. 桌面端「每日同步」使用 `基址 + /todo`，key 沿用原待办 key。
3. 手机：设置 → 服务基址、待办 key、远程 key → 保存并连接。

## 已知边界

- 免费签名没有 push entitlement：审批提醒只在 App 前台/回前台时同步。
- Mac 离线时待办照常可用；远程显示「Mac 离线」，不排队发送。
- 同一 checkout 同时只允许一个回合（`WORKDIR_BUSY`）。
- 模拟器无法验证 Face ID、蜂窝切换与 7 天重签，这些必须在真机上验收。

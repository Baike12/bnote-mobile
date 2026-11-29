# bnote Mobile

iPhone 客户端，做三件事：

1. **今天的待办**：读写 b-todo 的每日 `.md` 文档（端到端加密，服务器只存密文），与 Mac 桌面端共用同一份文件。文档是固定模板（标题、`# 待办` 下的今日待办 / 临时待办 / 历史待办、`# 足迹`）；手机新增进「临时待办」，旧格式日记在第一次写入时原地升级。
2. **远程写代码**：连接 Mac 上的 bnote coding 会话，发送指令、流式查看、审批工具、看 Diff、回滚本轮。
3. **投资研究**：在 Mac 的远程访问设置里开启「投资研究」后，选择这台 Mac 本地行情库里的自选、搜索标的或板块，发起/继续该范围的投资研究会话；回答里的引用编号 `[1]`、`[2]` 对应本地行情与文档来源。

远程会话也支持 **Computer Use**：审批卡与工具卡片会显示中文操作摘要（摘要行对输入文本只显示字数，不回显内容；原始参数仍在详情里供审查）；对 `Computer` 请求可以选择「始终允许此应用」，让 Mac 把该应用的允许决定写入 Computer Use 设置，系统级输入仍需逐次确认。子代理的开始/结束和结果会以状态行与 `Agent` 工具卡片呈现。

会话交互与桌面端新能力对齐：结构化提问卡（单选题/多选题逐题作答、选项描述与预览、自定义答案，按桌面格式提交）；运行中仍可发送，消息由 Mac 后端排队并显示在输入框上方的「排队中」条；状态栏显示上下文占用（`已用/上限`）与压缩状态，压缩边界可展开查看摘要；工具卡显示 `+新增 −删除` 行数；`ToolSearch` 这类静默元工具不进入会话记录；模型菜单展示 Mac 完整（脱敏）模型目录、上下文窗口与思考强度。

三者是**同一个服务**：b-todo 在 `https://realbaike.tech/bnote/` 下同时提供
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
- 投资研究访问由 Mac 的独立开关 `allowInvest` 控制（默认关闭，与代码项目白名单分开授权）；关闭时所有 `invest.*` RPC 返回 `INVEST_DISABLED`，不触碰本地数据库与文档。
- Computer Use 的持久授权只记住应用级允许（`permission.reply` 的 `remember:true`）；系统级输入授权仅限当前会话。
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

# 远程工具摘要、投资引用编号、错误文案与历史工具结果配对
swiftc -swift-version 6 \
  ios/BnoteMobile/Core/Crypto/ProtocolCrypto.swift \
  ios/BnoteMobile/Core/Transport/RelayWire.swift \
  ios/BnoteMobile/Core/Transport/SecureChannel.swift \
  ios/BnoteMobile/Core/Transport/RelayClient.swift \
  ios/BnoteMobile/Core/Remote/RemoteLink.swift \
  ios/BnoteMobile/Core/Security/KeychainStore.swift \
  ios/BnoteMobile/Core/Remote/ServerEndpoints.swift \
  ios/BnoteMobile/Core/Remote/RemoteErrorCopy.swift \
  ios/BnoteMobile/Core/Remote/RemoteToolLabel.swift \
  ios/BnoteMobile/Core/Remote/RemoteCitations.swift \
  ios/BnoteMobile/Core/Remote/RemoteSessionTypes.swift \
  ios/BnoteMobile/Core/Remote/RemoteQuestions.swift \
  ios/BnoteMobile/Core/Remote/RemoteSessionStore.swift \
  ios/BnoteMobile/Core/Remote/RemoteHistory.swift \
  ios/BnoteMobile/Core/Remote/CodeStore.swift \
  ios/BnoteMobile/Core/Remote/InvestStore.swift \
  scripts/remote-check/main.swift -o /tmp/remote-check && /tmp/remote-check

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
- 投资研究页默认不可用，需要先在 Mac 的「设置 → 远程访问 → 投资研究」打开开关；它只读本地行情库与投资文档，不支持 Diff/回滚。
- 运行中发送的消息由 Mac 排队；手机只读展示队列，暂不提供取消排队或立即发送。
- 子代理的内部事件属于子会话，手机只显示父会话的子代理开始/结束与本轮 `Agent` 工具结果，不单独展开子代理对话。
- 模拟器无法验证 Face ID、蜂窝切换与 7 天重签，这些必须在真机上验收。

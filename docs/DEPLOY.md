# 部署与运维

两件事分开：**relay**（新增服务）和 **b-todo 迁 HTTPS**（既有服务加固）。两者都只改 nginx 的 443 server，不动证书、不动其他站点。

## 1. Relay

前置：VPS 已装 Docker 与 compose 插件；nginx 1.24；`/etc/nginx/sites-enabled/lexqa.conf` 是 443 的 server。

```bash
# 本机
relay/deploy/deploy.sh root@101.96.243.197

# VPS（root）
cd /opt/bnote-relay/relay/deploy
./apply-nginx.sh
```

`deploy.sh` 用 rsync 同步 `relay/` 到 `/opt/bnote-relay`，然后 `docker compose up -d --build`；容器只监听 `127.0.0.1:8095`。

`apply-nginx.sh` 的行为：

1. 备份解析后的 `lexqa.conf`（`*.bak-时间戳`）；
2. 安装 `conf.d/bnote-relay-upgrade.conf`（`map $http_upgrade`）与 `snippets/bnote-relay.conf`；
3. 在第一个 `listen 443` 的 server 块结束前插入一行 include；
4. `nginx -t` 失败则恢复备份并退出；
5. `systemctl reload nginx`；
6. `curl --cacert /etc/nginx/ssl/lexqa-selfsigned.crt https://101.96.243.197/bnote-relay/healthz`。

验证：

```bash
curl -fsS --cacert /etc/nginx/ssl/lexqa-selfsigned.crt \
  https://101.96.243.197/bnote-relay/healthz
# {"status":"ok","rooms":0}
```

回滚：把备份文件复制回 `lexqa.conf`，`nginx -t && systemctl reload nginx`；容器 `docker compose down` 即止。

限制与设计：

- 只 HTTP/1.1：nginx 1.24 不支持 WebSocket over HTTP/2。
- 8095 仅本机；不新增公网端口。
- relay 日志只有连接元数据与房间数，没有 payload。
- 未知长度响应不要进 Vite 代理（与本项目无关，但同一类坑）。

## 2. b-todo 迁 HTTPS（不轮换 key）

前置：relay 的 nginx 改动已完成（同一批 include 更安全）。

1. 在 443 server 内加 `include /etc/nginx/snippets/b-todo.conf;`；
2. 80 的 `/b-todo/` 改为 `return 308 https://$host$request_uri`（308 保留 PUT；301/302 会把 PUT 变 GET）；
3. `/b-todo/` location 加 `client_max_body_size 8m;`（nginx 默认 1 MiB，Go 接受 8 MiB）；
4. `nginx -t` 后 reload。

验证：

```bash
curl -fsS --cacert lexqa-selfsigned.crt https://101.96.243.197/b-todo/api/health
curl -fsS -H "Authorization: Bearer <token>" \
  https://101.96.243.197/b-todo/api/ping
curl -N -H "Authorization: Bearer <token>" \
  https://101.96.243.197/b-todo/api/events   # 25s 心跳
```

key 不变。HTTPS 是不同 origin：网页 localStorage 里的 key/device 不带过去，需要重新输入一次 key（key 本身不换）。

## 3. 证书轮换

```bash
scripts/pin-cert.sh --write
```

会：从 VPS 取叶子证书 → 计算 SPKI SHA-256 → 写 `PinnedCert.swift` 与向量 → 生成 `build/bnote-cert.mobileconfig`。App 必须重打包；旧 App 会拒绝新证书，这是固定 pin 的预期行为。

## 4. 真机

```bash
DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh
DEVELOPMENT_TEAM=ABCDE12345 scripts/resign.sh   # 7 天到期前
```

首次启动后在 iPhone 的 Settings → General → VPN & Device Management 信任开发者证书。

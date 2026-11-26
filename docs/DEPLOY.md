# 部署与运维

只有一个服务：b-todo。它在 `https://realbaike.tech/bnote/` 下同时提供待办 API
（`/todo/`）与远程 relay（`/relay/`）。部署流程、nginx snippet、证书续期钩子都
在 b-todo 仓库：

```bash
cd ../b-todo
VERSION=$(date +%Y%m%d-%H%M) scripts/build.sh
B_TODO_HOST=root@101.96.243.197 scripts/deploy.sh --skip-build
```

`deploy/server_setup.sh`（幂等）负责 nginx：

1. 渲染 `/etc/nginx/snippets/bnote.conf`（`/bnote/` → `127.0.0.1:8092/`）；
2. 把 `include` 写进 `sites-enabled` 里 `server_name` 为 `realbaike.tech` 的 443 块；
   nginx 会加载 `sites-enabled` 的每个文件，所以备份写在 `/var/backups/bnote-nginx/`；
3. 删除退役入口（`todo.conf`、`b-todo.conf`、`bnote-relay.conf`、`bnote-ca.conf`）与
   IP 自签证书、CA 描述文件；
4. 安装 443 默认 server（`ssl_reject_handshake on`），裸 IP 与未知 SNI 直接失败；
5. 安装 certbot 续期钩子 `/etc/letsencrypt/renewal-hooks/deploy/reload-nginx.sh`；
6. `nginx -t` 失败则恢复备份，成功才 reload。

`deploy/remote_run.sh` 构建镜像并 `docker compose up -d --force-recreate`，保留最近
三个 tag 用于回滚。

## 验证

```bash
curl -s https://realbaike.tech/bnote/healthz                 # {"status":"ok",...}
curl -s https://realbaike.tech/bnote/todo/api/health        # 200
curl -s -o /dev/null -w '%{http_code}\n' https://realbaike.tech/todo/api/health   # 404
```

WebSocket（系统信任，不需要 `--cacert`）：

```python
from websockets.sync.client import connect
import json
with connect("wss://realbaike.tech/bnote/relay/ws", proxy=None) as ws:
    ws.send(json.dumps({"v": 2, "type": "hello", "room": "0" * 32,
                        "role": "terminal", "device": "1" * 32}))
    print(ws.recv(), ws.recv())  # ready，然后 presence {present:false,epoch:0}
```

## 证书

- 现状：Let's Encrypt（`/etc/letsencrypt/live/realbaike.tech/`），客户端走系统信任。
- 换火山引擎证书：把 `.pem/.key` 放到 `/etc/nginx/ssl/realbaike/`，只改
  `lexqa.conf` 的 `ssl_certificate` / `ssl_certificate_key` 两行，`nginx -t && systemctl reload nginx`。
  **不需要**改客户端、不需要重打包、不需要装任何描述文件。
- 续期后 reload 由 `renewal-hooks/deploy/reload-nginx.sh` 完成；`certbot renew --dry-run` 可验证。

## 真机

```bash
DEVELOPMENT_TEAM=ABCDE12345 scripts/install-device.sh
DEVELOPMENT_TEAM=ABCDE12345 scripts/resign.sh   # 7 天到期前
```

## 回滚

- nginx：`/var/backups/bnote-nginx/<时间戳>/`（本次迁移前的完整副本在
  `/root/bnote-backup-<时间戳>/`）。
- 服务：`/opt/b-todo/.env` 里的 `B_TODO_TAG` 指回旧 tag，重新 `docker compose up -d`。
- SQLite 数据卷 `/opt/b-todo/data` 全程不动。

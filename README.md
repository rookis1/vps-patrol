# vps-patrol

只读 VPS 巡检脚本 + 强制命令 SSH 锁定（档位二）安装与验收文档。

- `muse-patrol.sh` — 巡检脚本 v1：无写入、无网络调用、无 sudo，
  不输出 IP、凭据、环境变量、进程参数。
- `vps-patrol-install.md` — 安装步骤（从本仓库拉取脚本、sha256 校验）、
  安全边界与验收标准。

8 台 VPS 共用同一套 `muse-ro` 专用账号、同一份脚本、同一行受限公钥；
每台独立撤销（删 `authorized_keys` 那一行即失效）。

# vps-patrol

只读 VPS 巡检脚本 + 强制命令 SSH 锁定（档位二）安装与验收文档。

- `install.sh` — 交互式一键安装器：环境检查、分步确认、sha256 校验、
  AllowUsers 检测、fail2ban 导出器、自测与验收清单；支持 --dry-run / --yes / --uninstall。
- `muse-patrol.sh` — 巡检脚本 v2：无写入、无网络调用、无 sudo，
  不输出 IP、凭据、环境变量、进程参数。
- `fail2ban-export.sh` / `.service` / `.timer` — 可选：root 定时导出 fail2ban
  各 jail 封禁计数（不含被封 IP），供巡检脚本只读读取，巡检账号零额外权限。
- `vps-patrol-install.md` — 安装步骤（从本仓库拉取脚本、sha256 校验）、
  安全边界与验收标准。

多台 VPS 共用同一套 `muse-ro` 专用账号、同一份脚本、同一行受限公钥；
每台独立撤销（删 `authorized_keys` 那一行即失效）。

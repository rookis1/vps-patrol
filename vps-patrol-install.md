# VPS 只读巡检（档位二：强制命令锁定）安装与验收

状态：已在多台 VPS 上按本文档安装并验收通过（2026-12-17）。
配套脚本：`muse-patrol.sh` v2（只读：无写入、无网络调用、无 sudo、不输出 IP/凭据/进程参数）。

## 安全边界

- 公钥权限 = 它所在账号的权限；只读靠服务器端限制，不靠 Muse 自觉。
- 专用账号 `muse-ro`：无 sudo、不加入 docker 组（docker 组等同 root）、密码锁定。
- `authorized_keys` 用 `command="..."` 强制命令：这把钥匙登录后只能跑巡检脚本，
  拿不到 shell、不能转发端口、不能开 tty。即使客户端请求执行别的命令，也只会得到巡检输出。
- 脚本必须 root 拥有、`muse-ro` 不可写；否则账号能改脚本，边界失效。
- 撤销：删掉 `authorized_keys` 里那一行，访问立即失效。
- 不查 Docker 容器（需要 docker 组或 sudo，都会放大权限）、不读日志。v2 新增：是否需重启、
  待更新包数量（只读本地 apt 缓存、无网络）、各挂载点 inode、NTP 同步状态、fail2ban 封禁计数
  （经 root 定时导出摘要文件读取，见第 6 节；不含被封 IP）。
  容器若由 systemd 托管，挂掉会出现在 failed_units 里；要查容器状态需另行评估最小权限方案。

## 快速安装（推荐：交互式一键脚本）

先在浏览器打开仓库审阅 `install.sh` 全文，确认后再在 VPS 上执行：

```bash
curl -fsSL https://raw.githubusercontent.com/rookis1/vps-patrol/main/install.sh -o /tmp/install.sh
echo "bae928ece1f27bc7c85f18892d3c67f96526d1cb13a4c40bbe2a17c93b20c436  /tmp/install.sh" | sha256sum -c -
sudo bash /tmp/install.sh --dry-run   # 先看计划，不动系统
sudo bash /tmp/install.sh             # 交互式分步确认安装
```

安装器自动完成：环境报告、建 `muse-ro` 账号、拉脚本并校验 sha256、写受限公钥、
检测 sshd AllowUsers（缺 `muse-ro` 时询问追加，改前备份、`sshd -t` 校验后 reload）、
检测到 fail2ban 时询问装计数导出器、最后以 `muse-ro` 自测并打印验收清单。
每一步执行前显示命令并等待确认（y 执行 / n 跳过 / q 退出）；`--yes` 全自动；
`--uninstall` 撤销（删公钥行、导出器与 timer，账号与脚本单独询问）。
全程日志 `/var/log/muse-patrol-install.log`。
加固（2026-12-18 按外部审计建议整改）：公钥行改用 OpenSSH `restrict` 选项；
`.ssh` 与 `authorized_keys` 由 root 托管（root:muse-ro、0750/0640），muse-ro 不可改写自身公钥；
可选安装 sshd `Match User muse-ro` 双重锁定（ForceCommand + 禁转发/TTY，写
`/etc/ssh/sshd_config.d/99-muse-ro.conf`，`sshd -t` 校验失败自动回滚）；
fail2ban 导出目录/文件收紧为 root:muse-ro 0750/0640，导出服务加 systemd 沙箱。
已装机器重跑安装器即可迁移（旧强制命令公钥行会被当前行替换）。已装好的机器重跑是幂等的，
可用来升级脚本或补装导出器。下面的手动步骤保留作对照与排障参考。

## 手动安装步骤（对照/排障参考，在 VPS 上以管理员身份执行）

### 1. 建专用账号

```bash
sudo useradd --create-home --shell /bin/sh muse-ro
sudo usermod --password '*' muse-ro
id muse-ro   # 确认 groups 里只有 muse-ro 本身，无 sudo / docker
```

说明：shell 需为 /bin/sh，sshd 才会执行强制命令；强制命令 + no-pty 保证拿不到交互 shell。
密码设为 `*` 表示无密码登录（公钥仍可用），不要用 `!`（部分发行版会连公钥一起锁）。

### 2. 从 GitHub 仓库拉取并安装巡检脚本

脚本托管在公开仓库 `rookis1/vps-patrol`，VPS 无需鉴权即可拉取。
先在浏览器打开仓库审阅 `muse-patrol.sh` 全文，确认后再执行：

```bash
curl -fsSL https://raw.githubusercontent.com/rookis1/vps-patrol/main/muse-patrol.sh -o /tmp/muse-patrol.sh
echo "8b422f82274fea9dc039856f22465f8ad6120c96eb6a4c0f12f16aad4585ac4f  /tmp/muse-patrol.sh" | sha256sum -c -
sudo install -o root -g root -m 0755 /tmp/muse-patrol.sh /usr/local/bin/muse-patrol.sh
rm /tmp/muse-patrol.sh
ls -l /usr/local/bin/muse-patrol.sh
sudo -u muse-ro test -w /usr/local/bin/muse-patrol.sh && echo "BAD: writable" || echo "OK: not writable"
```

说明：sha256 校验值对应脚本 v2；脚本升级时仓库与本文档同步更新校验值，
校验不通过不要安装，先核对仓库最新提交。更新脚本时重复本节即可（多台同一流程）。

### 3. 写入受限公钥

```bash
sudo install -d -o muse-ro -g muse-ro -m 0700 /home/muse-ro/.ssh
sudo tee /home/muse-ro/.ssh/authorized_keys >/dev/null <<'EOF'
command="/usr/local/bin/muse-patrol.sh",no-port-forwarding,no-agent-forwarding,no-X11-forwarding,no-pty,no-user-rc ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJ/z7Xw82v7l2yZKmUUToZmORpCT41UqGWDNG1A3j97X hatch
EOF
sudo chown muse-ro:muse-ro /home/muse-ro/.ssh/authorized_keys
sudo chmod 0600 /home/muse-ro/.ssh/authorized_keys
```

### 4. 检查 sshd AllowUsers 白名单（实测最常见的被拒原因）

如果 sshd 配置了 `AllowUsers` 白名单且不含 `muse-ro`，公钥会被直接拒绝
（`Permission denied (publickey)`），与 authorized_keys 本身无关。先查：

```bash
sudo sshd -T -C user=muse-ro,host=localhost,addr=127.0.0.1 | grep -Ei 'allowusers|denyusers'
```

无输出 = 无白名单限制，跳过本节。有 `allowusers` 且不含 `muse-ro` 时，
定位配置文件并把 `muse-ro` 追加到那一行（保留原有用户）：

```bash
grep -RIn '^[[:space:]]*AllowUsers' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null
# 例：AllowUsers debian  →  AllowUsers debian muse-ro
sudo sshd -t && sudo systemctl reload ssh
sudo sshd -T -C user=muse-ro,host=localhost,addr=127.0.0.1 | grep -i allowusers
```

注意：不要断开当前管理员会话；`reload` 不影响已登录连接。AllowUsers 是整机白名单，
加入后 `muse-ro` 可从任何来源尝试登录，但它无密码、只有受强制命令锁定的公钥能进，
只读边界不变。

### 5. 本地自测（在 VPS 上）

```bash
sudo -u muse-ro /usr/local/bin/muse-patrol.sh
```

输出应只有：时间、主机名、运行时长、负载、CPU 数、内存/交换、磁盘与 inode 占用、
failed 的 systemd unit 名、监听 TCP 端口号（不含地址）、Top 进程名（不含参数）、
是否需重启、待更新包数量、NTP 同步状态、fail2ban 封禁计数（未装导出器时为 unavailable）。
如不想报端口号，安装前删掉脚本里 listening_tcp_ports 一节。

### 6. （可选，装了 fail2ban 的机器）fail2ban 计数导出

`fail2ban-client` 只有 root 能跑。不要给 `muse-ro` 开 sudo、不要加 adm 组；
改用 root 定时器把各 jail 的封禁/失败**计数**（不含被封 IP）导出到
`/var/lib/muse-patrol/fail2ban.txt`（0644），巡检脚本只读该文件，`muse-ro` 零额外权限。

```bash
curl -fsSL https://raw.githubusercontent.com/rookis1/vps-patrol/main/fail2ban-export.sh -o /tmp/fail2ban-export.sh
echo "01f44befad450b36b665c85824f8be08cc390b9f6f3c83ef65264d8a0ee54414  /tmp/fail2ban-export.sh" | sha256sum -c -
sudo install -o root -g root -m 0755 /tmp/fail2ban-export.sh /usr/local/bin/fail2ban-export.sh
rm /tmp/fail2ban-export.sh
curl -fsSL https://raw.githubusercontent.com/rookis1/vps-patrol/main/fail2ban-export.service -o /tmp/fail2ban-export.service
curl -fsSL https://raw.githubusercontent.com/rookis1/vps-patrol/main/fail2ban-export.timer -o /tmp/fail2ban-export.timer
sudo install -o root -g root -m 0644 /tmp/fail2ban-export.service /etc/systemd/system/fail2ban-export.service
sudo install -o root -g root -m 0644 /tmp/fail2ban-export.timer /etc/systemd/system/fail2ban-export.timer
rm /tmp/fail2ban-export.service /tmp/fail2ban-export.timer
sudo systemctl daemon-reload
sudo systemctl enable --now fail2ban-export.timer
sudo systemctl start fail2ban-export.service
cat /var/lib/muse-patrol/fail2ban.txt
sudo -u muse-ro /usr/local/bin/muse-patrol.sh | sed -n '/--- fail2ban ---/,$p'
```

验收：导出文件只有时间戳和 `jail=<名> banned_now=… banned_total=… failed_now=… failed_total=…`
计数行，无 IP；巡检输出 fail2ban 一节与导出文件一致；`id muse-ro` 仍无 sudo/adm/docker 组。
撤销：`sudo systemctl disable --now fail2ban-export.timer` 并删三个文件与导出目录即可，
巡检输出自动回到 `fail2ban=unavailable`。

## 排查：公钥被拒时

按顺序查：①第 4 节 AllowUsers 白名单；②`.ssh` 属主 `muse-ro:muse-ro` + 0700、
`authorized_keys` 属主 `muse-ro:muse-ro` + 0600、家目录不可被组/其他人写；
③强制命令整行未断行、引号为半角；④账号密码为 `*` 而非 `!`。
sshd 拒绝原因看日志：Debian 12 等无 `/var/log/auth.log` 的系统用
`sudo journalctl -u ssh -n 20 --no-pager | grep -i muse-ro`。

## 验收标准（接入后由 Muse 配合验证）

1. `ssh muse-ro@<host> id` 返回的仍是巡检输出，不是 uid 信息（强制命令生效）。
2. `ssh -tt muse-ro@<host>` 无法获得交互终端。
3. 脚本属主 root、权限 0755，`muse-ro` 不可写（步骤 2 的检查输出 OK）。
4. `id muse-ro` 显示无 sudo、无 docker 组。
5. 巡检输出不含 IP 地址、凭据、环境变量、进程参数。
6. 删除 authorized_keys 那一行后，同一把钥匙无法再登录。

## 连接信息与定期巡检的存储说明（需主人决定）

- 一次性手动巡检：地址/端口/用户名用完不落盘、不进长期记忆。
- 定期自动巡检 + 异常提醒：调度任务必须保存地址、端口、用户名才能定时连接，
  这与「不保存节点信息」有冲突。可选：
  A. 只存在巡检任务配置里（不进 MEMORY.md、不进聊天记录之外的文档），撤销时一并删除；
  B. 不做自动巡检，每次由主人提供地址、手动触发。
- 异常阈值（草案，接入后定）：磁盘占用 ≥85%、内存可用 <10%、load_1m 持续高于 CPU 数、
  出现 failed unit、巡检连接失败。无异常不打扰。

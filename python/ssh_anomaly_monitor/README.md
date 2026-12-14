# ssh_anomaly_monitor

零第三方依赖的 Python 3 脚本，分析 journald 中的 SSH 日志（默认 `ssh` 单元），将异常事件分类、去重后写入环境变量 `VALKEY_URI` 指定的 Valkey / Redis 实例（内置最小 RESP 客户端，支持 `rediss://`、`valkeys://` TLS 及明文 `valkey://`、`redis://`，支持可选 `/db` 编号）。

## 前置条件

- Python 3.9+
- 可执行 `journalctl` 并具备读取目标单元日志的权限（如 root 或加入 `systemd-journal` 用户组）
- 可访问的 Valkey / Redis 实例

## 使用示例

```bash
# 1. 预览要写入的异常记录（不连接 Valkey）
python3 ssh_anomaly_to_valkey.py --dry-run

# 2. 配置连接凭证并正式写入
export VALKEY_URI="rediss://default:password@valkey.example.com:6379/0"
python3 ssh_anomaly_to_valkey.py

# 3. 只分析指定时间范围的日志
python3 ssh_anomaly_to_valkey.py --since "2026-12-13" --until "2026-12-14"

# 4. 限制写入条数、指定 systemd 单元及连接超时
python3 ssh_anomaly_to_valkey.py --limit 10 --unit sshd --timeout 5
```

环境变量 `VALKEY_URI` 支持格式：`rediss://user:password@host:port[/db]` 或 `valkeys://...`（TLS），以及 `valkey://...`、`redis://...`（明文）。非 `--dry-run` 模式下缺失时脚本会报错退出。

## 参数说明

| 参数 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `--unit` | `ssh` | 读取的 systemd 单元名（部分发行版为 `sshd`） |
| `--since` | 无 | 传给 `journalctl --since` 的起始时间（如 `'2026-12-01'` 或 `'-1h'`） |
| `--until` | 无 | 传给 `journalctl --until` 的结束时间 |
| `--limit` | 无 | 最多处理并写入 N 条异常记录（必须 `>= 0`） |
| `--timeout` | `10.0` | Valkey TCP/TLS 连接及读写超时时间（秒，必须 `> 0`） |
| `--dry-run` | `False` | 仅在终端打印汇总与 JSON 记录，不连接或写入 Valkey |

## 异常类型

| `type` | 含义 |
| :--- | :--- |
| `invalid_user` | 尝试用不存在的用户名登录（含空用户名变体） |
| `failed_password` | 密码 / 键盘交互 / none 认证失败 |
| `preauth_closed` | 认证前连接被关闭或重置（扫描器探测、中断的认证、`invalid user` / `authenticating user` 断开） |
| `banner_exchange` | 协议 banner 畸形（扫描器） |
| `negotiation_failure` | 加密算法协商失败（通常是老旧扫描工具） |
| `no_ident_string` | 未发送标识串（端口扫描） |
| `kex_error` | 密钥交换阶段出错 |
| `max_auth_exceeded` | 认证次数超限 |
| `not_allowed_user` | 用户不在 `AllowUsers` 中 |
| `possible_breakin` | 反向 DNS 不匹配（疑似入侵尝试） |
| `accepted_login` | 成功登录（单独标记；暴力破解期间的成功认证是重要安全信号，也会计入 IP 统计） |

服务启停、正常会话开关等日志不视为异常，自动忽略。

## Valkey 存储结构与幂等性

| Key | 类型 | 内容 |
| :--- | :--- | :--- |
| `ssh:anomalies` | List | 每条异常一个 JSON 记录 |
| `ssh:anomaly:stats:by_ip` | Hash | 每个来源 IP 的事件计数（含 `accepted_login`） |
| `ssh:anomalies:seen` | Set | 已入库事件 ID（SHA-1），用于去重 |
| `ssh:anomalies:last_run` | String | 最近一次运行时间（UTC ISO 8601） |

每条记录包含字段：`id`、`ts`、`host`、`pid`、`type`、`user`、`ip`、`port`、`message`（原始日志行，未解析到的字段为 `null`）。

事件 `id` 基于 journal 游标（`__CURSOR`）的 SHA-1（无游标时退化为 `ts|pid|message` 的 SHA-1）。重复运行同一时间范围不会产生重复记录：`SADD` 返回 `0` 的条目会被跳过。

## 读取数据示例

```python
import json
import os
from ssh_anomaly_to_valkey import ValkeyClient

with ValkeyClient(os.environ["VALKEY_URI"]) as client:
    records = [json.loads(r) for r in client.command("LRANGE", "ssh:anomalies", 0, -1)]
    stats = client.command("HGETALL", "ssh:anomaly:stats:by_ip")
```

## 定时运行建议

脚本本身按事件 ID 幂等去重，可配合 `cron` 或 `systemd` timer 周期执行，例如每 5 分钟运行一次（通过权限为 `0600` 的环境文件传入 `VALKEY_URI`）：

```cron
*/5 * * * * . /etc/ssh-anomaly-monitor.env && /usr/bin/python3 /path/to/ssh_anomaly_to_valkey.py --since "-15m" >/dev/null
```

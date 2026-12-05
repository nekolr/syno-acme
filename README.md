# syno-acme

通过 ACME 协议更新群晖 HTTPS 泛域名证书的自动脚本（支持 DSM 7.2.1）。

原始使用方法参见: [http://www.up4dev.com/2018/05/29/synology-ssl-wildcard-cert-update/](http://www.up4dev.com/2018/05/29/synology-ssl-wildcard-cert-update/)

## DSM 7.2.1 & ECC384 使用说明

1. **密钥类型与升级 (`KEY_LENGTH`)**
   - 在 `config` 中通过 `export KEY_LENGTH=ec-384` 配置证书密钥类型（支持 `ec-384`、`ec-256`、`2048`、`3072`、`4096`；不配置时默认 `ec-384`）。
   - 从 `ec-256` 升级到 `ec-384` 时，`acme.sh` 复用同一个 `<domain>_ecc` 目录并自动轮换为 `secp384r1` 私钥，无需手动删除旧证书目录。
2. **依赖与计划任务调用方式**
   - DSM 7 默认不再预装 Python 2，`crt_cp.py` 已兼容 Python 3（优先使用系统/套件中心的 `python3`）。
   - 在群晖「控制面板 → 任务计划」中以 `root` 身份每月执行，建议命令写法：
     ```bash
     bash /path/to/syno-acme/cert-up.sh update
     ```
3. **子命令说明**
   - `update`：备份证书 → 检查更新 `acme.sh` → 签发并安装证书到 `_archive` → 校验密钥算法/曲线/公钥匹配/域名/有效期 → 分发到各服务并重载 nginx 及可选导出 Plex `.p12`。
   - `deploy`：仅校验并分发 `_archive` 中已有证书（不重新签发），用于排查部署异常后避免触发 CA 速率限制。
   - `revert [timestamp]`：从 `backup/latest`（或指定时间戳目录）恢复证书并重载 Web 服务。
4. **代理与换行符**
   - 可在 `config` 中配置 `HTTP_PROXY_URL`（留空表示直连，未定义时兼容沿用 `127.0.0.1:10809`）。
   - 脚本与 `config` 应保持 LF 换行符（`.gitattributes` 已约束，同时 `cert-up.sh` 运行时也会自动剥离 `config` 中的 `\r`）。

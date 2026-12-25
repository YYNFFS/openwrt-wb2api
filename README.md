# WorkBuddy2API · OpenWrt 插件

把 [workbuddy2api-panel](https://github.com/misakano7545/workbuddy2api-panel)（CodeBuddy / WorkBuddy
账号池 → OpenAI 兼容网关，自带 Web 管理面板）封装成 OpenWrt 软件包：

- **主程序包 `workbuddy2api`**：Go 静态二进制 + procd 服务脚本 + UCI 配置，装完即用。
- **界面包 `luci-app-workbuddy2api`**：LuCI 菜单「服务 → WorkBuddy2API」，含概览 / 设置 / 账号 / 日志。

二进制 `CGO_ENABLED=0` 静态编译，不依赖 libc 版本，也不需要 python / bash / redis。

<!-- upstream-version:start -->
> 本版对应上游提交 [`a3bf457`](https://github.com/misakano7545/workbuddy2api-panel/commit/a3bf4571a6a1caa37a8c0e683161fb93afffcd03)（2026-12-25）：
> fix(upstream): 出站 chat body 补齐客户端形态字段 cache_retention / reasoning_summary / extra_vars（依据 5.13.x 双版本真机抓包与 cli 包静态实现）
>
> 包版本 `1.15.0+git20261225.a3bf457`；只构建 **Cudy TR3000 v1 (ubootmod) + ImmortalWrt 25.12-SNAPSHOT r38514**。
<!-- upstream-version:end -->

> 目标设备：**Cudy TR3000 v1 (ubootmod)**，**ImmortalWrt 25.12-SNAPSHOT r38514 / kernel 6.12.112**
> （mediatek filogic / `aarch64_cortex-a53`）。仓库只构建这一台设备、这一种包格式。

## 0. 仓库、下载与包格式

| 项 | 地址 |
| --- | --- |
| 本仓库（打包层 + CI） | <https://github.com/YYNFFS/openwrt-wb2api> |
| 成品包下载 | <https://github.com/YYNFFS/openwrt-wb2api/releases/latest> |
| 上游网关项目 | <https://github.com/misakano7545/workbuddy2api-panel> |

**格式是 apk，不是 ipk。** OpenWrt / ImmortalWrt 从 25.12 起把包管理器换成 apk
（apk-tools 3.0.x，APKv3 / ADB 容器），25.12-SNAPSHOT 上 `opkg` 已经不存在，ipk 装不进去。
本仓库因此改用 `apk mkpkg` 打包，一次只出两个文件：

```
workbuddy2api-1.15.0_git20261202.9d1d019-r1.apk          # 主程序（aarch64_cortex-a53）
luci-app-workbuddy2api-1.15.0_git20261202.9d1d019-r1.apk # LuCI 界面（noarch）
```

版本串是 apk 语法：源码仓库里的 `1.15.0+git20261202.9d1d019` 转成
`1.15.0_git20261202~9d1d019-r1`（apk 不允许 `+`，后缀后也不能跟点；`_git` 后缀排序高于裸版本号）。
**文件名**里把 `~` 写成 `.`（`1.15.0_git20261202.9d1d019-r1`）：GitHub Release 会把资产名里的
`~` 改写成 `.`，用 `~` 拼出来的下载 URL 是 404；包内元数据仍是 `_git…~…`，apk 只校验元数据。
包**已签名**（CI 用仓库 Secret `APK_SIGN_KEY` 里的私钥签，公钥 `apk-key.pub` 随仓库与 Release 发布）。
首次安装前把公钥放到路由器，之后 `apk add` 不需要再带 `--allow-untrusted`：

```sh
mkdir -p /etc/apk/keys
cp apk-key.pub /etc/apk/keys/
```

没有公钥时仍可用 `apk add --allow-untrusted` 安装（LuCI 的「上传软件包」不带这个参数，
所以要么先装公钥，要么用 SSH）。

### 自动跟随上游

仓库带两个 GitHub Actions 工作流，上游一有提交就自动出新包：

| 工作流 | 触发 | 干什么 |
| --- | --- | --- |
| `.github/workflows/sync-upstream.yml` | 每 6 小时 cron、手动 | 比对上游 HEAD 与 `.upstream-commit`；有变化就 rsync 源码 → `go mod vendor` → 重生成 `config.default.json` → 重算版本 → 刷新 README 版本块 → 提交并 push |
| `.github/workflows/build.yml` | push 到 main（改 `package/`、`scripts/`）、手动、每周一 | 按 `scripts/target.env` 交叉编译 1 个二进制 → 打主程序 + LuCI 两个 apk → `verify-dist.sh` 校验 → 发布 Release |

同步工作流用内置 `GITHUB_TOKEN` 提交，而 GitHub 规定这类提交产生的 push 事件不会启动其它工作流，
所以推送成功后显式 `gh workflow run build.yml` 派发（需要 `actions: write`，已写在 yml 里）。
整条链路是：**上游提交 → 自动同步 → 自动编译 → 自动发布**。

只想重建一次包（比如 Release 资产被删了）：Actions → `sync-upstream` → Run workflow → 勾 `rebuild`；
或直接跑 `build-ipk` 工作流。

### 面板里的「检查更新」走本仓库

包内面板（`/panel/` → 配置 → 版本与更新）的**检查更新 / 安装 / 打开 Release** 默认走
`YYNFFS/openwrt-wb2api`：

| 面板按钮 | 实际行为 |
| --- | --- |
| 检查更新 | 读 `https://api.github.com/repos/YYNFFS/openwrt-wb2api/releases`，按版本号取最新一个 |
| 安装（一键更新） | 认 `/etc/apk` 判出 apk 体系 → 按资产名（文件名的 `~` 已写成 `.`）挑两个 `.apk` → 下到 `/tmp/wb2api-update/` → 校验 sha256 → setsid 执行 `apk add --allow-untrusted` → 重启服务 |
| 打开 Release | 跳到本仓库对应 Release 页面 |
| 自动更新 | `config.json` 的 `update.auto_enabled` / `auto_time`（默认关，出厂模板是 `false`） |

24.10 及更早的 opkg 设备仍走 `opkg install`，同一份代码按 `/etc/apk` 是否存在自动分支
（`internal/updater/openwrt.go`）。

### 对上游源码的改动（`patches/`）

`scripts/sync-upstream.sh` 用 `rsync --delete` 覆盖 `package/workbuddy2api/src`，所以对上游代码的
任何改动都不能直接改 src（下次同步就没了），全部收敛在 `package/workbuddy2api/patches/`：

| 文件 | 内容 |
| --- | --- |
| `patches/src/internal/updater/openwrt.go` | OpenWrt 更新路径：认 `/etc/openwrt_release`、判 apk/opkg、按格式挑资产名（`workbuddy2api-<apkver>.apk` / `workbuddy2api_<ver>-1_<arch>.ipk`）、sha256 校验、setsid 执行安装脚本 |
| `patches/src/internal/updater/version.go` | `parseVersion` 同时认 `1.15.0+git…`（ipk / 仓库记录）与 `1.15.0_git…~…`（apk 版本）两种写法 |
| `patches/src/internal/updater/version_apk_test.go` | 两种写法序号一致的回归测试 |
| `patches/apply.py` | 幂等补丁器：铺上面几个文件，再改 `updater.go`（`parseVersion` 改名、兜底仓库、`canInstallLocked` 放开 OpenWrt、`Install` 分支）、`process_unix.go`/`process_windows.go`（`launchDetachedShell`）、`cmd/server/main.go`（`appRepository`）、`internal/panel/index.html`（更新区文案） |

`sync-upstream.sh` 与 `build-all.sh` 都会调用 `patches/apply.py`；锚点对不上（上游改结构了）时脚本
非零退出，CI 直接红，不会静默发出没打补丁的包。

### 版本号规则

上游没有 tag、也没有版本常量（`var appVersion = "dev"`，由 `-ldflags -X` 注入），版本由本仓库生成：

```
仓库记录：1.15.0+git20261202.9d1d019      （.upstream-version / README / Release tag）
apk 包名：1.15.0_git20261202~9d1d019-r1   （apk 版本语法；构建时自动换算）
```

`_git` 后缀让 apk 认为它比 `1.15.0` 新；日期与 sha 保证同基础版本内按「日期 → sha」单调递增。
基础版本存在 `package/workbuddy2api/Makefile` 的 `PKG_VERSION`。

记录文件：

| 文件 | 含义 |
| --- | --- |
| `.upstream-commit` | 已同步的上游完整 commit |
| `.upstream-date` | 该 commit 的提交日期（`%cs`） |
| `.upstream-subject` | 该 commit 的标题，写进 Release 说明 |
| `.upstream-version` | 本次包版本（`+git` 形式，打包脚本换算成 apk 语法） |

README 顶部锚点（`upstream-version`）由 `scripts/update-readme-version.py` 在每次同步后重写，
不会停在旧版本上。

### 目标平台（`scripts/target.env`）

```
TARGET_ARCH=aarch64_cortex-a53     # Cudy TR3000 / MT7981，filogic 的 DISTRIB_ARCH
TARGET_GOARCH=arm64
TARGET_PKG=apk                     # 25.12+；改 ipk 就回 24.10 及更早
TARGET_RELEASE=ImmortalWrt 25.12-SNAPSHOT r38514
```

换设备 / 换基线只改这几行，工作流和打包脚本都不用动。

### 本地手动同步与构建

```sh
bash scripts/sync-upstream.sh          # 拉上游最新 → 同步源码 → vendor → 重算版本 → 刷新 README
bash scripts/fetch-apk-tools.sh        # 首次打包前：取 apk-tools 3 静态二进制到 .toolchain/
bash scripts/build-all.sh              # 编目标架构 + 打两个 apk（需要 go / python3）
bash scripts/verify-dist.sh            # 校验（元数据 + 假根真装一遍）
```

想跟别的 fork：`UPSTREAM_URL=https://github.com/<你>/<fork>.git bash scripts/sync-upstream.sh`。

### 本地提交与推送注意

```sh
# 直连 GitHub 的 HTTP/2 上传会卡死，加 HTTP/1.1
git -c http.version=HTTP/1.1 push origin main
```

---

## 1. 兼容性

| 项目 | 要求 |
|---|---|
| 固件 | **ImmortalWrt / OpenWrt 25.12 及以上（apk）**；24.10 及更早需要把 `TARGET_PKG` 改成 `ipk` 重打 |
| 设备 | Cudy TR3000 v1 / v1 (ubootmod)，mediatek filogic，`aarch64_cortex-a53` |
| 内存 | 建议 ≥ 128 MB 可用 |
| 存储 | 程序 6.9 MiB + 数据（账号凭证、状态）约 20 MB |

架构确认（路由器上）：

```sh
cat /etc/openwrt_release          # DISTRIB_ARCH 应为 aarch64_cortex-a53
apk --print-arch                  # 25.12 上等价命令
```

---

## 2. 安装

```sh
# 1) 从 Releases 下这两个 apk，上传到 /tmp（scp / WinSCP / LuCI 上传均可）
# 2) 先放签名公钥（只需一次）
mkdir -p /etc/apk/keys && cp /tmp/apk-key.pub /etc/apk/keys/

# 3) 主程序（已签名，无需 --allow-untrusted；没公钥时改成 apk add --allow-untrusted）
apk add /tmp/workbuddy2api-<版本>.apk

# 3) LuCI 界面
apk add /tmp/luci-app-workbuddy2api-<版本>.apk

# 4) 装完自检
apk info -v workbuddy2api
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7863/healthz    # 期望 200
```

安装脚本会自动：创建 `/etc/workbuddy2api/`、从出厂模板生成带随机 `api_key` 的 `config.json`、
设置开机自启、启动服务、在防火墙放行 LAN 侧 TCP 7863。

```sh
grep '"api_key"' /etc/workbuddy2api/config.json
```

浏览器打开 `http://<路由器IP>:7863/panel/` 即为网关自带管理面板。

### 升级

**方式 A：路由器上一行命令（自带格式判断 + SHA256 校验）**

```sh
curl -fsSL -o /tmp/upgrade-latest.sh \
  https://raw.githubusercontent.com/YYNFFS/openwrt-wb2api/main/scripts/upgrade-latest.sh
sh /tmp/upgrade-latest.sh --check   # 只看有没有新版
sh /tmp/upgrade-latest.sh          # 检查并升级
sh /tmp/upgrade-latest.sh --force  # 版本相同也重装
```

脚本会读 `/etc/openwrt_release` 与 `/etc/apk` 判断包管理器，从 `releases/latest` 的 302 跳转取
最新 tag（不吃 API 限额），下载两个包与 `SHA256SUMS.txt`，`sha256sum` 校验后
`apk add --allow-untrusted`，再重启服务并检查 `healthz`/`panel`。

**方式 B：电脑上一行命令（自动下载最新 Release 再 SSH 推上去）**

```sh
pip install paramiko
python3 scripts/deploy.py --password <root密码> --latest          # 已是最新就跳过
python3 scripts/deploy.py --password <root密码> --latest --force  # 强制重装
python3 scripts/deploy.py --password <root密码>                   # 装本地 dist/ 里的包
```

`--reinstall` 会先 `apk del` 两个包再装（清掉旧包文件和旧 conffiles）。

**方式 C：面板一键更新** —— `/panel/` → 配置 → 版本与更新 → 安装。

### 配置保护

包内写了两份 OpenWrt apk 兼容记录（与官方 `package-pack.mk` 一致）：

| 文件 | 作用 |
| --- | --- |
| `/lib/apk/packages/workbuddy2api.conffiles` | 配置清单：`/etc/config/workbuddy2api`、`/etc/workbuddy2api/config.default.json` |
| `/lib/apk/packages/workbuddy2api.conffiles_static` | 同上 + sha256，升级时判断「用户改过没」 |

升级时被改过的配置会被保留，新版本落到 `*.apk-new`（等价 opkg 时代的 `*.opkg-new`）。

---

## 3. 首次配置

改端口 / 账本 / 并发等参见第 5 节字段表。改端口后记得同步防火墙：

```sh
uci show firewall | grep wb2api_port
/etc/init.d/firewall reload
```

---

## 4. 服务管理

```sh
/etc/init.d/workbuddy2api start|stop|restart|enable|disable
logread -e workbuddy2api -f
```

init 脚本要点：`START=96`、`USE_PROCD=1`、`respawn 3600 5 0`、`nofile 4096`，
监听地址从 `config.json` 的 `listen` 解析（解析失败回落 7863）。

---

## 5. config.json 字段（上游 schema）

常用项：

| 字段 | 说明 |
|---|---|
| `listen` | `0.0.0.0:7863` 所有网卡，`127.0.0.1:7863` 仅本机 |
| `api_key` | 客户端 Bearer Token（装机时随机生成） |
| `auth_dir` / `state_file` | 绝对路径 |
| `server.max_payload_bytes` / `server.shutdown_timeout` | 请求体积上限 / 优雅退出时间 |
| `logging.request_archive_enabled` | 是否把每次请求写进 `data/request-logs/` |
| `pool.selection_strategy` | 账号选择策略（1.14 起的新名，旧 `pool.strategy` 已废弃） |
| `pool.max_in_flight` / `max_in_flight_global` | 并发上限，小内存路由调 1~2 |
| `schedule.*` | 签到 / 活跃 / 旅行 / 保活 / 黑猫的整点排程 |
| `thinking.*` | 思考链透传与超时 |
| `budget.*` | 每日额度 / 请求数封顶 |
| `watchdog.*` | 卡死检测与自动重启 |
| `update.auto_enabled` | 自动更新，OpenWrt 上默认关 |
| `upstream.tls_fingerprint` | uTLS 指纹模拟 |
| `upstash.url/token` | 可选，Upstash Redis 做状态镜像 |

---

## 6. 从源码构建

### 方式 A：预编译打包（不需要 SDK，推荐）

```sh
bash scripts/fetch-apk-tools.sh        # 取 apk-tools 3（只需一次）
./scripts/build-all.sh                 # 编二进制 + 打两个 apk
bash scripts/verify-dist.sh            # 校验
```

`build-all.sh` 读 `scripts/target.env`，只编 1 个 `GOARCH`、只打 2 个包；打之前会清 `dist/`
里的旧产物。Windows 用 `scripts\build-all.ps1`，apk 格式需要 `-ApkBin <apk.static 路径>`。

单独打包 / 校验：

```sh
APK_BIN=.toolchain/apk.static python3 scripts/build-apk.py \
    --arch aarch64_cortex-a53 --binary prebuilt/wb2api-linux-arm64 --out dist
APK_BIN=.toolchain/apk.static python3 scripts/verify-apk.py dist/*.apk
```

`build-apk.py` 生成的文件都固定 `build-time`、`--xattrs=no`，同输入可复现；
`paths` 里会带 `/lib/apk/packages/*.conffiles*`，OpenWrt 的 apk 兼容层据此保护配置。

`verify-apk.py` 逐包检查：adbdump 能解析、`name/version/arch/license/description` 齐全、
版本与 `.upstream-version` 换算一致、脚本有 `post-install`、关键文件与权限、`conffiles`
记录在、ELF 的 `e_machine` 与架构一致，最后在假根里（造一个空 libc 满足依赖）
`apk add` 真装一遍。

### 方式 B：OpenWrt SDK / buildroot 内编译

SDK 需要能出 apk 的 25.12 分支（`CONFIG_USE_APK=y`），且 SDK 自带 golang ≥ 1.26：

```sh
./scripts/feeds update packages
./scripts/feeds install golang
cp -r openwrt-wb2api/package/* package/
make menuconfig        # Network -> Web Servers/Proxies -> workbuddy2api
make package/workbuddy2api/compile V=s
```

`package/workbuddy2api/src/` 已内置上游源码与 `vendor/`，编译不联网。

---

## 7. 卸载

```sh
apk del luci-app-workbuddy2api
apk del workbuddy2api
rm -rf /etc/workbuddy2api          # 连同账号凭证一起删，谨慎
```

`conffiles` 保护 `/etc/config/workbuddy2api` 与 `/etc/workbuddy2api/config.default.json`，
卸载时这两项会保留，重新安装不会丢 UCI 设置。

---

## 8. 常见问题

**Q：`apk add` 报 `UNTRUSTED signature` / 拒绝安装（LuCI 上传也会这样）？**
A：公钥没装。把 Release 里的 `apk-key.pub` 放到 `/etc/apk/keys/` 再装；或临时加 `--allow-untrusted`。

**Q：`apk add` 报 `unsatisfiable constraints: libc`？**
A：固件不是 25.12 或包架构不对。先在路由器确认 `apk --print-arch` 输出 `aarch64_cortex-a53`。

**Q：装完 `workbuddy2api` 命令找不到 / 服务起不来？**
A：`/etc/init.d/workbuddy2api running` 看状态，`logread -e workbuddy2api | tail -20` 看原因；
二进制在 `/usr/bin/wb2api`。

**Q：`/healthz` 返回 503？**
A：账号池没有可用账号时就是 503，加账号后恢复 200。

**Q：LuCI 里看不到菜单？**
A：确认 23.05+，然后 `rm -f /tmp/luci-indexcache* && /etc/init.d/rpcd reload` 再刷新。

**Q：面板能开，接口 401？**
A：请求头 `Authorization: Bearer <api_key>`，key 在 `/etc/workbuddy2api/config.json`。

**Q：日志时间差 8 小时？**
A：时区没生效：`tr '\0' '\n' < /proc/$(pgrep -f '[w]b2api')/environ | grep TZ` 检查。

**Q：内存吃紧？**
A：调小 `pool.max_in_flight`（1~2）与 `pool.max_in_flight_global`（1），保持请求归档关闭。

---

## 9. 目录结构

```
openwrt-wb2api/
├── dist/                          # 2 个预编译 apk（主程序 + LuCI）+ SHA256SUMS.txt
├── prebuilt/                      # 1 个目标架构的二进制
├── .toolchain/                    # fetch-apk-tools.sh 下的 apk.static（不进仓库）
├── package/
│   ├── workbuddy2api/             # 主程序包
│   │   ├── Makefile
│   │   ├── files/                 # init / UCI 默认值 / 出厂配置 / uci-defaults / zoneinfo
│   │   ├── patches/               # 对上游源码的改动（同步后自动重打，见第 0 节）
│   │   └── src/                   # 上游源码 + vendor（离线编译）
│   └── luci-app-workbuddy2api/    # LuCI 界面包
│       ├── Makefile
│       └── root/                  # menu.d / acl.d / 四个视图
└── scripts/
    ├── target.env                 # 唯一出货目标：架构 / GOARCH / 包格式 / 固件基线
    ├── fetch-apk-tools.sh         # 取 apk-tools 3（打包 apk 必需）
    ├── build-apk.py               # apk 打包器（apk mkpkg + 配置保护记录）
    ├── build-ipk.py               # ipk 打包器（24.10 及更早 / TARGET_PKG=ipk 时用）
    ├── verify-apk.py / verify-ipk.py
    ├── verify-dist.sh             # 按 TARGET_PKG 分派校验
    ├── gen-default-config.py      # 从上游 config.example.json 生成出厂模板
    ├── update-readme-version.py   # 同步 README 顶部版本说明（同步链自动调用）
    ├── build-all.sh / .ps1        # 一键交叉编译 + 打包
    ├── deploy.py                  # SSH/SFTP 一键部署到路由器
    ├── probe-router.py            # 探测目标环境（架构 / 空间 / 已装版本）
    └── diag.py                    # 已安装服务的状态诊断
```

---

## 10. 说明

- 本项目只是上游 `workbuddy2api-panel` 的 OpenWrt 打包层，网关逻辑全部来自上游。
- 凭证以**明文**保存在 `auths/`（目录 700、配置文件 600）。7863 端口只对 LAN 开放，
  不要暴露到公网。

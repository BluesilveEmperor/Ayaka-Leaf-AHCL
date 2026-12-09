# Ayakaleaf 部署与发布指南

本指南面向两类读者：

- **发布者**：构建并上传 AHCL 应用包与服务栈（stack）分发包的维护者——看「一、发布物与网盘目录约定」与「二、版本对应说明」；
- **部署者**：在鸿蒙电脑上把 Ayakaleaf 服务栈跑起来的最终用户——看「三、部署操作」（引擎安装、共享文件夹、一条命令部署、双渠道获取 stack、三变体选择、局域网访问、远程协作、排障 FAQ）。

两部分的契约都由代码定义，文档只做陈述：清单字段以 `MyApplication/feature_ayakaleaf/src/main/ets/service/StackManifest.ets` 与 `MyApplication/entry/src/main/resources/rawfile/ayakaleaf/vm/agent.js` 的实际读取逻辑为准；发布目录以 `tools/ayakaleaf-stack/build-stack.sh` 与 `MyApplication/build-delivery.ps1` 的实际产物为准。

---

## 一、发布物与网盘目录约定

### 1.1 目录总览

一次完整发布在托管端的目录形态（`{version}` 为应用版本号，`{stackVersion}` 为服务栈版本号，两者独立演进）：

```
<托管根>/
├── AHCL-desktop-{version}.hap                # 应用交付包（desktop 产品 / 2in1）
├── AHCL-desktop-{version}.hap.sha256         # 交付校验（sha256sum -c 兼容）
└── ayakaleaf-stack/
    └── {stackVersion}/
        ├── full/                              # 三变体各一目录，结构同构
        │   ├── manifest.json                  # 分发清单（字段见 1.3）
        │   ├── manifest.json.sha256
        │   ├── ayakaleaf-stack-{stackVersion}-full.7z.001
        │   ├── ayakaleaf-stack-{stackVersion}-full.7z.001.sha256
        │   ├── ayakaleaf-stack-{stackVersion}-full.7z.002
        │   ├── ayakaleaf-stack-{stackVersion}-full.7z.002.sha256
        │   └── …
        ├── cn/                                # 中文排版精简集（同构）
        └── hs/                                # 高中九科覆盖（同构）
```

要点：

- **变体是目录的一部分**。同一 stackVersion 的三个变体互不兼容（TeX Live 集合不同），必须各自成目录。安装期有双向校验兜底（清单 `variant` 字段 ↔ 应用所选变体），但发布侧按目录分好是第一道防线。
- **分片与清单必须同目录**。应用按 `manifest.json` 里的 `baseUrl`（或制品级 `url` 直链）下载分片，改目录结构等于改协议。
- **stack 包不需要上传 `.hap`，`.hap` 也不依赖某个特定 stack 版本**——两者的版本对应是「要求」而非「绑定」，见第二节。

### 1.2 应用交付包（HAP）

由 `MyApplication/build-delivery.ps1` 产出（内部先调 `build-hap.ps1` 完成 desktop 产品构建）：

```
pwsh MyApplication/build-delivery.ps1
# 产物：MyApplication/artifacts/delivery/AHCL-desktop-2.0.0.hap（示例）
#       MyApplication/artifacts/delivery/AHCL-desktop-2.0.0.hap.sha256
```

- 文件名固定为 `AHCL-desktop-{version}.hap`，`{version}` 取 `AppScope/app.json5` 的 `versionName`（与代码内 `APP_VERSION` 同源）；
- `.sha256` 为 sha256sum 文本格式（`<哈希>␣␣<文件名>`），下载方可 `sha256sum -c AHCL-desktop-2.0.0.hap.sha256` 一条命令核对；
- 上传时保持 `.hap` 与 `.sha256` 同目录；
- 本机未配置签名证书（`build-profile.json5` 的 `signingConfigs` 留空待 DevEco 面板导入）时产物为未签名包，脚本会回退并告警——发布签名包需在构建机配置签名材料后重新构建。

### 1.3 stack 分发包

由 `tools/ayakaleaf-stack/build-stack.sh` 产出（在任意 Linux/引擎环境执行，三变体各构建一次）：

```
./build-stack.sh --source /path/to/stack-root --version 1.2.0 \
                 --variant full \
                 --base-url https://<托管根>/ayakaleaf-stack/1.2.0/full
```

产物清单（默认输出 `tools/ayakaleaf-stack/out/{version}/{variant}/`，整个目录原样上传到网盘对应位置）：

| 文件 | 说明 |
| --- | --- |
| `ayakaleaf-stack-{version}-{variant}.7z.001/.002/…` | 服务树压缩分片（7z 分卷，默认每片 200 MiB） |
| `*.sha256` | 每片一份 sha256sum 格式摘要，供人工核对 |
| `manifest.json` | 分发清单（见下） |
| `manifest.json.sha256` | 清单自身的摘要，防清单被篡改 |

`manifest.json` 字段（生成方 `build-stack.sh`，消费方 `StackManifest.ets` / `agent.js`，三处同步维护）：

| 字段 | 说明 |
| --- | --- |
| `schemaVersion` | 清单结构版本，当前 `1` |
| `stackVersion` | 服务栈版本号（与目录名一致） |
| `variant` | `full` / `cn` / `hs`（与目录名一致） |
| `minAmclVersion` | 要求的最低应用版本（见 2.2） |
| `baseUrl` | 分片下载根地址（由 `--base-url` 写入）；某制品需单独直链时在其 `artifacts` 条目加 `url` 覆盖（网盘直链与目录浏览地址不同源时用） |
| `chunks` | 分片文件名列表（按 `.001/.002` 递增） |
| `artifacts` | `[{ path, sha256, size, url? }]`——应用与 Agent 两侧都按它做 SHA256 校验 |
| `installedBytes` | 解包后预计占用字节数 |
| `changelog` | 逐条变更说明（升级页展示） |
| `components` | 关键二进制指纹：`pandoc` / `gitBridgeJar` / `jvm`（树内路径 + SHA256 + 字节数），安装后核对用 |

### 1.4 托管要求与上传规则

- **托管端要求**：任意可从鸿蒙电脑访问的 HTTP(S) 静态托管——对象存储、自建静态服务器、支持直链的网盘均可。判断标准只有一条：`manifest.json` 与每个分片都能以独立 URL 直接下载（不能是「点按钮跳转下载页」的形态）。
- **文件名不可改**：SHA256 与清单绑定、断点续传以文件名为键，重命名任何分片都会让校验与续传失效。
- **清单地址要稳定**：用户会把 `manifest.json` 的直链填进应用设置（见 2.2），地址变了老用户就检查不到新版本。用目录约定（`ayakaleaf-stack/{version}/{variant}/`）+ 稳定域名可以做到「版本升级只换目录名」。

---

## 二、版本对应说明

Ayakaleaf 的版本关系是**三线独立、两两互校**：应用版本（`update.json` 线）、stack 版本（`stackVersion`）、清单要求（`minAmclVersion`）。

### 2.1 应用自更新：`ahcl/update.json` 独立版本线

应用本体更新沿用 AHCL 自有 feed（`UpdateChecker`）：

- 主地址：`https://raw.githubusercontent.com/LZZLHY/amcl/main/ahcl/update.json`（GitHub Pages 镜像 `https://lzzlhy.github.io/amcl/ahcl/update.json` 兜底）；
- 2.0 起独立版本线：只读 `ahcl/` 前缀；仓库根的 `update.json` 属于已冻结的 1.x 旧线，互不影响；
- `update.json` 由发布脚本生成（`ahcl/` 目录），含 `versionCode`/`url`/`changelog` 等字段，发布新 HAP 时同步更新。

### 2.2 stack 对应用的要求：`minAmclVersion`（清单 → 应用）

清单声明「这个 stack 至少要什么版本的应用」（`build-stack.sh --min-amcl`，默认 `1.0.0`）。两处闸门：

- **应用侧**（下载/升级前）：`StackManifest.amclSatisfied()` 比较 `APP_VERSION` 与 `minAmclVersion`，不满足则拒绝下载并提示「先更新应用」；
- **场景**：新版 stack 依赖新版 Agent 接口时，把 `minAmclVersion` 提到对应应用版本，旧应用就会在下载前被拦下，而不是装出一个「起得来但控制不了」的栈。

用户侧配置入口：设置 → 升级 → **清单地址**（`upgrade.manifestUrl`，填网盘 `manifest.json` 直链；留空则升级页引导填写）。

### 2.3 已装 stack 对新包的识别：`stackVersion`（清单 → 引擎）

- 引擎侧安装根落有 `stack-version.json`（安装/升级时由 Agent 写入：`stackVersion` + `variant` + `installedAt` + `channel`），是「当前装的是什么」的唯一事实来源；
- 升级页比较清单 `stackVersion` 与已装版本（`StackManifest.compareVersion` 语义版本比较），相同则提示已是最新，更新则展示 changelog 与体积；
- 回退（`.prev`）与变体校验都以 `stack-version.json` 为准——发布侧只要保证「目录名 = 清单 `stackVersion` = 包内 `stack-version.json`」，三处一致即无歧义（`build-stack.sh` 已在打包时强制写入包内 `stack-version.json`，不依赖构建者手工维护）。

### 2.4 对应关系速查

| 关系 | 载体 | 校验时机 | 不满足的表现 |
| --- | --- | --- | --- |
| 应用 ↔ 新应用 | `ahcl/update.json` `versionCode` | 应用内「检查更新」 | 提示有新版本，前往下载 |
| stack → 应用 | 清单 `minAmclVersion` | 下载/升级前（应用侧） | 拒绝下载，提示先更新应用 |
| 新 stack → 已装 stack | 清单 `stackVersion` vs `stack-version.json` | 升级页检查更新 | 相同→已最新；更新→展示 changelog |
| 清单变体 ↔ 所选变体 | 清单 `variant` vs 设置 `stack.variant` | 安装/升级双向 | 中止安装并说明变体不符 |

---

## 三、部署操作（部署者视角）

整条部署链被压缩为「应用内引导 + 引擎内一条命令」：应用受沙箱限制只能写共享文件夹、不能代跑命令；引擎终端里的 `install.sh` 负责真正的安装动作。以下步骤与应用服务台的分步引导一致。

### 3.1 前提：鸿蒙电脑 + 融合开发引擎

- 设备：鸿蒙电脑（2in1 形态，aarch64）；
- 从应用市场安装「**融合开发引擎**」并启动——引擎内是 openEuler（glibc）环境，Ayakaleaf 服务栈（官方 arm64 Linux 二进制）全部跑在里面；
- 引擎未启动时应用状态为「引擎离线」并给出启动指引，属正常现象，不是故障。

### 3.2 共享文件夹

应用会在公共下载目录预创建共享文件夹，运行时路径为（应用内引导会直接展示）：

```
<公共Download>/com.overleaf.ahcl.huawei.com/ayakaleaf-share/
├── bootstrap/     # 应用写入的引导件：install.sh、agent.js、token、清单地址等
├── incoming/      # stack 包投放区（应用下载或用户手动放置）
└── backups/       # 备份导出区
```

在**引擎设置**中把共享文件夹指向它。两种共享层级均可（安装脚本按 `bootstrap/` 的实际位置自适应，选错一级不会导致整套部署失败）：

- 直接共享 `ayakaleaf-share` 本身 → 引擎内挂载为 `/mnt/linux_share`；
- 共享其父目录 `com.overleaf.ahcl.huawei.com` → 引擎内挂载为 `/mnt/linux_share/ayakaleaf-share`。

> 外层目录名是应用包名 `com.overleaf.ahcl.huawei.com`（机器契约：系统按 `Download/<包名>` 识别已安装应用），不要手工改名。

### 3.3 一条命令部署

在引擎终端执行（通常为 sudo 环境，脚本需要 root 安装系统依赖，非 root 会自动 sudo 重执行）：

```bash
bash /mnt/linux_share/bootstrap/install.sh             # 允许联网补系统依赖
bash /mnt/linux_share/bootstrap/install.sh --offline   # 系统依赖不联网（缺则报错）
```

脚本行为（幂等，重复执行不破坏已有部署与数据）：

1. 前置检查：共享文件夹与引导件完整、aarch64 架构、root 权限；
2. 安装系统依赖（nginx / p7zip / perl / ImageMagick / poppler-utils 等，`--offline` 时不联网、缺则明确报错）；
3. 磁盘空间预检（安装根 `/opt/ayakaleaf` 所在分区至少约 3 GiB 余量）；
4. 确保 Agent 运行时：优先用 stack 自带 node，其次系统 node，都没有时从 incoming/ 的 stack 包只解出 `runtime/`（鸡生蛋问题的三步解法）；
5. 启动 Host Agent（8317 端口，凭据来自 `bootstrap/agent-token`，应用是唯一可信来源）并触发 `/install` 任务，实时打印进度；
6. 配置开机自启（见排障 FAQ Q3「自启」）并注册命令行工具 `ayakaleaf {start|stop|restart|status|logs|backup}`。

安装完成后回到应用服务台点「启动服务」——Agent 通过共享文件夹的 `endpoint.json` 心跳（约 10 秒周期）让应用自动发现引擎并显示「已部署/在线」。

### 3.4 获取 stack：双渠道

stack 包（见 1.3）有两种进入引擎的方式，殊途同归——最终都落在共享文件夹 `incoming/`，由 Agent 统一校验（SHA256）与解压：

**在线渠道（推荐）**：在应用内填网盘清单地址（下载页/服务台引导填写），应用直接从托管端下载 `manifest.json` 与全部分片到 `incoming/`，带断点续传与逐制品 SHA256 校验；`manifest.json` 最后落盘，它的存在即代表「这批文件是齐的」。下载完成后执行 3.3 的安装命令。

**离线渠道**：无网/内网环境，在任意可联网机器上下载分片与 `manifest.json`（按 1.1 的目录取对应变体），连同清单一起复制进共享文件夹 `incoming/`——**文件名不可改**（校验与清单绑定）。之后同样执行安装命令（可加 `--offline` 跳过系统依赖联网安装）。

### 3.5 三变体选择

同一 stackVersion 提供三个变体，差异只在 TeX Live 宏包集合（`runtime`/`services` 服务层三变体一致）：

| 变体 | 定位 | 适合 |
| --- | --- | --- |
| `full` | 精选完整宏包集 | 论文/期刊等通用 LaTeX 写作，不确定时选它 |
| `cn` | 中文排版 + 常用宏包精简集 | 以中文排版为主的日常使用，体积更小 |
| `hs` | 高中九科覆盖 | 高中数学/物理/化学等竞赛与作业场景 |

- 在应用的变体选择（设置 → 服务栈变体）中**安装前**选定；
- 下载与安装期有双向校验：清单 `variant` 与所选变体不符会中止安装并说明——防止把 cn 的包装进选了 full 的客户端；
- 已装变体记录在安装根的 `stack-version.json`，服务台/设置页展示；
- 换变体 = 换包重装（下载对应变体后重新安装），项目数据（`data/`）不受影响。

### 3.6 局域网访问（US13）

默认**关闭**：nginx 只监听 VM 回环 + NAT 接口——设备本机可用，局域网其他人不可达。在设置 → 局域网访问打开后：

- nginx 监听切到 `0.0.0.0`，同一局域网内的设备可以用可分享地址（设置页展示，形如 `http://<NAT-IP>:8080`）访问工作台登录页；若该地址在你们的组网下不通，改用宿主机的局域网 IP 加同一端口；
- 保存即触发漂移重建（指纹含局域网开关，Agent 重渲染 nginx 配置并重启网关），无需重启引擎；
- **MCP 端点（:8090）不随此开关对局域网开放**（开放问题 8 定案）：它始终只绑 NAT 接口并要求 Bearer 令牌，局域网开关打开与否都不改变其暴露面；
- 关闭开关即回到仅本机绑定——队友正在编辑的内容不受影响，只是下次连接被拒。

### 3.7 远程协作与协作加入（US15 / US-K）

跨网络两台（及以上）设备互访工作台，由 Agent 在引擎内托管 EasyTier 官方 linux-aarch64 二进制（多源下载 + SHA256 先验，落安装根 `collab/easytier/`）完成组网；同一局域网互访不需要本节，用 3.6 局域网访问即可。

- **主机侧**（已部署的 2in1 设备）：服务台进入「远程协作」开启主机，应用生成邀请码（base31 + 校验位，随机数来自系统加密安全接口，可整段复制分享）。Agent 以 no_tun 模式组网，仅放行 nginx 端口白名单；成员数、节点与中继状态在面板实时刷新；
- **访客侧**：在协作页粘贴邀请码（支持从整段文本自动识别）加入——无需本地部署，手机 / 平板 / 电脑均可（非托管设备默认即协作加入模式）；加入后应用展示逐端口转发的访问地址列表（自动尝试直连，不通时走中继）；
- 访客加入依赖主机侧已开启主机；主机侧未就绪时加入入口置灰并说明原因；
- 停止协作即断开组网并清理转发，主机侧服务栈运行不受影响。

### 3.8 排障 FAQ

**Q1：安装时提示缺依赖 / 仓库连接失败（DNS 异常）**
引擎 DNS 配置异常时 `dnf install` 会失败。安装脚本内置公共 DNS 配置指引，按提示修复后重跑（幂等）。离线导入渠道不受 DNS 影响；系统依赖已齐备的机器加 `--offline` 也可绕开联网安装。

**Q2：共享文件夹相关失败（路径 / 属主）**
- 找不到 `/mnt/linux_share`：引擎设置里没有把共享文件夹指向 3.2 的目标目录，或引擎尚未挂载——确认设置后重跑；
- 提示「请在 AMCL 里重新执行部署以写入引导件」：`bootstrap/` 缺引导件，回应用服务台重新点「部署」；
- 文件为 root 属主导致应用写不进：共享文件夹内的文件属主应与引擎内执行安装的用户约定一致（安装以 root 执行属正常），不要在引擎内以其他用户手工 chown 共享根。

**Q3：重启引擎后服务没有自动起来（自启）**
引擎是否支持 systemd/rc.local 因环境而异，安装脚本做了双轨探测（systemd 服务单元 + rc.local），两条都不成立时**每次启动引擎后手动执行 `ayakaleaf start`** 即可。自启凭据读的是安装根 `/opt/ayakaleaf/etc/` 下的副本，不依赖开机瞬间可能未挂载的共享文件夹。

**Q4：引擎 IP 变了，应用还能连上吗（IP 变化）**
能。Agent 心跳持续刷新 `endpoint.json` 的 `ip` 字段，应用轮询（约 10 秒）自动重新发现当前地址，无需改任何配置。

**Q5：应用一直显示「引擎离线」**
先区分两种状态：`endpoint.json` 心跳超时 → 「引擎离线」（引擎没启动/共享文件夹没挂载，按指引先启动引擎）；心跳在但服务异常 → 「异常」（在服务台看进程列表与服务日志尾部，或引擎内 `ayakaleaf status` / `ayakaleaf logs web` 排查）。两侧凭据不一致也会表现成持续离线——重新执行应用内「部署」再重跑安装命令可对齐。

**Q6：升级应用后，编辑器符号面板拓展（763 符号）没有出现**
符号面板补丁（`symbol-patch.js`）属于 `bootstrap/` 引导件，由 Agent 在每次启动 web 服务前执行。旧部署的引导件里没有该文件时，Agent 会**跳过补丁并打印告警**（不阻断服务）。解决：升级应用后在服务台重新执行一次「部署」刷新引导件，再重启服务即可。


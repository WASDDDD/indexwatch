# IndexWatch（索引监视）

一个在 iOS 设备上实时查看 Spotlight 索引状态的工具，利用 [lostfnm/hotd0g](https://github.com/lostfnm/hotd0g) 的沙箱逃逸链接入 `/private/var/mobile/Library`，直接读取 `spotlight_heartbeat*.plist`，并把原本只能靠人工翻文件才能看到的数据做成可轮询、可绘图、可告警的仪表盘。

![icon](IndexWatch/Assets.xcassets/AppIcon.appiconset/icon-1024.png)

## 它解决什么

`spotlight_heartbeat_last.plist` 里有 `fileindexerd` 的全量计数，但系统不提供任何界面。重启、重建、节流、合并停滞这些状态只藏在字段变化里。IndexWatch 做的事情是把这份快照变成连续读数：

- 每 0.5–10 秒轮询心跳文件（可调），文件写入瞬间重新解析并计算差分
- 时间类字段（合并、同步、脏状态打开）在心跳未刷新的间隙里继续走动，显示的是“此刻”的时长
- 队列进度、积压、处理速率、预计清空时间
- 多索引分区（`index_c`、`index_priority` 及其他自动发现的前缀）可切换查看
- 趋势折线、变化事件流、阈值告警（本地通知）
- CrashReporter 里的 `fileindexerd` 磁盘写入报告、`JetsamEvent` 报告可直接在应用里看摘要与原文

## 界面

四个标签页。

| 标签 | 内容 |
|---|---|
| 监控 | 状态横幅、四个统计卡（Docids / 索引体积 / 队列积压 / 上次合并结束）、队列进度条、合并与同步、节流与进程、趋势图、目录活动、变化事件 |
| 报告 | CrashReporter 报告列表与详情，解析写入量、时长、平均速率、阈值、动作、PID 等字段 |
| 干预 | 三个模式。索引：重建索引、清理队列日志、备份与还原。积压文件：从索引文件提取路径并在磁盘上批量删除。监控控制：暂停轮询、建立基线、手动路径、进程信号、心跳备份、诊断导出 |
| 接入 | hotd0g 接入步骤与结果、候选心跳文件列表、轮询与告警设置、完整 shim 日志 |

## 接入流程

应用启动后自动尝试以下路线，每一步的结果都会显示在界面和日志里。

1. `hd_connect()` 连接 `com.apple.siri.VoiceShortcuts.xpc`，用 `getVoiceShortcutsWithCompletion:` 做存活探测
2. `hd_grant(Library)` 走 `resolveBookmarkData:` 取沙箱扩展
3. `hd_find_inode(Library)` 用 `fsgetpath` 顺序扫 inode 号定位 Library 的 inode，再走 `hd_fid_grant_ino`（LocalStorage `fid=<inode>` 命名空间）
4. `hd_inode_sweep` 整卷扫描后 `hd_fid_grant`
5. `hd_photos_grant` 走到 Containers 的备用通道（诊断用）

拿到 Library 后自动发现心跳文件。优先扫描 `/private/var/mobile/Library/CoreSpotlight`、`Metadata/CoreSpotlight`、`Spotlight`、`Metadata`、`Caches/com.apple.spotlight`，找不到再做一次受限深度遍历。所有文件名里带 `heartbeat` 的普通文件都会列入候选，默认选最近修改的一份。

## 手动干预

「干预」页顶部分为三个模式：索引、积压文件、监控控制。监控页工具栏也有暂停/继续和立即刷新按钮。

### 索引

**手动启动系统流程**（卡片位于本模式顶部）

- **启动索引流程**。通过 `fileindexerd` 的私有 XPC（`FileIndexerDaemon.FileIndexerProtocol`）先调 `getRootIDsWithCompletionHandler:` 拿扫描根目录，再对每个根调 `startScanFor:completionHandler:`（iOS 27 协议）。iOS 26 协议自动回退到 `getRootsWithCompletionHandler:` + `startScanWithCompletionHandler:`
- **启动删除清理**。先 `queueScanFor:` 再 `startScanFor:`，删除 GC（清理磁盘上已不存在的索引项）随扫描启动一起执行
- **丢弃索引状态**。发一条 Darwin 通知 `com.apple.fileIndexer.indexDrop`（名字取自 `fileindexerd` 二进制字符串）
- 服务名从 `/System/Library/LaunchDaemons/com.apple.fileindexerd.plist` 与 `/System/Library/xpc/launchd.plist` 现场读取，另有一组候选名兜底。每次触发都会在「触发诊断」卡片里列出：找到了哪些服务名、哪个服务响应、协议版本、扫描根列表、每个调用的成功或错误（包括沙盒拒绝 mach-lookup 的原始错误）

**索引干预**

自动定位当前心跳所在目录以及 `CoreSpotlight`、`Metadata/CoreSpotlight`、`Spotlight` 等位置下的索引存储目录、队列/日志文件与心跳文件，按类别列出并统计体积和文件数。

- **重建索引**。把识别到的索引存储目录整目录重命名为 `原名.indexwatch-bak-时间戳`，系统之后会当作索引不存在并从头重建。确认框会列出将要改名的目录，嵌套目录会自动合并为最外层一项
- **清理队列日志**。把名称含 journal、updates、pending、delete、tombstone 或 `.log` 的文件备份移走，入队与处理计数会重新开始
- 每个位置右侧菜单可单独「备份改名」，普通文件还可「删除文件」
- **可还原的备份**。扫描范围内带 `.indexwatch-bak-` 的条目会列出来，一键改回原名，原路径已存在时拒绝覆盖

### 积压文件

从心跳所在目录及索引存储里的普通文件中提取 `/private/var/mobile` 路径（按 UTF-8 字符串扫描，上限 64 MB，单文件 12 MB），逐个检查磁盘上是否仍然存在，然后列出结果。

- 结果按“仍存在优先、文件优先、体积从大到小”排序，显示体积、修改时间与来源文件
- 点击条目勾选（只允许勾选仍存在的普通文件），支持全选可删、清空选择、复制选中路径
- **删除选中**。直接 `unlink` 删除勾选的文件，二次确认里写明数量、合计体积和前几条路径
- **备份移走**。改为重命名备份，列在「本次会话的备份」里可还原
- 已不在磁盘上的条目不能删除，这类删除积压需要等系统处理完删除队列，或到「索引」模式重置

### 监控控制

- 暂停轮询、立即刷新、重新扫描候选、建立新基线
- 手动指定心跳文件路径，支持 `/var/...` 写法并自动规范为 `/private/var/...`
- 读取心跳里的 PID 做 `kill(pid, 0)` 存活探测，可发送 `SIGTERM` 请求系统重启 `fileindexerd`
- 备份并移走当前心跳文件
- 生成 JSON 诊断包并通过系统分享面板导出

所有破坏性动作先弹确认框，写明目标与后果。改名保留原数据，删除不可从 App 内恢复。

## 指标说明

| 字段 | 含义 |
|---|---|
| `num_docids` / `size_bytes` / `num_file` | 该索引当前文档数、索引体积、文件数 |
| `num_index_gen_non_compacted` | 尚未压缩的分代数，持续增长说明 merge 没跑 |
| `time_since_merge_end` | 距离上一次合并结束的秒数 |
| `time_since_merge_start` | 距离上一次合并开始的秒数。小于 `merge_end` 时表示合并正在进行 |
| `time_since_sync_end` | 距离上一次同步结束的秒数 |
| `time_since_last_open_dirty` | 索引以脏状态打开后经过的秒数，与进程会话重启相关 |
| `count_{add,update,delete}_journaled` | 本会话累计入队条数 |
| `count_{add,update,delete}_processed` | 本会话累计处理条数 |
| `duration_memory_throttle_seconds` | 本轮累计被内存节流的秒数 |
| `count_memory_throttle` / `count_thermal_throttle` | 节流触发次数 |
| `time_since_last_heartbeat` | 这份快照距上一份心跳的秒数，即心跳间隔 |
| `time_since_launch_1` | 进程已运行秒数 |
| `pid` | `fileindexerd` 进程号 |

字段按前缀拆成多个分区。任何以 `_num_docids` 结尾的键都会被识别为一个分区，未知后缀原样保留在“其他原始字段”里，方便系统版本改字段名时仍能看到原值。

### 派生量

- 积压 = `journaled - processed`（下限 0）。`journaled` 变小视为计数重置，事件流会记录
- 处理速率 = 两份相邻心跳之间 `processed` 的增量除以时间差，仅当计数器未重置时计算
- 预计清空时间 = 积压除以速率
- 合并状态：`merge_start` 计时小于 `merge_end` 计时视为合并中
- 上次合并历时 = `merge_start - merge_end`（未在合并时）
- 状态横幅取以下优先级：被节流（内存节流 > 30 秒）、合并中、合并停滞（超过阈值小时且分代超过阈值）、重建中（积压 > 500 或分代 > 4）、空闲

### 默认告警阈值

| 项目 | 默认值 |
|---|---|
| 合并停滞 | 12 小时 |
| 未压缩分代 | 10 代 |
| 删除积压 | 5,000 条 |
| 内存节流 | 60 秒 |
| 热节流 | 大于 0 次 |

均可在线调整。阈值首次进入触发状态时发一条本地通知，状态消失后重新武装。

## 关于心跳刷新频率

`spotlight_heartbeat_last.plist` 由 `fileindexerd` 按自己的节奏写入，实测间隔可以从几分钟到数小时。文件不变的时候：

- 队列、docids、体积这些计数保持不变，这是系统的真实状态
- 合并、同步、脏打开、进程运行时长这些时间量会按当前时刻继续累加
- “目录活动（近似）”每约 6 秒统计一次心跳文件所在目录的顶层文件总和，用体积变化速率填补心跳间隔里的空白

如果要更快看到变化，把轮询间隔调到 0.5 秒并保持应用在前台。应用进入后台时会申请一段后台任务继续轮询，时间用尽后由系统挂起。

## 安装

Release 页面提供未签名 IPA（`IndexWatch-unsigned.ipa`）。

- Bundle ID：`com.wasdddd.indexwatch`
- 最低系统：iOS 17.0
- 架构：arm64
- 用自己的证书或自签工具签名后安装

源码里的 hotd0g 链面向 iOS 15.0–27.3 (RC)。系统修复该漏洞后，接入步骤会停在对应环节并给出失败原因。

## 构建

需要 Xcode 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project IndexWatch.xcodeproj -scheme IndexWatch -configuration Release \
  -sdk iphoneos -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

GitHub Actions 工作流在 `.github/workflows/ios.yml`。推送到 `main` 会自动构建、打包 `out/IndexWatch-unsigned.ipa` 并更新 `latest` Release。

## 目录

```
project.yml                 XcodeGen 工程定义
IndexWatch/
  Hotd0gShim.h / .m         upstream hotd0g shim，另加 hd_find_inode、hd_fid_grant_ino
  Bridging-Header.h
  IndexWatchApp.swift       App 入口与通知代理
  ShimBridge.swift          shim 返回值的安全转换
  Heartbeat.swift           心跳 plist 解析、分区模型
  AccessManager.swift       接入链、发现、目录统计、报告列目录
  Interventions.swift       手动干预底层操作（列目录、备份改名、还原、删除、进程信号）
  FIXPCShim.h / .m          fileindexerd XPC 客户端（服务发现、协议 26/27 探测、startScan 触发）
  SystemTrigger.swift       XPC 触发流程编排与诊断文本
  IndexTools.swift          索引位置定位、体积统计、积压路径提取
  MonitorModel.swift        轮询、差分、速率、告警、趋势、暂停/基线/诊断导出
  Reports.swift             .ips 解析
  Theme.swift               颜色与格式化
  TrendChart.swift          Canvas 折线图
  DashboardView.swift       监控页
  ReportsView.swift         报告页
  InterveneView.swift       干预页
  AccessView.swift          接入与设置页
```

## 已知限制

- 心跳字段名随系统版本变化，解析器做了后缀匹配和模糊识别，但遇到全新命名时只能显示在“其他原始字段”里
- 心跳文件刷新不频繁，连续读数的“实时性”取决于系统何时写文件
- Library 之外（例如 `/private/var/db`）的路径不在 hotd0g 授权范围内
- 报告摘要按字段名启发式提取，不同系统版本的 `.ips` 结构可能不同，原文始终完整保留
- 设备上没有用户证书时只能得到未签名 IPA
- 手动干预里的进程信号与删除操作受沙盒限制，失败时页面会显示系统返回的 errno
- 积压路径靠扫描索引二进制文件里的可读字符串提取，系统若用相对路径、哈希或压缩格式保存队列，扫描结果会为空或不全
- 「启动索引流程 / 启动删除清理」依赖私有 XPC，能否连上取决于 App 沙盒是否放行 mach-lookup 以及系统版本的协议，失败时诊断卡片里会显示具体错误

## Rust 核心（rust/indexwatch-core）

监控页的解析、派生指标和「体检」告警由 Rust crate `rust/indexwatch-core` 负责，Swift 只做界面和 hotd0g 授权。crate 是从交接文档《Spotlight 索引进度看板（indexwatch）》的参考实现移植来的，自带 13 项验收测试，同一份代码也能编译成命令行工具。

C FFI（`IndexWatch/IndexWatchRust.h` → `src/ffi.rs`）：

| 函数 | 作用 |
|---|---|
| `iw_parse(path)` | 解析心跳 plist（XML 或 binary），返回文档里的 `snapshot`（六个索引实例的 docids/体积/队列/merge/节流等）以及 `raw_numbers` / `raw_texts` 原始字段 |
| `iw_alerts(path, prev_state, now)` | 按文档规则生成 CRIT / WARN / INFO / OK 告警列表 |
| `iw_pipeline()` | 读 `spotlightknowledged.pipeline.plist` 与 `spotlightknowledge.plist`，返回 embedding 面板 |
| `iw_run(argv_json)` | 进程内运行 CLI，返回 `{code, stdout, stderr}` |
| `iw_version()` / `iw_free(p)` | 版本与释放字符串 |

监控页新增三张卡片：

- **体检**：Rust 规则告警（merge >24h CRIT / >6h WARN、非压缩代 ≥20 CRIT / ≥8 WARN、删除队列停摆、内存节流、docids 激增、积压扩大、计数器回退、磁盘吃紧、心跳过期等），带处置提示。上次快照保存在 Documents/indexwatch_doc_prev.json 供下次对比
- **全部索引实例**：`index_c / index_priority / index_a / index_b / index_cx / index_mail` 的 docids、体积、文件数、未压缩代与 merge 间隔
- **Pipeline / Knowledge**：Embedding 启用时间、无结果已处理数、待重捐 bundle 数与非零项、模型与图版本、各 App 的 embedding 轮次

构建时 `.github/workflows/ios.yml` 先跑 `cargo test`（macOS 宿主），再交叉编译 `aarch64-apple-ios` 静态库并链接进 App。

## 许可与致谢

本项目以 GPLv3 发布，是 hotd0g 的衍生作品。

- 沙箱逃逸链来自 Simon Münch（lostfnm）的 [hotd0g](https://github.com/lostfnm/hotd0g)，`Hotd0gShim.h`、`Hotd0gShim.m` 保留原版权声明。新增的三处内容是 `hd_find_inode`、`hd_fid_grant_ino` 的实现，以及头文件中 `hd_inode_sweep`、`hd_find_inode`、`hd_fid_grant_ino` 的声明
- 界面、解析、监控逻辑为本项目新增

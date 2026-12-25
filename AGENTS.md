# AGENTS.md

# 代码
- 小Bug修复不要进行回归测试，只有新功能设计时或代码重构时才进行回归测试。临时回归测试用完就删。
- 如果发现任何测试代码混入 Git，立即将其删除；禁止将测试代码提交到 Git。
- 未经用户明确授权，禁止新增、修改、删除或重命名任何 README 和 文档
- 若在temp目录创建文件记得及时清理
- 界面相关代码优先模仿Piliplus，减少独创风格
- 禁止私自修改编译产物位置。临时文件放Temp文件夹，及时处理旧的备份文件
- 禁止将源码打包入产物
- 禁止私自添加影响应用兼容性的设置(如添加额外校验字段)
- 写代码前必须思考：这么写用户体验是否更好？这个界面设计是否符合常识，是否美观？这么写是否符合正常程序设计逻辑？行业内类似程序的代码是如何实现的？
- 如果UI中一个地方可以不添加文案，那么就不要添加文案。如果一个文案能更简短，那就不要写太长
- UI中禁止出现技术细节：应用是给用户用的，而用户只需要看懂一个功能怎么用就行
- 若用户提出的要求有可以完善的地方主动进行汇报
- 任务执行前必须汇报计划，执行中若需要增加/修改/删除(包括设计功能的依赖项，修复顺手发现的漏洞，采取妥协方案，遇到网络或系统错误等)必须汇报，必要时Ask用户(若回答超时则默认执行)。
- 当为应用程序设计一个常见功能时，优先上Github搜索大项目的设计，避免出现设计缺陷。查看其他项目代码时将其Clone到本地
- 执行任务结束后主动提出下一步推荐操作
- 更新日志保存简洁，如：修复检验问题导致的备份导入失败。不要把技术细节长篇大论写入任何文档
- 开源项目优先访问其中国镜像站，若出现网络波动(常见握手失败，连接重置)重试即可。
- 若项目设计中安装了新工具，立即将其配置到系统PATH中，避免其他时候重复下载。
- 若任务足够简单，不要创建子智能体
- 任务完成后提交代码(包含用户进行的更改)

# 提交

- 提交与推送仅面向用户仓库 `ppanphper/XMPlus`，执行前核对 `origin` 地址。
- 针对 issue 提出的问题进行修复时，commit 标题必须包含对应的 `#编号`。
- 处理结束后必须关闭对应 issue，无论是否修复成功；如实说明处理结果与验证状态。
- 完成一项任务后立即提交推送，以与其他人完成工作同步
- 开发时基于dev分支，发行新版时将dev合并入main
- 若处理PR，将其目标分支修改为dev后合并

# 复用位置

新增文件、函数、依赖前先在下列位置确认没有同等能力，只是给已有逻辑换个名字的包装不加：
- 喜马拉雅接口：普通接口先找所属的 `lib/api/xmly_*.dart` 业务类和 `lib/api/xmly_client.dart` 的 `XmlyClient.request`（统一处理签名、账号凭据和重试）。新增路径要先核对 `XmlyClient._endpoint` 的地址白名单和 `request` 里的签名条件，否则请求会被拒。短信登录沿用 `lib/api/xmly_login.dart` 的 `XmlyLogin`，它直接持有 Dio。
- 网络重试和请求日志：`lib/services/network_retry.dart`、`lib/services/http_log_attempt.dart`。
- 持久化：状态存 `lib/storage/app_storage.dart`，密钥存 `lib/storage/credential_store.dart`（实现在 `flutter_credential_store.dart`），备份导入导出在 `lib/storage/config_archive.dart`。
- 路径和目录选择：`lib/services/file_paths.dart`、`lib/services/download_paths.dart`、`lib/services/platform_files.dart`。
- 原生通道：`lib/services/android_platform.dart`、`lib/services/ios_platform.dart`。
- 全局服务和状态：页面通过 `lib/services/app_runtime.dart` 的 `AppRuntime` 拿到各服务，状态用 `ChangeNotifier` 加 `ListenableBuilder`；GetX 只用了 `lib/app.dart` 的 `GetMaterialApp`。
- 通用组件和主题：`lib/common/widgets/`（确认框 `confirmation_dialog.dart`、面板 `local_panel.dart`、标题栏 `app_header.dart` 等）、`lib/common/theme.dart`。
- 依赖方向：`lib/pages` 可引用其余各层；`lib/api`、`lib/services`、`lib/storage` 之间已有互相引用，但都不引用 `lib/pages` 和 `lib/common`；`lib/models` 的跨层引用只有 `services/app_log.dart`，同层模型可以互相复用。

# 用例

- 获准编写临时用例时，每个用例对应一条可观察的行为，能说出它独有的失败场景；完全重复的场景只留一个，只有输入不同时才合并成参数化。
- 多层接力才能完成的行为，用例要走到真实的入口，只测一个内部函数的返回值不算覆盖。
- 将来获准入库的用例，改动已有断言、跳过规则和测试入口时，在 PR 描述里单列原因。

# 检查命令

用 Flutter 3.47.9 或更新版本（`pubspec.yaml` 的下限），先跑 `flutter pub get --enforce-lockfile`。
- lint：`dart analyze lib`。`analysis_options.yaml` 没有接入 lints 包，只有分析器默认规则。
- 方法追踪：`dart --disable-dart-dev --packages=.dart_tool/package_config.json tool/check_method_trace.dart`，脚本须退出成功（缺失、重复和解析错误都会失败）。`lib/` 下的函数和闭包（脚本里列出的豁免除外）首句须是 `AppLog.instance.trace('<文件>::<所属符号>')`，闭包按所属函数和序号记为 `.closure#n`，标识以脚本报出的为准，不要照搬相邻代码的字符串；CI 和 `tool/build_ios.sh` 都会因此拦下。
- 格式：`dart format` 在主分支上尚未统一，暂不作为检查项。改动的代码沿用所在文件现有排版，不整文件格式化。
- 测试：暂缺，仓库没有 `test` 目录，`.gitignore` 忽略了 `/test/`。
- CI：PR 触发 `.github/workflows/ios.yml`（lint、方法追踪、iOS 构建）；`.github/workflows/android.yml` 在本仓库的 Actions 里已停用。

# 流水线（主人 2026-12-25 授权）

本项目已开放流水线。主人只下需求、只决定发布。走流水线时，技术问题交主控，执行者负责送审，主控负责合入 `dev`；发布必须有主人的明确确认，没有答复就继续等，不适用上面的超时默认执行。

- 开工前：先向主控复述需求、做法和验证方式，确认后再动手。
- 执行者：修复方案、要动的文件和验证方式自行决定。在独立工作区提交、推送任务分支并建 PR，跟到可以合并。
- 测试：本项目现有规则禁止把测试代码提交到 Git，回归用例是否入库由主人另定，在此之前靠 analyze、方法追踪检查和交叉复核把关。
- PR 描述列出新增的文件、函数、依赖和用例各解决什么问题。
- 复核与合并：小改动（改动少、逻辑集中，结果能由 lint、测试或截图直接判定，如字号、颜色、文案）由执行者自己跑程序检查和视觉验证，主控（呆瓜）核对证据后合并。其余改动由另一家模型在新会话里独立复核，主控在复核通过后合并。复核按需求和实际效果判断，旧行为和旧断言在新做法更好时可以改，改了什么在 PR 描述里写明。
- 发布：本机 iOS 发布脚本、推送 `v*` 标签触发的 `.github/workflows/android.yml` 发布任务、`.github/workflows/native-media.yml`、`tool/upload_sentry_symbols.dart`、`pubspec.yaml` 版本号，以及任何上传、涨版本号的动作，只在主人确认发布后执行。带上传的构建模式（`.github/workflows/android.yml` 启用后手动运行可上传符号和产物；Windows 构建及 Android 非 debug 构建在开启符号上传且凭据齐备时可上传符号）和用参数抬高版本号、构建号（如 `tool/build_ios.sh --build-name/--build-number`）都算发布动作；普通本地构建仍可用于验证。

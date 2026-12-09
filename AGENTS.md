# HeinPlay 项目规则（AGENTS.md）

> 本文件是 **HeinPlay 项目**的工作规则，等同于「agent 在本项目开工前必须知道的全部硬约束」。
> 取代原 `plan/worklogs/README.md`（该文件已删除，历史索引迁至 `plan/worklogs/INDEX.md`）。
> **全局规则**（回复语言、镜像优先级、脱敏、重启权限、凭据存放等）见 `~/.dsh/AGENTS.md`，本文件只写项目专属部分。
> 事实核实日期：**2026-12-02**。本文件内的路径、版本、后端默认项均已逐条核对当前磁盘与代码。

---

## 一、仓库结构

`/workspace/code/HeinPlay` 由 **3 个平级独立 Flutter 工程 + 1 个内核仓（符号链接）** 构成。
三者**各自独立 pubspec / 工具链 / 构建脚本**，不存在「主工程包含子工程」的含入关系。

| 目录 | 性质 | 工具链 | 目标平台 | 播放后端（默认 → 备选） |
|---|---|---|---|---|
| `hain_tv/` | 主工程 | Flutter **3.47.5**（`/opt/team/tool-deps/sdks/flutter-3.47.5`），`sdk: ^3.12.0` | Android TV / Mobile、Linux AppImage、Windows | Android：**exo → mpv**；Windows：**mpv → vlc**；Linux：**mpv**（仅此一） |
| `hain_tv_legacy/` | tvLegacy 独立工程 | **必须 Flutter 3.32.8**（`/opt/team/tool-deps/sdks/flutter-3.32.8`），`sdk: '>=3.8.0 <4.0.0'` | Android TV 低版本（**Android 5.0 / API 21 起**） | **mpv 唯一后端**（自编译壳 + 官方内核） |
| `hain_tv_ohos/` | 鸿蒙独立工程 | **flutter_flutter-oh-3.41.10**（Dart 3.11.5），`sdk: ^3.11.0` | HarmonyOS NEXT | **avplayer（默认）→ mpv** |
| `HeinPlayMPV` | **符号链接** → `../HeinPlayMPV` | — | mpv 内核唯一真源（独立仓库） | 见第五节 |

> - **Web 版已废弃**（用户 2026-09-27）：`hain_tv/web/` 仅留历史代码，不构建。
> - `steamos-covers/` 是掌机封面素材；`hain_tv/third_party/` 是桌面构建的 mpv/ffmpeg 落地目录（**不入 git**）。
> - `plan/` 已在根 `.gitignore` 第 3 行被忽略 ⇒ 工作日志不会进 git、不会推 GitHub。

### 版本号（当前 1.4.1+25，三处一致）

| 文件 | 值 |
|---|---|
| `hain_tv/pubspec.yaml` `version:` | `1.4.1+25` |
| `hain_tv_legacy/pubspec.yaml` `version:` | `1.4.1+25` |
| `hain_tv_ohos/pubspec.yaml` `version:` | `1.4.1+25` |
| `hain_tv_ohos/ohos/AppScope/app.json5` | `versionCode: 25` / `versionName: "1.4.1"` |
| 鸿蒙包名 | `com.heinplay.hain_tv_ohos` |

---

## 二、Git 操作（硬性）

- **`git push` / 提交 / 发版 / 打 tag，必须用户明确通知或同意后执行**，agent 不得主动发起。
- **回滚同理**：`git checkout` / `reset` / `revert` / `restore` / `clean` / `stash drop` 一律先说明
  影响范围与备选方案，等用户确认，禁止先斩后奏。
- ⚠️ **禁止用 git 判断「本轮改了什么」**：本仓库 HEAD 长期落后于工作区实际状态，
  `git checkout -- <目录>` 会把工作区打回远古状态（历史事故：曾一次性还原整个 legacy 工程
  的 Dart 改动与 34 个多平台文件）。
  **排查改动批次一律看文件 mtime**，不用 git diff 推断范围。
- 撤销格式化等批量改动时**不得**回滚整目录；只对本次改动的文件执行 `dart format <file>`。

---

## 三、版本号与发版（硬性）

- **不得擅自提升版本号**。`pubspec.yaml` 的 `version:` 与 `app.json5` 的 `versionCode`/`versionName`
  只有在用户明确要求发版（或明确同意提升）时才可改动。
- 整改、功能调整、文档更新等普通改动**一律沿用当前版本号**，哪怕改动很大。
- 理由：版本号是发布口径，决定应用市场审核与已装机应用的升级路径；擅自提升等于事实发版，
  还会污染 README / CHANGELOG 的产物名。
- 若判断「重提审核必须提升 versionCode」，**先向用户确认**再动手。
- 历史事故：曾把 `1.4.1+25` 擅自提升为 `1.4.2+26`（已回退）；曾把版本改成 `1.4.1+26`
  导致系统判降级、覆盖安装被拒。

---

## 四、构建环境

### 4.1 容器内构建 Android APK —— 5 个必需环境变量，缺一不可

```bash
export PATH=/opt/team/tool-deps/sdks/flutter-3.47.5/bin:$PATH   # 主工程 3.47.5
export PUB_CACHE=/opt/team/tool-deps/cache/pub-cache
export ANDROID_HOME=/opt/team/tool-deps/android-sdk
export ANDROID_SDK_ROOT=/opt/team/tool-deps/android-sdk
export JAVA_HOME=/opt/team/tool-deps/jdk/jdk-17.0.20.1+1
export GRADLE_USER_HOME=/opt/team/tool-deps/cache/gradle-home    # ← 最易漏
```

- **`GRADLE_USER_HOME` 是防记忆漂移的关键**：工程 gradle 文件写的是裸 `google()`/`mavenCentral()`
  （直连，境内不可用），镜像靠 `$GRADLE_USER_HOME/init.d/` 下的 `mirror.init.gradle.kts` /
  `gradle-mirror.init.gradle.kts`（源自 `/opt/team/tool-deps/scripts/gradle-mirror.init.gradle.kts`）
  **改写仓库 URL** 实现。
- **不要往工程 gradle 里加 aliyun 仓库**：Flutter 的 `flutter_tools/gradle/settings.gradle.kts`
  设了 `repositoriesMode.set(FAIL_ON_PROJECT_REPOS)`，新增仓库直接 BUILD FAILED。
- 缺 `GRADLE_USER_HOME` → `Could not get resource 'https://dl.google.com/...pom'`；
  缺 `JAVA_HOME` → `ERROR: JAVA_HOME is not set`。
- 主工程推荐直接 `source hain_tv/scripts/env_team.sh`（已封装以上变量）。

### 4.2 tvLegacy：工具链是常驻配置，不是「临时切换」

- **必须用 Flutter 3.32.8**。3.35 起引擎 `minSdk` 提到 24，会引入 `getifaddrs@LIBC_N` 符号 ——
  该符号在 Android 5.0（API 21）的 libc 中不存在，一加载即崩。tvLegacy 的立项目标就是覆盖
  Android 5.0，用高版本 SDK 构建等于直接废掉这个工程。
- 实证（2026-12-02 核对）：3.47.5 引擎 `libflutter.so` 含 `getifaddrs` **1** 处，3.32.8 **0** 处。
- **自查判据**（用交付产物验，不用推理）：
  ```bash
  llvm-readelf --dyn-syms lib/arm64-v8a/libflutter.so | grep -c getifaddrs   # 必须为 0
  ```
  当前交付的 `heinplay-1.4.1-tvLegacy.apk` 实测 **0**（arm64-v8a 与 armeabi-v7a 均为 0）。
- 两条构建路径都必须落到 3.32.8：
  - Linux 容器：`source hain_tv_legacy/scripts/env_team.sh`（脚本内 `FLUTTER_SDK` 已钉 3.32.8）
  - Windows：`hain_tv_legacy/scripts/build_tvlegacy.ps1`（校验 3.32.x，否则告警，并自动同步 local.properties）
- ⚠️ `hain_tv_legacy/android/local.properties` **不入 git**（`hain_tv_legacy/android/.gitignore` 第 6 行），
  内容会被「用哪个 SDK 构建」覆盖。**任何时候都不得把它指向 3.47.5**；
  历史事故：agent 曾把 3.32.8「还原」为 3.47.5，被用户当场纠正。
- tvLegacy 的 `android/gradle.properties` 里 `org.gradle.java.home=D:/heinplay-legacy/jdk-21.0.2`
  是**用户的 Windows 配置，刻意保留**，Linux 侧**不得改这个文件**，只用 `env_team.sh` 里的
  `GRADLE_OPTS="-Dorg.gradle.java.home=..."` 覆盖。

### 4.3 鸿蒙（HarmonyOS NEXT）

- 工具链统一在 `/opt/team/tool-deps/ohos`：`flutter_flutter-oh-3.41.10` + `ohos-sdk-6.1.0` +
  `ohos-sdk-26.0.0` + `command-line-tools`。
- 环境脚本：`hain_tv_ohos/scripts/env_ohos_linux.sh`（幂等；含 `screen_brightness_ohos` 的
  `@ohos/flutter_ohos` 依赖补丁，**同时覆盖两个 PUB_CACHE**，用 `cp -r` 复制实体目录 ——
  软链会与 `file:` 依赖冲突导致插件找不到）。
- 构建入口：
  ```bash
  bash hain_tv/scripts/build_android_ohos_all.sh ohos    # hap + app
  # 等价于：
  cd hain_tv_ohos && source scripts/env_ohos_linux.sh \
    && flutter build hap --release -t lib/main_ohos.dart
  ```
- 产物：`ohos/entry/build/default/outputs/default/entry-default-signed.hap`、
  `ohos/build/outputs/default/ohos-default-signed.app`。
- 鸿蒙 mpv 内核**只能本地构建**（鸿蒙 SDK 不上云），落地在
  `hain_tv_ohos/ohos/mpv_arkts/libs/arm64-v8a/`（`.gitignore` 已排除该目录）。
  当前磁盘：`libmpv.so` = **38,700,072 B**（2026-10-29 17:56，硬解版）。
- 签名：华为 AGC 正式签名，材料在 `ohos/signature/release/`
  （`heinplay-release.{cer,p7b,p12}`，别名 `heinplay release`）；
  `build-profile.json5` 的 `signingConfigs` 已指向它；
  切换用 `bash scripts/use_release_signature.sh`。
  ⚠️ **`heinplay-release.p12` 丢失后将永远无法更新已上架应用**，须离线多地备份。
- 环境陷阱：`GIT_CONFIG_COUNT=2` 会报 `missing config key GIT_CONFIG_KEY_0`，
  须 `unset GIT_CONFIG_COUNT GIT_CONFIG_VALUE_0 GIT_CONFIG_VALUE_1`。
- 本机 `dart run` 跑不了含 Flutter 依赖的脚本 ⇒ 纯 Dart 校验放 `tool/*.dart`，
  涉及 Flutter 的写成 `flutter test` 用例（`import 'package:flutter_test/flutter_test.dart';`）。

---

## 五、mpv 内核（HeinPlayMPV 仓）

### 5.1 铁律

1. **mpv 内核的权威来源只有一个**：独立仓库 [hein1225/HeinPlayMPV](https://github.com/hein1225/HeinPlayMPV)。
   HeinPlay 主仓**不含任何 mpv 内核文件**（源码/二进制/构建脚本一律没有）。
2. **版本对应只认固定 tag `mpv-v1.4.1`**（命名规则 `mpv-v<HeinPlay 版本>`）。
   主仓 CI 通过 `MPV_DEPS_TAG` / `MPV_DEPS_BASE` 指向它（`.github/workflows/build-release.yml` 顶部）。
3. **头文件必须与二进制同源**：Android 侧是 mpv **0.41.0** 头（`mpv-headers-android.tar.gz`），
   Windows/Linux 侧是 mpv master 头（`mpv-headers.tar.gz`）。**不得混用**。
4. **禁止把 `.mpv-build/` 用作 Android 头文件来源** —— 它是鸿蒙交叉编译树（mpv master），
   与 Android 0.41.0 不同源，历史上正是在这里发生过头/二进制漂移。构建脚本已加硬断言拦截。

### 5.2 两个仓库的边界

| 归 HeinPlayMPV | 归 HeinPlay |
|---|---|
| mpv 上游源码与移植补丁 | 播放业务逻辑（起播预热、代理解密、渲染后端选择） |
| mpv 预编译二进制与头文件 | Dart 侧 `mpv_backend.dart` 与各平台胶水层（JNI 壳 / ArkTS 桥 / 桌面壳） |
| 各平台 mpv 构建脚本与工具链 | 应用本体（UI、登录、搜索、播放页） |

一句话：**内核归 HeinPlayMPV，胶水归 HeinPlay**，通过固定 tag 的 Release 资产衔接。

### 5.3 本机内核仓位置与用法

- 本机路径 `/workspace/code/HeinPlayMPV`，**已在项目根建符号链接 `HeinPlayMPV -> ../HeinPlayMPV`**，
  便于 `HeinPlayMPV/...` 相对路径访问。该链接已加入 `.gitignore`（不入库）。
- 目录结构：
  ```
  HeinPlayMPV/
  ├── docs/versions.md              各版本来源、编译参数、SHA256
  ├── docs/heinplay-integration.md  【上游权威】tag ↔ 资产 ↔ 落地路径
  ├── sources/                      mpv-0.41.0（Android）/ mpv-ohos-master（鸿蒙）
  ├── patches/                      鸿蒙 Vulkan / libplacebo / 原生 buffer / heinplay 定制
  ├── build/{android,ohos,linux,windows}/   各平台构建脚本
  ├── thirdparty/                   ffmpeg / libplacebo / shaderc / lycium / vulkan-headers（只锁版本+获取脚本）
  ├── prebuilt/                     预编译产物（Android / tvlegacy / ohos / linux / windows + 头文件）
  ├── dist/                         打包好的 Release 资产（*.tar.gz + sha256sums.txt）
  └── scripts/pack_release.sh  fetch_release.sh
  ```
- 各平台内核版本：Android **0.41.0**；鸿蒙 **mpv master 2026-09-28 快照 + 鸿蒙补丁**；
  Windows `mpv-dev-x86_64-v3-20261018`；Linux **libmpv ABI 2.6**（master 自编译）；
  头文件 mpv master 2026-09。
- **Windows dll（124MB）超 GitHub 单文件 100MB 上限，只能走 Release 资产**，不能入库。
  取回：`bash HeinPlayMPV/scripts/fetch_release.sh mpv-v1.4.1`。
- **Linux 必须随包分发匹配版本的精简 ffmpeg**（`prebuilt/ffmpeg-mini/lib`），
  否则会链到系统 ffmpeg（soname 不匹配 → 掌机 dlopen 失败 → 插件不注册 → 全不可播，
  2026-11-21 真机事故）。同步脚本：
  ```bash
  bash hain_tv/scripts/sync_mpv_deps.sh            # 从本地 HeinPlayMPV 同步
  bash hain_tv/scripts/sync_mpv_deps.sh --check    # 只校验一致性
  ```
- **发版前必跑**：`bash tools/check_mpv_deps.sh` —— 巡检四个工程的内核来源路径、
  关键文件与校验值，非零退出即异常。它也会核对 `HeinPlayMPV/docs/heinplay-integration.md`
  是否存在（当前存在，结论「全部符合契约」）。
- 换版本不可跳步：内核仓打新 tag + 发资产 → 更新内核仓 integration 文档 → 改主仓
  `MPV_DEPS_TAG` → 跑 `check_mpv_deps.sh` + 模拟干净构建 → 四工程全过 → 再更新
  `docs/mpv-dependency-contract.md` 与 `CHANGELOG.md`。
- 授权文件：主仓 `docs/mpv-dependency-contract.md` 是 HeinPlay 侧唯一权威入口，
  与内核仓 `docs/heinplay-integration.md` 冲突时**以上游为准并回来修主仓文档**。

---

## 六、交付流程（硬性）

### 6.1 产物命名

`heinplay-<version>-<variant>.<ext>`，variant 取值：
`mobile` / `tv` / `tvLegacy` / `linux-x86_64.AppImage` / `linux-x64.tar.xz` /
`windows-portable.zip` / `ohos-unsigned.hap` / `ohos-release.app`。
**不要自创文件名**（历史事故：自造 `heinplay-1.4.1-tv-publishchain.apk` 被驳回）。

### 6.2 迁移流程（`tools/deliver_builds.sh`）

产物先落 `dist/`（**仅中转站**）→ **迁移（mv，不是 cp）**到
`/opt/work/DSH团队建设/交付/HeinPlay/` → **md5 校验** → **删 `dist/` 源副本**。

```
dist/  --(复制→md5校验→删源)-->  /opt/work/DSH团队建设/交付/HeinPlay/
```

- 三段 md5 校验（构建产物 / 中转 / 交付目录）不可省，但**校验不是留副本的理由**。
- **禁止为被覆盖的旧交付件做备份**（含 `/tmp`、`.old`/`.bak` 副本）；交付目录就是唯一留存，
  旧件直接覆盖，历史版本靠版本号区分。
- **`dist/` 校验完成后必须回到空目录**，不留副本。
- 交付目录属 `10000:node`，写入需提权（`chmod 777` → 写 → `chmod 755` 还原）。
- 当前交付目录**只有 1.4.1 产物**（8 个文件，见 `plan/worklogs/INDEX.md` 记录）。

### 6.3 其它交付纪律

- Linux 构建完成后要把 AppImage 推送到 69 掌机（`/var/home/bazzite/Applications`），
  并顺手删掉旧日志（`~/文档/app_logs`）。
- 凭据/密钥/口令禁止写入交付物与日志；明文只允许出现在代码/工具输出里。

---

## 七、归档分工

| 类型 | 位置 |
|---|---|
| HeinPlay 项目工作报告（构建记录、排障复盘、架构决策） | `plan/worklogs/<日期>-<主题>.md` |
| DSH 通用配置 / 跨项目经验 / 团队协作 | `/opt/team/xiaohai/经验沉淀/` |
| 长期项目知识（架构、规范） | Mnemon `HeinPlay` 记忆空间 + `docs/` |

- `plan/worklogs/` **不入 git、不推 GitHub**（用户 2026-09-27 明确）。
- 命名：`<日期>-<主题>.md`，如 `2026-12-02-鸿蒙mpv-demuxer根因纠正与base64url分片URL.md`。
- 写法：偏「做了什么、关键发现、结果、验证、遗留」，结论先行，给出可复现命令与判据；
  与 Mnemon 记忆的纯技术踩坑互补。
- **活动存放上限 30 份**（按文件名/日期升序），超出**直接删除最旧的**，不建 archive。
  历史索引见 `plan/worklogs/INDEX.md`。
- 收尾时同步做：Mnemon 记忆沉淀（项目专属 → `memoryBodyId:"HeinPlay"`；通用 → 默认库）
  + 本目录工作报告 + 计数检查。

---

## 八、当前实现事实（易漂移点，2026-12-02 核实）

- **鸿蒙默认后端是 avplayer，不是 mpv**（`hain_tv_ohos/lib/player/player_backend_factory.dart`：
  `platformDefault = avplayer`、`availableBackends = [avplayer, mpv]`，注释标 2026-10-23 由 mpv 改为 avplayer）。
  mpv 是备选。**修 mpv 问题时不得影响 avplayer 路径**（用户明确要求）。
- **主工程 Android 默认后端是 exo**，mpv 备用；Windows 默认 mpv、vlc 兜底；Linux 仅 mpv。
- **豆瓣数据默认直连本地**（`DoubanDataSource.direct`，prefs 键 `app_douban_source`）：
  热门走 `movie.douban.com/j/search_subjects`，分类/详情走 `m.douban.com/rexxar/api/v2/subject/recent_hot/...`；
  **不再经 lunatv `/api/douban`**（该路径仅保留为最后兜底）。直连分支目前**成功路径无日志**，
  排查「是否走通」要看 `connectionFactory 调用: movie.douban.com:443` / `m.douban.com:443` 的出现次数，
  而不是看「响应 200」（`LunaTVService._get` 只服务 lunatv 自身接口）。
- **ffmpeg 选 demuxer 只认整条 URL 最后一个字面点**（`av_match_ext` 用 `strrchr(filename,'.')`）。
  ⇒ 本地 m3u8 代理的分片 URL 必须是 `/s/<base64url>.ts` 形态，
  **扩展名必须位于整条 URL 最末尾**；解密参数也必须进路径
  （`/s/<cdnB64>/d/<keyB64>/<ivHex>.ts`）。`/s.ts?u=<b64>` 形态无效（ext 会变成 `ts?u=…`）。
- 交付流程、git 约束见第六、二节；工具链见第四节；内核见第五节。

---

## 九、开工前检查清单

1. 读本文件 + `plan/worklogs/INDEX.md`（找最近一次同类工作的结论与遗留）。
2. 确认要动的工程（`hain_tv` / `hain_tv_legacy` / `hain_tv_ohos`）与其工具链（第四节）。
3. 涉及 mpv 内核 → 先跑 `bash tools/check_mpv_deps.sh`。
4. 改动用文件 mtime 记录批次，不靠 git diff 判断范围。
5. 收尾：验证 → 构建 → 迁移交付 + md5 → 删 `dist/` 源 → 写 worklog → Mnemon 沉淀。

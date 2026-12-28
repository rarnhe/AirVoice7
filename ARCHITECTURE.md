# 架构与治理规范 (ARCHITECTURE)

本文档定义 `AirVoice7` 的强制架构约束与治理规范。所有核心约束均已固化在 `tests/architecture.ts`、`tests/compat.ts` 与 `build.ts` 中，任何破坏均会在 `npm test` 阶段直接失败。

---

## 1. 六边形单向依赖矩阵（AST 静态门禁）

TS 五层（`shared`、`port`、`core`、`adapter`、`host`）均要求**严格单层扁平**（严禁嵌套二级子目录）：

| 目录 | 允许依赖 | 严禁依赖 |
| :--- | :--- | :--- |
| `src/shared` | 仅 `shared`（纯 ES5 标准库） | 其它所有目录、`node:*`、第三方运行时包 |
| `src/port` | `port`、`shared` | `core`、`adapter`、`native`、`host`、`node:*` |
| `src/core` | `core`、`port`、`shared` | `adapter`、`native`、`host`、`node:*` |
| `src/adapter` | `port`、`shared`、同平台前缀 `adapter`（`node-*` 可引入 `node:*`） | `core`、`host`、跨平台 `adapter`（`cocoa-*` 禁 `node:*`） |
| `src/host` | `host`、`core`、`port`、`shared`、对应平台 `adapter`（薄装配 `<=120` 行） | `ios7.ts` 禁 `node:*` 与 `node-*` |
| `src/native` | 按功能划分的五大原生模块（`tls`、`audio`、`daemon`、`tweak`、`Resource`）与 iOS 系统框架 | `.ts` 文件；`daemon` 严禁链接 `UIKit`；禁通用杂项目录（如 `app`、`includes`） |

---

## 2. 文件与目录命名断言

| 层级 | 强制正则 / 白名单 | 禁止规则 |
| :--- | :--- | :--- |
| `src/shared/` | `^[a-z0-9]+(-[a-z0-9]+)*\.ts$` | 禁 `utils.ts`、`helpers.ts`、`common.ts`、`index.ts`、`http.ts`、`fs.ts`、`ios7.ts`、`node.ts` 等 |
| `src/port/` | `^[a-z0-9]+(-[a-z0-9]+)*-port\.ts$` | 禁 `node`/`cocoa`/`wsh`/`activex`/`sqlite` 等平台实现词 |
| `src/core/` | `^[a-z0-9]+(-[a-z0-9]+)*\.ts$` | 同 `shared` 黑名单，强制按业务领域命名（如 `dictation.ts`、`router.ts`） |
| `src/adapter/` | `^(cocoa\|node)-[a-z0-9]+(-[a-z0-9]+)*\.ts$` | 必须带 `cocoa-` 或 `node-` 平台前缀 |
| `src/host/` | 精确白名单 `['ios7.ts', 'node.ts']` | 禁额外入口，每文件 `<= 120` 行 |
| `src/native/` | 顶层仅 `Makefile` + 五大功能模块目录 `Resource`、`audio`、`daemon`、`tls`、`tweak`（零三级子目录）；ObjC 源码 `UpperCamelCase.m/.h`（`main.m`/`Tweak.m` 例外） | 禁 `.ts` 文件、禁 `app/` 或 `includes/` 等非功能模块目录 |
| `assets/` | 仅单一 `index.html` 作为 HTML 文件 + 双态预览图标 `icon-off.png`、`icon-on.png` | 禁多 HTML 碎片页 |
| `dist/` | 严格扁平零子目录，仅跟踪 `install-ipa-deb.ts` 并产出 `bundle.js`、`AirVoice7.ipa`、`com.local.airvoice7_<ver>_iphoneos-arm.deb` | 禁子目录、禁提交编译产物至 Git |

---

## 3. 五大原生功能模块职责 (`src/native/`)

`src/native/` 严格按功能域划分为五个单层模块目录：

1. **`src/native/tls/`（TLS 1.3 + SNI 网络安全模块）**：
   静态交叉编译 `mbedTLS 3.6.2`（`libmbedcrypto.a`、`libmbedx509.a`、`libmbedtls.a`）与 `AirVoiceTlsClient`，使用 `SecRandomCopyBytes` 替代 iOS > 7 才有的 `_getentropy`/`_getrandom`，内置 Mozilla CA 根证书 `cacert.pem`，支持 `multipart/form-data` WAV 上传与 `Transfer-Encoding: chunked` 逐字节增量解码。
2. **`src/native/audio/`（纯内存 AudioQueue 录音模块）**：
   `AirVoiceAudioRecorder` 以 16kHz / 16-bit / 单声道采样率直接在预分配 RAM 缓冲区内录制语音并合成 44 字节小端序 RIFF/WAV 镜像，全程零 Flash 磁盘写入，避免老设备闪存损耗与 I/O 卡顿。
3. **`src/native/daemon/`（无界面常驻守护进程与跨进程协议模块）**：
   编译产出 `airvoice7d`，内聚自动生成配置头 `AppGeneratedConfig.h`、跨进程状态/通知协议 `AppIPC.h`、动态反射工具 `AppRuntime.h`、TCC 身份内嵌 `Info.plist`、`entitlements.plist`（`kTCCServiceMicrophone`）及 `LaunchDaemon.plist`。托管 `JavaScriptCore` ES5 业务引擎，提供双端口本地回环（`127.0.0.1:18080` 控制 API + `127.0.0.1:8080` TLS 1.3 升级代理）与离线沙盒 Plist 文件降级 IPC。
4. **`src/native/tweak/`（SpringBoard 双态图标拦截 + 全局键盘悬浮球 + 无界面触发壳模块）**：
   - `Tweak.m`（编译为 `< 50KB` 的 `AirVoiceTweak.dylib`）：注入 `com.apple.UIKit`，在 SpringBoard 桌面原地拦截 `AirVoice7` 图标点击并热切 OFF/ON 双态图标；在任意活跃输入法键盘上挂载无焦点抢占的麦克风悬浮控制条，并将识别/AI 结果通过 `UITextInput` 注入光标处。
   - `AirVoiceToggleApp.m`（编译为 `.ipa` 内的 `AirVoice7` 无界面可执行壳）：作为未启用 Tweak 或直接启动 IPA 时的零窗口兜底开关，翻转 `.state` 并发送 Darwin 通知后立即静默挂起退出，绝不创建 `UIWindow` 或跳转 Safari。
5. **`src/native/Resource/`（应用清单与双态图标资源模块）**：
   存放 `Info.plist`（`UIApplicationExitsOnSuspend = true`）及 10 张 8-bit 不透明 `RGB` 正方形双态图标（OFF 态 `Icon-*.png`/`icon-off.png` 与 ON 态 `Icon-On-*.png`/`icon-on.png`）。

---

## 4. iOS 7 原生壳与 JSC 四大铁律

1. **单一串行 GCD 队列托管全部 `JSContext` 调用**：
   `src/native/daemon/main.m` 中所有脚本加载、HTTP 请求回调、Timer 触发、录音控制与 Darwin Notification 响应全部收敛到单一串行队列 `APP_QUEUE_LABEL`，杜绝 JSC 多线程竞态崩溃。
2. **数据面下沉原生、控制面保留 JS**：
   PCM 采样、WAV 封装、TLS 1.3 握手与大文件流式读写均在原生 C/ObjC 层完成，JS 层专注于 SenseVoice 标签清洗、唤醒词路由与 Prompt 编排，彻底避免 JSC 堆内存膨胀。
3. **最小权限与零 UIKit 后台进程**：
   `src/native/daemon/Makefile` 严禁链接 `UIKit`，`LaunchDaemon.plist` 强制 `UserName = mobile`；桌面点击由 `src/native/tweak/` 原地拦截并热切双态图标。
4. **跨沙盒双通道容错通信（Loopback HTTP + Plist IPC 降级）**：
   键盘 Tweak 优先通过 `127.0.0.1:18080` 与 `airvoice7d` 通信；在禁止本地网络连接的严格第三方 App 沙盒中，自动无缝降级为 `src/native/daemon/AppIPC.h` 定义的原子 Plist 请求/响应文件 + Darwin Notification 唤醒闭环。

---

## 5. 新增一项跨端能力的 5 步清单

当需要新增原生系统能力时，按顺序执行：

1. **定义契约 (`src/port/*-port.ts`)**：只依赖 `src/shared/types.ts`，不暴露任何 Objective-C 或 Node 类型。
2. **编写纯业务 (`src/core/*.ts`)**：仅调用 Port 接口，并在 `tests/core.ts` 用内存替身覆盖单测。
3. **注册三方对齐的原生桥接（当前共 25 个桥接符号）**：
   - 在 `src/native/daemon/main.m` 注册 `ctx[@"__ios7YourAction"] = ...`
   - 在 `src/adapter/cocoa-bridge.ts` 将 `__ios7YourAction` 加入 `IOS7_BRIDGE_SYMBOLS` 与接口定义
   - 在 `tests/hosts.ts` 将同名 mock 加入 `IOS7_VM_MOCK_SYMBOLS` 与 `vm` sandbox
4. **实现两端适配器**：分别在 `src/adapter/cocoa-*.ts` 与 `src/adapter/node-*.ts` 实现 Port。
5. **运行全量门禁**：执行 `npm run check:manifest && npm run typecheck && npm test`，验证 AST 依赖矩阵、三方桥接对齐、ES5/JSC API 兼容与 Node `vm` 仿真全部通过。

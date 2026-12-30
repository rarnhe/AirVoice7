# AirVoice7

> **面向 iOS 7.x (`arm64`) 越狱设备的无界面双态图标全局语音听写与 AI 键盘助手**  
> 纯内存 `AudioQueue` 16kHz WAV 录音 · 静态 `mbedTLS 3.6.2` (TLS 1.3 + SNI) · `JavaScriptCore` (ES5.1) 六边形同源业务引擎 · `< 50KB` 全局键盘悬浮 Tweak

<p align="center">
  <img src="./assets/icon-off.png" width="96" alt="AirVoice7 OFF 态图标" />
  &nbsp;&nbsp;&nbsp;&nbsp;
  <img src="./assets/icon-on.png" width="96" alt="AirVoice7 ON 态图标" />
</p>

**AirVoice7** 专为 **iPad Air 1 / iPhone 5s / iPad mini 2** 等运行 **iOS 7.0 – 7.1.2 (`arm64`)** 的经典越狱设备打造。针对 iOS 7 系统原生 `NSURLSession` 不支持现代 TLS 1.3 加密套件、老设备闪存寿命敏感、传统工具频繁切出当前输入应用等痛点，AirVoice7 采用 **无界面双态桌面开关 + 常驻低内存守护进程 + 全局输入法悬浮麦克风** 的极简架构：在备忘录、Safari、短信及任意第三方 App 唤起系统键盘时，即可一键完成高精度语音转写（SenseVoice）或唤醒大模型（DeepSeek / OpenAI 兼容接口）进行问答、中英互译与文本润色，并将结果直接注入当前光标位置。

---

## 核心特性

- **无界面点击热切双态图标（零窗口、绝不弹 Safari）**：
  桌面图标本身就是物理级总开关。点击桌面 `AirVoice7` 图标时，由 SpringBoard 插件原地拦截（并内置无界面可执行壳 `AirVoiceToggleApp` 兜底），播放清脆系统音效、翻转持久化状态文件 `.state` 并原地热切换 **OFF / ON 双态图标**，全程不创建任何 `UIWindow`，不打断当前前台任务。
- **突破 iOS 7 网络代差（静态 `mbedTLS 3.6.2` TLS 1.3 + SNI）**：
  守护进程静态内嵌裁剪优化后的 `mbedTLS 3.6.2`，基于 iOS 7 原生 `SecRandomCopyBytes` 实现密码学安全熵源（零 `_getentropy` / `_getrandom` / `_clock_gettime` 越代符号依赖），内置 Mozilla CA 根证书链，在 2013 年的 iOS 7 系统上原生直连现代 TLS 1.3 云端 ASR 与大模型 API。
- **纯内存 `AudioQueue` 录音（零闪存写入损耗）**：
  采用 `AudioToolbox` 底层 `AudioQueue` 以 `16kHz / 16-bit / 单声道` 直接在预分配 RAM 缓冲区中采集音频并即时拼装 44 字节小端序标准 `RIFF/WAV`，全程**零临时音频文件落盘**，保护老设备 NAND 闪存并消除磁盘 I/O 抖动。
- **语音直出 + 唤醒词 AI 助手双模式合一**：
  自动剥离 SenseVoice 情感与事件标签（如 `<|zh|><|NEUTRAL|><|Speech|>`）。普通说话直接上屏听写；当语音以 **`"问一下"`**、**`"翻译成英文"`**、**`"翻译成中文"`**、**`"润色"`** 等可配置唤醒词开头时，自动路由至 LLM 生成最终可直接上屏的纯净文本。
- **`.deb` + `.ipa` 双产物协同 & 秒级 JS 热更新**：
  一行 `npm run build:ios7` 同时产出 Cydia 标准越狱包 `.deb` 与自包含应用包 `.ipa`。核心路由与听写编排由 TypeScript 编译为纯净 ES5 运行在系统原生 `JavaScriptCore.framework` 中，日常修改业务逻辑仅需 `npm run deploy:js` 秒级热重载，无需重新编译 Objective-C。

---

## 架构设计

### 1. 全局运行与数据流架构图

```mermaid
flowchart TD
    subgraph UI["UIKit 与 AssistantServices 前台层 (AirVoiceTweak.dylib < 50KB)"]
        SB["SpringBoard 桌面点击拦截<br/>iOS 7 圆角遮罩热切 OFF / ON 双态图标"]
        APP["AirVoiceToggleApp 无界面兜底壳<br/>UIApplicationExitsOnSuspend"]
        KB["AFDictationConnection 底层代理接管<br/>UIDictationView 实测音量驱动 + 光标上屏"]
    end

    subgraph IPC["跨进程状态与双通道通信层"]
        STATE["持久化开关 .state + Darwin Notify<br/>com.local.airvoice7.{toggle,state}"]
        HTTP["首选：本地回环 HTTP 控制面<br/>127.0.0.1:18080 (/start /stop /cancel /health)"]
        PLIST["降级：严格沙盒原子 Plist IPC<br/>请求/响应文件 + Darwin Notify 唤醒"]
        PROXY["通用 TLS 1.3 升级代理端口<br/>127.0.0.1:8080 (/https://...)"]
    end

    subgraph DAEMON["无 UIKit 后台守护进程 (airvoice7d, UserName=mobile)"]
        JSC["单一串行 GCD 队列 JSContext (ES5.1)<br/>dictation.ts SenseVoice 清洗 + 唤醒词路由"]
        AUDIO["src/native/audio<br/>AudioQueue 16kHz 单声道纯内存 WAV"]
        TLS["src/native/tls<br/>静态 mbedTLS 3.6.2 (TLS 1.3 + SNI + Chunked)"]
    end

    subgraph CLOUD["现代 TLS 1.3 云端 API"]
        ASR["SiliconFlow / OpenAI 兼容 ASR<br/>FunAudioLLM/SenseVoiceSmall"]
        LLM["DeepSeek / OpenAI 兼容 LLM<br/>deepseek-chat"]
    end

    SB --> STATE
    APP --> STATE
    STATE --> DAEMON
    STATE --> KB
    KB --> HTTP
    KB -. "沙盒禁网时自动降级" .-> PLIST
    HTTP --> JSC
    PLIST --> JSC
    PROXY --> TLS
    JSC --> AUDIO
    JSC --> TLS
    TLS --> ASR
    TLS --> LLM
```

### 2. 无界面点击触发与双态图标热切机制

AirVoice7 彻底摒弃了传统 App 的配置窗口与 WebView 跳转：
1. **SpringBoard 原地拦截（主路径）**：`src/native/tweak/Tweak.m` 注入 `com.apple.UIKit`。当用户在桌面点击 `AirVoice7` 图标时，SpringBoard 层直接拦截启动事件，原子翻转 `/var/mobile/Library/AirVoice7/.state`（`0` ↔ `1`），广播 `com.local.airvoice7.state` 与 `com.local.airvoice7.toggle` Darwin 通知，播放提示音（开启 `1104` / 关闭 `1105`），并以 iOS 7 原厂超椭圆圆角遮罩即时刷新桌面图标纹理在 **OFF 态**（高保真格栅话筒与装填引信态）与 **ON 态**（格栅透光裂纹蓄势待发态）之间切换。
2. **无界面可执行壳（兜底路径）**：`src/native/tweak/AirVoiceToggleApp.m` 编译为 `.ipa` 与 `/Applications/AirVoice7.app/` 内的可执行文件，配合 `src/native/Resource/Info.plist` 中的 `UIApplicationExitsOnSuspend = true`。即使在未加载 SpringBoard Hook 的环境下被直接拉起，也仅执行状态翻转、拉起 `airvoice7d` 并立刻 `suspend` + `exit(0)`，绝不创建 `UIWindow` 或打开 Safari。

### 3. 六边形 TypeScript 单层扁平架构与 25 符号三方桥接

除 `src/native/` 外，所有 TypeScript 源码层严格遵循 **单层扁平、零二级子目录** 的六边形架构，并由 `tests/architecture.ts` 进行 AST 级静态依赖校验：

| 层级目录 | 职责说明 | 依赖约束 |
| :--- | :--- | :--- |
| `src/shared/` | 跨层领域类型 (`types.ts`) 与纯 ES5 编解码工具 (`codec.ts`) | 零外部依赖、纯 ES5 标准库 |
| `src/port/` | 平台无关契约接口 (`audio-port.ts`, `tls-port.ts`, `http-port.ts`, `storage-port.ts`) | 仅依赖 `port` 与 `shared` |
| `src/core/` | 核心业务编排：`dictation.ts`（录音状态机、SenseVoice 清洗、唤醒词识别与 Prompt 构造）、`router.ts`（HTTP 控制路由与 TLS 代理转发） | 仅依赖 `core`、`port`、`shared` |
| `src/adapter/` | 双端对称适配器：`cocoa-*.ts` 对接 iOS 7 JSC 原生桥；`node-*.ts` 对接本地 Node.js 开发/测试运行时 | 禁止跨平台互引（`cocoa-*` 严禁 `node:*`） |
| `src/host/` | 极薄组装入口（仅 `ios7.ts` 与 `node.ts`，单文件严格 `<= 120` 行） | 组装对应平台 Adapter 与 Core |

**25 符号三方桥接契约门禁**：`src/native/daemon/main.m` 向 `JSContext` 注入的 25 个原生函数（`__ios7AudioStart`、`__ios7AudioStop`、`__ios7TlsRequest`、`__ios7ReadConfig` 等）与 `src/adapter/cocoa-bridge.ts` 中的 `IOS7_BRIDGE_SYMBOLS` 以及 `tests/hosts.ts` 中的 Node `vm` 沙盒 Mock 保持自动化集合相等校验，任何一端漏注册或改名均在测试阶段直接拦截。

### 4. 五大原生功能模块 (`src/native/`)

`src/native/` 下彻底按功能模块收敛为 **5 个一级功能目录 + 顶层 `Makefile`**（零 `app/` 或 `includes/` 杂项目录，零三级子目录）：

- **`src/native/tls/`**：`mbedTLS 3.6.2` 静态库构建脚本、iOS 7 `SecRandomCopyBytes` 熵源适配 (`AirVoiceTlsPlatform.c`)、支持 Multipart WAV 上传与 Chunked 流式解码的 `AirVoiceTlsClient` 及 Mozilla `cacert.pem`。
- **`src/native/audio/`**：基于 `AudioQueue` 的纯内存 `16kHz` PCM 环形采样与 WAV 合成器 (`AirVoiceAudioRecorder`)。
- **`src/native/daemon/`**：无 `UIKit` 依赖的常驻守护进程 (`main.m`)、自动生成配置头 (`AppGeneratedConfig.h`)、跨进程 IPC 协议 (`AppIPC.h`)、动态反射辅助头 (`AppRuntime.h`)、内嵌 `__TEXT,__info_plist` 的 TCC 麦克风身份声明与 `LaunchDaemon.plist`。
- **`src/native/tweak/`**：SpringBoard 双态圆角图标拦截 + `AFDictationConnection`/`AFPreferences` 底层听写代理无感替换（100% 保留 `UIDictationController` 与 `UIDictationView` 原生声波/思考动画，`Tweak.m` -> `AirVoiceTweak.dylib`）+ 无界面触发壳 (`AirVoiceToggleApp.m` -> `AirVoice7`)。
- **`src/native/Resource/`**：应用 `Info.plist` 与全套 10 张 8-bit 不透明 `RGB` iOS 7 规格双态图标（`Icon-76@2x.png`、`Icon-On-76@2x.png`、`Icon-60@2x.png` 等）。

### 5. 双端口本地回环与离线沙盒 Plist IPC 降级闭环

- **`127.0.0.1:18080`（语音控制与健康检查端口）**：提供 `GET /health`、`POST /start`、`POST /stop`、`POST /cancel` 等低延迟本地控制接口。
- **`127.0.0.1:8080`（通用 TLS 1.3 升级代理端口）**：将发往 `http://127.0.0.1:8080/https://<目标域名>/<路径>` 的明文本地回环请求透明升级为原生 `mbedTLS` TLS 1.3 + SNI 加密请求转发至远端服务器。
- **严格沙盒 Plist IPC 自动降级**：当用户在禁止访问 `127.0.0.1` 网络套接字的严格沙盒第三方 App 内点击键盘麦克风时，`AirVoiceTweak` 会自动切换至基于 `/var/mobile/Library/AirVoice7/` 原子 Plist 文件与 Darwin 通知的离线 IPC 通道与 `airvoice7d` 完成录音启停与文字回传。

---

## 具体使用方法

### 1. 本地开发与双轨测试

环境要求：**Node.js >= 22.18.0**（交叉编译原生 `.ipa` / `.deb` 支持 Linux、macOS 或 Windows WSL2 Ubuntu）。

```bash
# 1. 安装开发依赖
npm ci

# 2. 校验 app.manifest.json 与所有自动生成的原生头文件/Makefile/Plist 是否同步
npm run check:manifest

# 3. 严格 TypeScript 类型检查
npm run typecheck

# 4. 构建 iOS 7 ES5 单文件产物 (dist/bundle.js) 并执行 Acorn ES5.1 & JSC 标准库门禁扫描
npm run build

# 5. 运行全套门禁与单测（架构目录/AST 依赖矩阵、25 符号三方桥接、ASR 清洗与唤醒路由、JSC vm 沙盒仿真、Node 宿主集成）
npm test

# 6. 本地启动 Node.js 仿真宿主进行联调（默认监听 18080）
npm start
```

> 若修改了单一事实来源 `app.manifest.json`（如版本号、端口、通知前缀等），请先执行 `npm run sync:manifest` 自动同步全部原生配置。

### 2. 交叉编译 iOS 7 原生安装包 (`.ipa` + `.deb`)

无需手工配置复杂的交叉编译链，`scripts/build-ios7.ts` 会自动按需下载并缓存 Theos、iPhoneOS 11.4 SDK（设定 `MinimumOSVersion = 7.0`, `ARCHS = arm64`）、Linux `arm64` Clang 工具链、`ldid` 签名工具以及 `mbedTLS 3.6.2` 源码（Ubuntu 22.04/24.04 下自动编译 `libtinfo.so.5` 兼容垫片）：

```bash
npm run build:ios7
```

构建完成后，将在扁平的 `dist/` 目录下产出三个核心交付物：
- `dist/com.local.airvoice7_1.0.0_iphoneos-arm.deb`：Cydia 标准越狱安装包（含 `/Applications/AirVoice7.app`、`/usr/local/bin/airvoice7d`、`LaunchDaemons` 自启配置、`MobileSubstrate` 键盘与桌面双态插件，以及自动初始化麦克风 TCC 权限与默认配置的 `postinst` 脚本）。
- `dist/AirVoice7.ipa`：自包含应用包（内置无界面开关壳与守护进程载荷）。
- `dist/bundle.js`：经过 ES5 语法与 JSC 兼容性验证的核心业务脚本。

### 3. iOS 7 真机安装与配置

确保已越狱的 iOS 7.x `arm64` 设备已安装 **Cydia Substrate (MobileSubstrate)**、**AppSync Unified**（安装 IPA 所需）及 **OpenSSH**。提供 **Windows USB 一键安装** 与 **局域网 SSH 手动安装** 两种方式：

#### 方式一：Windows PowerShell USB 一键安装（推荐，`dist/install-ipa-deb.ts`）

使用数据线连接一台已信任此电脑的 iPad / iPhone（需在 `%LOCALAPPDATA%\Programs\libimobiledevice.1.2.1-r1122-win-x64` 部署 `idevice_id.exe`、`ideviceinstaller.exe`、`iproxy.exe`），在 PowerShell 中进入 `dist` 目录执行：

```powershell
cd .\dist

# 默认模式 (both)：通过 USB 先安装 AirVoice7.ipa，再经 iproxy + SSH 管道安装 DEB 并自动校验 dpkg 状态与 com.airvoice7.daemon 后台服务
node .\install-ipa-deb.ts
# 等价于：
node .\install-ipa-deb.ts both

# 仅通过 USB 安装 AirVoice7.ipa
node .\install-ipa-deb.ts ipa

# 仅通过 USB (iproxy 转发 22 端口 + SSH) 安装 com.local.airvoice7_1.0.0_iphoneos-arm.deb 并检查 launchctl 服务
node .\install-ipa-deb.ts deb

# 查看命令行帮助
node .\install-ipa-deb.ts --help
```

> **一步到位免手工配密钥**：只要在本地 `dist\config.json` 或仓库根目录 `config.json` 中预先填好非空 `asrApiKey` / `llmApiKey`（这两个路径均已加入 `.gitignore`，绝不会被误提交泄露），运行 `node .\install-ipa-deb.ts`（`both` 或 `deb` 模式）时就会通过同一条 USB SSH 通道自动将配置同步至 iPad 的 `/var/mobile/Library/AirVoice7/config.json` 并修正 `mobile:mobile` 权限（同时自动剥离 Windows 记事本常见的 UTF-8 BOM 头），装完即可直接开口听写！

#### 方式二：局域网 Wi-Fi SSH 安装 `.deb`

```bash
# 1. 将编译好的 .deb 上传至 iOS 7 设备
scp dist/com.local.airvoice7_1.0.0_iphoneos-arm.deb root@<设备局域网IP>:/var/root/

# 2. SSH 登录设备（默认 root 密码 alpine，建议自行修改）并安装
ssh root@<设备局域网IP> "dpkg -i /var/root/com.local.airvoice7_1.0.0_iphoneos-arm.deb && killall -9 SpringBoard"
```

> **提示**：`postinst` 脚本会自动创建 `/var/mobile/Library/AirVoice7/` 运行目录、写入默认 `config.json`（若尚不存在）、向 `/var/mobile/Library/TCC/TCC.db` 注册 `kTCCServiceMicrophone` 麦克风免弹窗授权、以 `mobile` 最小权限加载 `airvoice7d` (`com.airvoice7.daemon`) LaunchDaemon，并刷新 `uicache` 桌面图标缓存。

### 4. 配置 API 密钥 (`/var/mobile/Library/AirVoice7/config.json`)

可在运行 `install-ipa-deb.ts` 前在本地创建 `config.json`（或 `dist/config.json`）自动同步，或直接编辑设备上的 `/var/mobile/Library/AirVoice7/config.json` 填入你的语音识别（ASR）与大模型（LLM）API Key：

```json
{
  "asrUrl": "https://api.siliconflow.cn/v1/audio/transcriptions",
  "asrApiKey": "sk-你的硅基流动API密钥",
  "asrModel": "FunAudioLLM/SenseVoiceSmall",
  "llmUrl": "https://api.deepseek.com/chat/completions",
  "llmApiKey": "sk-你的DeepSeek或OpenAI兼容API密钥",
  "llmModel": "deepseek-chat",
  "systemPrompt": "你是一个高效的键盘语音输入助手。请直接输出可直接上屏插入的最终文本，不要添加多余的客套话或Markdown代码块围栏。",
  "wakePrefixes": ["问一下", "翻译成英文", "翻译成中文", "润色"],
  "timeoutMs": 15000
}
```

**字段详解**：

| 字段名 | 类型 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `asrUrl` | `string` | `https://api.siliconflow.cn/v1/audio/transcriptions` | OpenAI `/v1/audio/transcriptions` 兼容的 Multipart 语音转写接口地址（兼容别名 `asr_url`；自建内网无鉴权 Whisper 服务可留空 `asrApiKey`） |
| `asrApiKey` | `string` | `""` | ASR 服务 API Key（兼容别名 `asr_api_key` / `apiKey` / `api_key`；自动剥离 UTF-8 BOM、首尾空白及误填的 `Bearer ` 前缀） |
| `asrModel` | `string` | `FunAudioLLM/SenseVoiceSmall` | 语音识别模型名称（兼容别名 `asr_model`；原生支持自动过滤 SenseVoice `<\|...\|>` 标签） |
| `llmUrl` | `string` | `https://api.deepseek.com/chat/completions` | OpenAI `/v1/chat/completions` 兼容的大模型对话接口地址（兼容别名 `llm_url`） |
| `llmApiKey` | `string` | `""` | LLM 服务 API Key（兼容别名 `llm_api_key`；留空时仅开启纯语音听写，命中唤醒词会回退输出原转写文本） |
| `llmModel` | `string` | `deepseek-chat` | 大模型名称（兼容别名 `llm_model`，如 `deepseek-chat`、`gpt-4o-mini` 等） |
| `systemPrompt` | `string` | 键盘直出提示词 | 控制 AI 输出不带废话与代码块围栏的系统级提示词（兼容别名 `system_prompt`） |
| `wakePrefixes` | `string[]` | `["问一下", "翻译成英文", "翻译成中文", "润色"]` | 触发 AI 模式的语音前缀列表（兼容别名 `wake_prefixes`，按顺序前缀匹配） |
| `timeoutMs` | `number` | `15000` | 单次 TLS 1.3 请求超时时间，单位毫秒（兼容别名 `timeout_ms`） |

修改 `config.json` 后**无需重启守护进程**，下一次点击麦克风说话时即时生效。

### 5. 日常操作：双态图标开关、原生听写动画与 AI 唤醒词

1. **桌面点击切换总开关**：
   - **关闭态（OFF 图标）**：不接管系统键盘听写，零后台录音开销。
   - **点击桌面 `AirVoice7` 图标切换至开启态（ON 图标）**：伴随提示音，桌面图标沿用苹果原厂 iOS 7 超椭圆圆角遮罩原地热切为发光蓄势的 ON 态，后台 `airvoice7d` 就绪。再次点击桌面图标即可随时切回 OFF 态。
2. **全局键盘原生语音听写（普通直出模式）**：
   - 在备忘录、Safari 地址栏/搜索框、信息或任意第三方 App 点击输入框唤出系统键盘，直接点击 iOS 7 系统键盘自带的**麦克风键**。
   - 原生听写界面出现后，插件按实际连接接管听写，保留原生预热。收到录音确认后，用 AudioQueue 的 RMS 和峰值驱动声波。未接管的连接继续走系统路径。成功时恢复键盘并尝试插入文字，失败与取消分开处理。
3. **AI 唤醒词助手模式（翻译 / 润色 / 问答直接上屏）**：
   只需在说话开头带上 `wakePrefixes` 中的任意唤醒词，AirVoice7 识别后会自动将后续指令交给大模型处理，并把**处理后的最终结果**直接输入到光标处：
   - **智能问答（`"问一下..."`）**：说 *“问一下 iPad Air 一代是什么时候发布的，搭载什么处理器”* -> 光标处直接输入精炼答案。
   - **中译英（`"翻译成英文..."`）**：说 *“翻译成英文 抱歉我今天在路上有点堵车，大概晚十分钟到”* -> 光标处直接上屏自然流畅的英文句子。
   - **英/外译中（`"翻译成中文..."`）**：说 *“翻译成中文 Stay hungry, stay foolish”* -> 光标处直接上屏中文译文。
   - **口语润色（`"润色..."`）**：说 *“润色 这个方案我觉得还差点意思，大家再改改明天给我看”* -> 光标处直接上屏得体专业的书面表达。

#### 排查有动画、无声音或无文字

更新 DEB 后重启 SpringBoard 并重新打开测试应用。单独更新 JS 无法更新插件。用 USB 设备日志工具筛选 `[AVT]`，同时查看前台应用和 airvoice7d 的输出。

1. 查看 `runtime` 给出的连接类、方法和类型编码，结合 `hook`、`skip` 与 `hit` 区分注册和实际调用。高频查询只在第 1、2、4、8… 次打印。预热应调用原实现，检查其后是否命中启动方法。
2. 核对 `play`、`sound complete`、`start ok=1`、`pcm`、`stop`、`finish`。音效完成回调只能确认系统处理了播放请求。录音不足 200 ms、峰值低于 32 或 RMS 低于 4（16 位采样）会返回错误。
3. 要绕过键盘独立测试，可把电脑本地 18080 端口转发到 iPad 的 18080，打开 AirVoice7 并退出当前听写。运行 `node scripts/check-dictation.ts --record`，看到 Recording 后说话。它会录制 5 秒并把录音提交给设备已配置的识别服务，请使用无敏感信息的短句。脚本检查 idle → recording → 非空文字 → idle，仅打印字数。端口可通过 IOS_PORT 调整。

### 6. 复用 `127.0.0.1:8080` 通用 TLS 1.3 升级代理

除了服务自身的键盘语音助手外，`airvoice7d` 还在设备本地回环监听了 **`127.0.0.1:8080`**（同时也支持 `127.0.0.1:18080` 同路径规则），供设备上其他受限于 iOS 7 老旧 SSL 栈的脚本或本地客户端复用 TLS 1.3 通道：

```bash
# 在 iOS 7 设备终端或本地 App 中，将目标 HTTPS URL 拼在 http://127.0.0.1:8080/ 之后即可透明走 mbedTLS 3.6.2 (TLS 1.3 + SNI)：
curl -sS http://127.0.0.1:8080/https://api.deepseek.com/models \
  -H "Authorization: Bearer sk-你的密钥"
```

### 7. 秒级热更新 JS 业务逻辑 (`npm run deploy:js`)

在真机安装过一次 `.deb` 后，若你在本地修改了 `src/core/dictation.ts` 或 `src/core/router.ts` 等 TypeScript 业务逻辑，无需重编原生代码或重装 `.deb`，只需一行命令即可通过 `scp` 推送最新 `bundle.js` 并触发 Darwin 通知热重载 `JSContext`（`< 1` 秒生效）：

```bash
IOS_HOST=192.168.1.42 npm run deploy:js
# 可选环境变量：IOS_PORT=22 IOS_USER=mobile（或 root）
```

---

## 目录结构

```text
.
├── app.manifest.json          # 单一事实来源（Bundle ID、端口、通知前缀、版本、TCC 权限）
├── assets/                    # 仓库预览双态图标 (icon-off.png / icon-on.png) 与调试单页 index.html
├── build.ts                   # TS -> ES5 单文件打包 + Acorn ES5.1 语法 & iOS 7 JSC 标准库静态门禁
├── dist/
│   └── install-ipa-deb.ts     # Windows PowerShell USB 一键安装 AirVoice7.ipa + .deb 辅助脚本（Git 跟踪）
├── scripts/
│   ├── sync-manifest.ts       # app.manifest.json -> 原生配置头 / Makefile / Plist 自动生成与漂移校验
│   ├── build-ios7.ts          # 跨平台自举 Theos / SDK / Clang / ldid 构建入口（支持 Linux / macOS / WSL2）
│   ├── package-ios.sh         # 编译五大原生模块并封装扁平 dist/AirVoice7.ipa 与 dist/*.deb
│   └── deploy-js.ts           # SCP 推送 bundle.js + notifyutil 秒级热重载设备端 JSContext
├── src/
│   ├── shared/                # 零依赖纯 ES5 跨层类型与 Base64/UTF-8/路径编解码 (types.ts, codec.ts)
│   ├── port/                  # 平台无关六边形端口契约 (*-port.ts)
│   ├── core/                  # 纯 ES5 核心业务：SenseVoice 清洗、唤醒词 AI 路由与控制面 API (dictation.ts, router.ts)
│   ├── adapter/               # 双端对称适配器 (cocoa-*.ts 对接 25 个 JSC 桥接符号 / node-*.ts 本地联调)
│   ├── host/                  # 极薄宿主组装根 (仅 ios7.ts 与 node.ts，单文件 <= 120 行)
│   └── native/                # 按功能严格划分的五大 Objective-C/C 原生模块（零杂项目录、零三级子目录）
│       ├── Makefile           # Theos 顶层聚合构建入口 (tls -> audio -> daemon -> tweak)
│       ├── tls/               # 静态 mbedTLS 3.6.2 (TLS 1.3 + SNI) + Multipart/Chunked 客户端 + cacert.pem
│       ├── audio/             # AudioQueue 16kHz 16-bit 单声道纯内存录音与 WAV 封装
│       ├── daemon/            # 无 UIKit 常驻守护进程 airvoice7d + AppIPC.h / AppRuntime.h / AppGeneratedConfig.h
│       ├── tweak/             # SpringBoard 双态图标热切 + 键盘悬浮球 (Tweak.m) + 无界面兜底壳 (AirVoiceToggleApp.m)
│       └── Resource/          # Info.plist 与全套 10 张 8-bit 不透明 RGB iOS 7 双态桌面图标
├── tests/                     # 架构/目录/命名/桥接门禁、ES5 兼容扫描、核心单测与 JSC VM / Node 宿主集成测试
└── ARCHITECTURE.md            # 六边形依赖矩阵、命名正则门禁、五大原生模块规范与跨端扩展清单
```

详细架构治理规范、文件命名正则与原生桥接扩展步骤请参阅 [ARCHITECTURE.md](./ARCHITECTURE.md)。

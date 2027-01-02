# AirVoice7

面向 iOS 7.x arm64 越狱设备的原生键盘纯 ASR 语音听写助手。桌面 `Air Voice` 双态图标控制服务总开关，系统键盘麦克风走**纯 ASR 语音转文字输入**（不调用大模型、不拦截任何口语词汇）。请勿在敏感输入场景启用。

## 模块与配置

| 路径 | 用途 |
| --- | --- |
| src/main.m、src/AppRuntime.h、src/Info.plist | 无界面应用入口、运行时辅助方法和应用配置（桌面显示名称 `Air Voice`） |
| Resources | 应用图标和开关状态图标 |
| src/Makefile | 由清单生成，编译应用并调度 tls、audio、daemon、tweak 四个子项目 |
| src/tweak | 桌面双态开关、8080 端口角标、系统键盘纯 ASR 听写接管与原生等待/插入状态机 |
| src/daemon | 常驻服务（`127.0.0.1:8080` 控制面 `/start` `/stop` `/cancel` `/health`）、提示音、录音会话、纯 ASR 识别与 Air Web 共享入口 |
| src/audio、src/tls | 纯内存录音（`AV7AudioRecorder`）与 TLS 1.3 HTTP 客户端 |
| src/shared | 生成的常量、通信协议、回环请求及 Plist 备用通道 |
| vendor/mbedtls | 编译配置。构建脚本下载 mbedTLS 3.6.8 到 .theos-cache，临时解压编译 |

名称和端口来自 app.manifest.json。description 按指定文本保留历史字样 JavaScriptCore ES5，实际二进制只运行 ObjC/C。defaultPort 与 proxyPort 均为 8080，airvoice7d 共用一个监听套接字。修改清单后执行 npm run sync:manifest。录音实现文件为 AVAudioRecorder.m，类名使用 AV7AudioRecorder 以避开系统同名类。

### 1. 开发环境

电脑端使用 Node.js 24。Linux 或 Windows 的 WSL2 需具备 bash、make、C 编译器、Python 3、curl、rsync、zip、dpkg-deb 和常用解压工具。

```sh
npm ci
npm run check:manifest
npm run typecheck
npm test
```

设备只运行 Objective-C/C。升级时请重新安装两个包。8080 提供只读网页入口，不支持 CONNECT。若使用旧构建目录，请忽略旧脚本文件。

### 2. 交叉编译 iOS 7 原生安装包 (`.ipa` + `.deb`)

无需手工配置复杂的交叉编译链，`scripts/build-ios7.ts` 会自动按需下载并缓存 Theos、iPhoneOS 11.4 SDK（设定 `MinimumOSVersion = 7.0`, `ARCHS = arm64`）、面向 arm64 目标的 Linux Clang 工具链、`ldid` 签名工具以及 `mbedTLS 3.6.8` 源码（Ubuntu 22.04/24.04 下自动编译 `libtinfo.so.5` 兼容垫片）：

```bash
npm run build:ios7
```

构建完成后，将在扁平的 `dist/` 目录下产出两个核心交付物：
- `dist/com.local.airvoice7_1.0.0_iphoneos-arm.deb`：Cydia 标准越狱安装包（含 `/Applications/AirVoice7.app`、`/usr/local/bin/airvoice7d`、`LaunchDaemons` 自启配置、`MobileSubstrate` 键盘与桌面双态插件，以及自动初始化麦克风 TCC 权限与默认配置的 `postinst` 脚本）。
- `dist/AirVoice7.ipa`：自包含应用包（内置无界面开关壳与守护进程载荷）。

### 3. iOS 7 真机安装与配置

确保已越狱的 iOS 7.x `arm64` 设备已安装 **Cydia Substrate (MobileSubstrate)**、**AppSync Unified**（安装 IPA 所需）及 **OpenSSH**。提供 **Windows USB 一键安装** 与 **局域网 SSH 手动安装** 两种方式：

#### 方式一：Windows PowerShell USB 一键安装（推荐，`dist/install-ipa-deb.ts`）

使用数据线连接一台已信任此电脑的 iPad / iPhone（需在 `%LOCALAPPDATA%\Programs\libimobiledevice.1.2.1-r1122-win-x64` 部署 `idevice_id.exe`、`ideviceinstaller.exe`、`iproxy.exe`），在 PowerShell 中进入 `dist` 目录执行：

```powershell
cd .\dist

# 越狱设备推荐直接安装 DEB（DEB 已内置完整 /Applications/AirVoice7.app、守护进程与插件）
node .\install-ipa-deb.ts deb

# 默认模式 (both)：先尝试安装 AirVoice7.ipa（若遇到 /Applications/AirVoice7.app 系统应用冲突如 PackageExtractionFailed 会自动跳过 IPA 继续装 DEB），再安装 DEB 并校验后台服务
node .\install-ipa-deb.ts
# 等价于：
node .\install-ipa-deb.ts both

# 仅通过 USB 安装 AirVoice7.ipa
node .\install-ipa-deb.ts ipa

# 查看命令行帮助
node .\install-ipa-deb.ts --help
```

> **一步到位免手工配密钥**：越狱设备推荐直接运行 `node dist\install-ipa-deb.ts deb` 或 `both`（遇到系统应用冲突时 `both` 模式会自动跳过 IPA 继续装 DEB）。只要在本地 `dist\config.json` 或仓库根目录 `config.json` 中预先填好非空 `asrApiKey` / `llmApiKey`（这两个路径均已加入 `.gitignore`，绝不会被误提交泄露），安装 DEB 时就会通过同一条 USB SSH 通道自动将配置同步至 iPad 的 `/var/mobile/Library/AirVoice7/config.json` 并修正 `mobile:mobile` (`0600`) 权限（同时自动剥离 UTF-8 BOM 头与常见尾随逗号），装完即可直接开口听写。

#### 方式二：局域网 Wi-Fi SSH 安装 `.deb`

```bash
# 1. 将编译好的 .deb 上传至 iOS 7 设备
scp dist/com.local.airvoice7_1.0.0_iphoneos-arm.deb root@<设备局域网IP>:/var/root/

# 2. SSH 登录设备（默认 root 密码 alpine，建议自行修改）并安装
ssh root@<设备局域网IP> "dpkg -i /var/root/com.local.airvoice7_1.0.0_iphoneos-arm.deb && killall -9 SpringBoard"
```

> **提示**：`postinst` 脚本会自动创建 `/var/mobile/Library/AirVoice7/` 运行目录、写入默认 6 字段 `config.json`（若尚不存在）、向 `/var/mobile/Library/TCC/TCC.db` 注册 `kTCCServiceMicrophone` 麦克风免弹窗授权、以 `mobile` 最小权限加载 `airvoice7d` (`com.airvoice7.daemon`) LaunchDaemon，并刷新 `uicache` 桌面图标缓存。

### 4. 配置 API 密钥 (`/var/mobile/Library/AirVoice7/config.json`)

可在运行 `install-ipa-deb.ts` 前在本地创建 `config.json`（或 `dist/config.json`）自动同步，或直接编辑设备上的 `/var/mobile/Library/AirVoice7/config.json` 填入你的语音识别（ASR）API Key（保持 6 字段格式，守护进程读取时自动兼容 UTF-8 BOM 与常见尾随逗号；示例内不填真实密钥）：

```json
{
  "asrUrl": "https://api.siliconflow.cn/v1/audio/transcriptions",
  "asrApiKey": "",
  "asrModel": "FunAudioLLM/SenseVoiceSmall",
  "llmUrl": "https://api.deepseek.com",
  "llmApiKey": "",
  "llmModel": "deepseek-flash"
}
```

> **纯 ASR 语音听写**：系统键盘麦克风仅调用 `asrUrl` / `asrApiKey` / `asrModel` 完成识别并清洗标签后直接上屏，不调用大模型或做唤醒词分流。`llmUrl` / `llmApiKey` / `llmModel` 作为标准 6 字段配置保留。

**字段详解**：

| 字段名 | 类型 | 默认值 | 说明 |
| :--- | :--- | :--- | :--- |
| `asrUrl` | `string` | `https://api.siliconflow.cn/v1/audio/transcriptions` | OpenAI `/v1/audio/transcriptions` 兼容的 Multipart 语音转写接口地址（兼容别名 `asr_url`；自建内网无鉴权 Whisper 服务可留空 `asrApiKey`） |
| `asrApiKey` | `string` | `""` | ASR 服务 API Key（兼容别名 `asr_api_key` / `apiKey` / `api_key`；自动剥离 UTF-8 BOM、首尾空白及误填的 `Bearer ` 前缀） |
| `asrModel` | `string` | `FunAudioLLM/SenseVoiceSmall` | 语音识别模型名称（兼容别名 `asr_model`；原生支持自动过滤 SenseVoice `<\|...\|>` 标签） |
| `llmUrl` | `string` | `https://api.deepseek.com` | 保留的 OpenAI 兼容对话接口地址（兼容别名 `llm_url`；支持填写基地址并自动去除末尾 `/` 后补全 `/chat/completions`） |
| `llmApiKey` | `string` | `""` | 保留的 LLM 服务 API Key（兼容别名 `llm_api_key`） |
| `llmModel` | `string` | `deepseek-flash` | 保留的 LLM 模型名称（兼容别名 `llm_model`） |
| `timeoutMs` | `number` (可选) | `15000` | 可选扩展字段：单次 TLS 1.3 请求超时时间，单位毫秒，上限 15000（兼容别名 `timeout_ms`） |

修改 `config.json` 后**无需重启守护进程**，下一次点击键盘麦克风说话时即时生效。

### 5. 日常操作：双态图标开关与键盘纯 ASR 听写

1. **桌面点击切换总开关**：
   - **关闭态（OFF 图标）**：移除右上角 `8080` 角标，不接管系统键盘听写，零后台录音开销。
   - **点击桌面 `Air Voice` 图标切换至开启态（ON 图标）**：伴随提示音，桌面图标沿用苹果原厂 iOS 7 超椭圆圆角遮罩原地热切为发光蓄势的 ON 态并显示 `8080` 数字角标，后台 `airvoice7d` 就绪。再次点击桌面图标即可随时切回 OFF 态。
2. **全局键盘麦克风：纯 ASR 语音转文字输入**：
   - 在备忘录、Safari 地址栏/搜索框、信息或任意第三方 App 点击输入框唤出系统键盘，直接点击 iOS 7 系统键盘自带的**麦克风键**。
   - 原生听写界面出现后，插件按实际连接接管听写，保留原生预热；收到录音确认后，用 AudioQueue 的 RMS 和峰值驱动声波。说完点击 **“完成”** 后仅执行单次云端 ASR 转写（不调用 LLM），成功时恢复键盘并将纯净文本插入光标处，失败与取消分开处理。

#### 排查有动画、无声音或无文字

更新 DEB 后重启 SpringBoard 并重新打开测试应用。用 USB 设备日志工具筛选 `[AVT]`，同时查看前台应用和 airvoice7d 的输出。

1. 查看 `runtime` 给出的实际代理、方法和类型编码，结合 `hook`、`skip` 与 `hit` 区分注册和实际调用。高频查询只在第 1、2、4、8… 次打印。预热应调用原实现，检查其后是否命中启动方法。
2. 在 airvoice7d 日志中核对 `[AVT] cue`。正常顺序为开始音播放、`cue finished`、`start ok=1`、录音、结束音播放、识别返回。出现 `cue fallback` 表示切换到系统录音提示音。检查静音开关、媒体音量和蓝牙输出。日志不能证明扬声器实际出声。录音不足 200 ms、峰值低于 32 或 RMS 低于 4（16 位采样）会返回错误。
3. 要绕过键盘独立测试，可把电脑本地 8080 端口转发到 iPad 的 8080，打开 AirVoice7 并退出当前听写。运行 `node scripts/check-dictation.ts --record`，看到 Recording 后说话。它会录制 5 秒并把录音提交给设备已配置的识别服务，请使用无敏感信息的短句。脚本检查 idle → recording → 非空文字 → idle，仅打印字数。端口可通过 IOS_PORT 调整。

### 听写结果与光标旁的等待动画

PR #2 的设备端更新需安装新版 DEB，重启 SpringBoard 并重新打开输入应用。提示音沿用录音会话，优先使用 PlayAndRecord，静音开关打开时也可能发声。查看 airvoice7d 的 outputs、volume、progress 及 timeout 日志。

ASR 成功后，插件先通知系统听写控制器结束等待。若仍在运行或运行状态未知，只有活动控制器和连接均匹配时才调用 cancelDictation。该操作不会向守护进程发送取消命令。插件随后在主线程清理当前输入框剩余的听写占位符，再次核对键盘和输入框后调用一次 `insertText:`。取消、识别失败或输入框变化时不写入文字。系统已移除的占位符不会重复清理。

若文字出现后仍转圈、无法再次启动或点「完成」后退回桌面，按同一个 session 编号检查前台应用的 `[AVT]` 日志。

- `ASR_SUCCESS` 表示插件收到非空文本，只记录字数。
- `NATIVE_WAIT_END` 中 notified 表示已发送系统取消回调，fallback 表示调用了控制器的取消方法。running 为 0 表示系统报告已停止，1 表示仍在运行，-1 表示无法查询。连接已切换时记录 `NATIVE_WAIT_SKIP`。
- `FINISH_BEGIN` 后的 `PLACEHOLDER_REMOVE_BEGIN/END` 标记清理阶段。没有待清理的占位符也会经过此阶段。
- `TEXT_INSERT_BEGIN/END` 标记调用键盘插入方法及返回。若发生 Objective-C 异常，记录 `FINISH_EXCEPTION`，避免重试造成重复输入。
- `SESSION_RELEASE` 表示本次会话已释放。若中途退出，请保留最后一条日志和同一时刻的前台应用崩溃报告。


## Air Web 共用端口

升级时先关闭旧版 Air Web 阅读模式，更新 Air Web DEB，再更新 Air Voice DEB，最后重新打开 Safari。旧版 Air Web 会占用 8080。只使用 Air Voice 时无需安装 Air Web。

- airvoice7d 仅监听 127.0.0.1:8080，旧的 18080 不再监听。键盘和诊断工具走 127.0.0.1（控制端点含 `GET /health`、`POST /start`、`POST /stop`、`POST /cancel`），控制请求要求 `X-AirVoice-Control: 1` 且不得带 `Origin`。该标记不能认证本机进程。原有 Plist 备用通道保留。
- 本机示例 <http://127.0.0.1:8080/https/example.com/>。Air Web 处理 Safari 导航，Air Voice 负责 DNS、TLS、重定向、gzip 和只读页面生成。不会把上游脚本或登录信息转发给浏览器。最多四个并发阅读任务，HTML 输入上限 1 MiB，单次下载正文和解压上限各 2 MiB。公网 IPv4 地址过滤仅作用于阅读和聊天，不影响自建内网语音服务。
- 开启 Air Voice 时，主屏幕图标右上角显示系统数字角标 8080，关闭后角标消失。角标表示听写开关状态。关闭听写后仍保留本机阅读服务，局域网设备无法直接访问。
- 可选聊天使用 Air Web 安装的页面和 /var/mobile/Library/AirWeb7/config.json，密钥与语音配置分开。只允许本机访问。

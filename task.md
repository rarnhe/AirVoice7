# AirVoice7 开发任务清单 (task.md)

> **目标设备**：2013 iPad Air 1 (`iPad4,1`, A7 `arm64`, 1GB RAM)  
> **目标系统**：iOS 7.x（已越狱）  
> **核心架构**：极薄 UIKit 键盘 Tweak (`AirVoiceTweak.dylib`) + 独立常驻守护进程 (`airvoice7d`: AudioQueue 内存录音 + 静态 `mbedTLS` TLS 1.2/1.3 + `JavaScriptCore` ES5 业务路由)

---

## Phase 0: 工具链准备与 iOS 7 符号侦察

- [ ] **0.1 交叉编译与打包环境确认**
  - [ ] 配置 Theos 环境，准备支持 `arm64` 且包含 iOS 7/8/9 符号表的 SDK（如 `iPhoneOS7.1.sdk` 或使用较高版本 SDK 配合 `-miphoneos-version-min=7.0` 弱链接校验）。
  - [ ] 验证基础最小可执行文件编译：确认 `clang -arch arm64 -miphoneos-version-min=7.0` 编译出的 CLI 二进制经 `ldid -S` 签名后可在 iPad Air 上直接运行。
  - [ ] 打通部署脚本（通过 USB `iproxy` + `scp`/AFC2 一键推送二进制、`bundle.js` 并重启进程）。

- [ ] **0.2 iOS 7 键盘与听写私有 API 符号核对**
  - [ ] 从 iPad Air 提取或使用现成 iOS 7.x `UIKit` Header，确认以下类的精确方法签名：
    - `UIDictationController`：`sharedInstance`、听写开关判定方法（如 `dictationEnabled`、`supportsInputMode:error:`）、生命周期方法（`startDictation`、`stopDictation`、`cancelDictation`）。
    - `UIKeyboardLayoutStar` / `UIKeyboardImpl`：确认 `[[UIKeyboardImpl activeInstance] insertText:]` 与键盘收起钩子 `dismissKeyboard`。
  - [ ] 在真机通过 SSH / 日志注入极简测试 Tweak，验证强制开启听写标识后，原生键盘空格键左侧是否正常渲染出麦克风图标。

---

## Phase 1: 静态编译 `mbedTLS` 与网络底座 (`native/tls`)

- [ ] **1.1 交叉编译 `mbedTLS` (`arm64` 静态库)**
  - [ ] 选用 `mbedTLS 3.6 LTS`（原生支持 TLS 1.3 与 TLS 1.2 AEAD / ChaCha20-Poly1305）。
  - [ ] 适配 iOS 7 熵源（Entropy）：关闭对 `getentropy()` 的依赖（iOS 7 无此系统调用），确保启用 `/dev/urandom` 读取（`MBEDTLS_NO_PLATFORM_ENTROPY` 按需核对，默认 Unix `/dev/urandom` 即可工作）。
  - [ ] 产出精简静态库：`libmbedtls.a`、`libmbedx509.a`、`libmbedcrypto.a`（控制总静态增量在 500KB 以内）。

- [ ] **1.2 封装极简 HTTPS 客户端 C/ObjC 接口**
  - [ ] 准备现代根证书包 `cacert.pem`（Mozilla CA Bundle），部署至 `/var/mobile/Library/AirVoice7/cacert.pem`。
  - [ ] 实现支持 `POST` JSON 与 `multipart/form-data`（二进制 WAV 上传）的 HTTPS 请求函数（启用 SNI `mbedtls_ssl_set_hostname`，必填，否则 Cloudflare / DeepSeek / 各大 ASR 网关会握手失败）。
  - [ ] **真机 CLI 冒烟测试**：在 iPad Air 终端独立运行测试程序，成功通过 TLS 1.3 直连 `https://api.deepseek.com/models` 并打印响应 JSON。

---

## Phase 2: 后台无落盘音频采集模块 (`native/audio`)

- [ ] **2.1 基于 `AudioQueueNewInput` 实现 PCM 内存录音**
  - [ ] 链接 `AudioToolbox.framework` 与 `AVFoundation.framework`。
  - [ ] 配置音频会话：`AVAudioSessionCategoryPlayAndRecord`（或 `Record`）配合 `AVAudioSessionCategoryOptionMixWithOthers`，避免录音启动时卡死或切断前台 App 音频。
  - [ ] 设定采样格式：`16000 Hz`、单声道（1 Channel）、`16-bit Signed Integer` Linear PCM（语音识别黄金采样率，录制 10 秒仅占约 320KB 内存）。
  - [ ] 实现环形/动态内存 Buffer 收集音频帧，停止录音时直接在内存头部拼装 44 字节标准 RIFF/WAV Header，**全程零磁盘 `/tmp` 写入**。
  - [ ] 增加超时保护：单次录音最长 60 秒自动截断并释放 `AudioQueue`，防止异常挂起耗尽电量或内存。

- [ ] **2.2 真机录音冒烟测试**
  - [ ] 在 CLI 模式下测试录制 5 秒人声 -> 导出测试 `.wav` 校验音质无爆音/截断 -> 内存泄漏检查。

---

## Phase 3: `JavaScriptCore` ES5 业务宿主与双端口服务 (`airvoice7d`)

- [ ] **3.1 本地 HTTP 服务层 (`127.0.0.1`)**
  - [ ] 使用 POSIX Socket (`kqueue` 或轻量多线程) 监听回环地址（仅绑定 `127.0.0.1`，拒绝局域网外部访问保障安全）：
    - **控制端口 `127.0.0.1:18080`**（供键盘 Tweak 调用）：
      - `POST /start`：触发 `AudioQueue` 开始录音，立即返回 `{"status":"recording"}`。
      - `POST /stop`：停止录音 -> 取得内存 WAV -> 交由 `JSContext` 执行 ASR 与 AI 路由 -> 阻塞或轮询返回 `{"status":"ok", "text":"最终上屏文本"}`。
      - `POST /cancel`：中止当前录音或丢弃在途请求，释放缓冲区。
      - `GET /health`：返回守护进程状态与当前模式。
    - **通用 TLS 升级代理端口 `127.0.0.1:8080`**（可选扩展，供本机其他老 App/脚本复用）：
      - 接收路径前缀转发请求（如 `http://127.0.0.1:8080/https://api.deepseek.com/...`），由 `mbedTLS` 代发 TLS 1.3 请求并原样回传响应头与 Body。

- [ ] **3.2 `JavaScriptCore` 桥接与 ES5 业务层 (`bundle.js`)**
  - [ ] 初始化 `JSContext`，注入同步/回调式原生能力（遵循 Hexagonal 端口边界，JS 层纯业务逻辑，Native 层做 Adapter）：
    - `__nativeHttpRequest(reqObj)`：桥接 Phase 1 的 `mbedTLS` 客户端（支持自定义 Header 与 Base64/二进制音频 Buffer 引用）。
    - `__nativeReadConfig()` / `__nativeLog(msg)`：读取 `/var/mobile/Library/AirVoice7/config.json`（存放 API Key、提示词、唤醒前缀）。
  - [ ] 使用 TypeScript 编写核心路由逻辑，通过 `esbuild --target=es5 --format=iife` 编译为单文件 `bundle.js`：
    - **Step 1 (ASR)**：将内存 WAV 提交至云端高速 ASR 接口（如 SiliconFlow `SenseVoiceSmall` / Groq `whisper-large-v3-turbo`），拿到识别文本。
    - **Step 2 (指令分流)**：
      - 普通听写模式：直接返回识别并微调标点后的纯文本。
      - AI 助手模式：检测开头命中唤醒词（如 `"问一下"`、`"翻译成英文"`、`"润色"`），自动构造 Prompt 调用 DeepSeek API (`deepseek-chat`)，将模型回复作为最终文本返回。

- [ ] **3.3 `LaunchDaemon` 驻留配置**
  - [ ] 编写 `/Library/LaunchDaemons/com.airvoice7.daemon.plist`：
    - 设置 `UserName` 为 `mobile`（确保与 iOS 7 `mediaserverd` 音频会话兼容）。
    - 设置 `KeepAlive = true`、`RunAtLoad = true`，重定向标准错误日志至 `/var/mobile/Library/AirVoice7/daemon.log`（限制日志大小防爆盘）。

---

## Phase 4: 极薄键盘 UIKit Tweak (`AirVoiceTweak.dylib`)

- [ ] **4.1 Filter 与零侵入约束**
  - [ ] 设置 `AirVoiceTweak.plist` Filter 为 `com.apple.UIKit`，确保 Tweak 编译后体积 `< 50KB`，**不链接任何第三方重型库，不在 `%ctor` 中阻塞主线程**。

- [ ] **4.2 唤醒并接管原生麦克风按键**
  - [ ] `%hook UIDictationController`：
    - 覆写听写可用性检查方法固定返回 `YES`，让原生键盘始终显示麦克风键。
    - 拦截 `startDictation`：**不调用 `%orig`**（彻底屏蔽苹果失效服务器弹窗），切换内部状态机为 `Recording`，异步向 `http://127.0.0.1:18080/start` 发送请求。
    - 拦截 `stopDictation`：切换状态为 `Processing`，异步请求 `http://127.0.0.1:18080/stop`。
    - 拦截 `cancelDictation` 及 `UIKeyboardImpl` 的 `dismissKeyboard`：若处于录音中，异步发送 `POST /cancel` 清理后台录音。

- [ ] **4.3 轻量视觉反馈与安全上屏**
  - [ ] 实现极简状态提示（二选一）：
    - 方案 A：复用键盘麦克风按钮高亮态 + 顶部状态栏/键盘上方悬浮极薄 `UILabel` 条（显示 `● 正在聆听...` / `✦ 识别思考中...` / 错误提示）。
    - 方案 B：直接调出原生听写遮罩层并在停止后关闭。
  - [ ] 收到 `/stop` 返回的 `text` 后，`dispatch_async(dispatch_get_main_queue(), ...)` 调用 `[[UIKeyboardImpl activeInstance] insertText:text]` 安全上屏。
  - [ ] **沙盒降级兜底**：测试无网络权限的单机 App 是否因沙盒拦截 `127.0.0.1` 失败；若确需覆盖纯离线单机 App，再将 Tweak<->Daemon 通信替换为 `CPDistributedMessagingCenter`（配合 `RocketBootstrap`）。

---

## Phase 5：双态图标生成

- [ ] **5.1 激活后自动生成图标**
  - [ ] 初始状态基底为一个原始ios7风格的高保真录音话筒，占据图标主要空间，这个话筒表层有栅格。一个黑色剪影小人站在一个倾斜的梯子上，一端在地面，一端搭在话筒上，正在把一个点燃引线的炸药包从格栅缝向里塞。
  - [ ] 成功激活后图标为黑色剪影小人缩在图标角落，双手捂住耳朵。高保真话筒格栅缝透出诡异的光，处于下一个瞬间就要炸得粉碎的时间停留状态。

## Phase 6: 联调、稳定性压测与打包

- [ ] **6.1 典型场景与边界测试**
  - [ ] 多宿主 App 实测：备忘录（系统原生）、Safari 地址栏与网页输入框、MobileSMS、第三方沙盒老 App。
  - [ ] 异常恢复测试：断网/弱网超时（设定 15s HTTP 超时防假死）、连续快速双击麦克风键防抖（Debounce 300ms）、锁屏瞬间自动触发 `/cancel`。
  - [ ] 内存与续航观测：用 `top` / `ps` 检查 `airvoice7d` 常驻 RSS 内存是否稳定在 `< 8MB`，连续触发 20 次语音输入无句柄或内存增长，待机时 CPU 为 `0.0%`。

- [ ] **6.2 Deb 打包部署**
  - [ ] 整理 `DEBIAN/control` 与 `postinst`（安装后自动 `launchctl load` 拉起 `airvoice7d` 并创建 `/var/mobile/Library/AirVoice7/` 配置目录）。
  - [ ] 产出标准 `.deb` 安装包，支持一键重装与热更新 `bundle.js`（修改 JS 业务逻辑无需重新编译 Objective-C / C 代码）。

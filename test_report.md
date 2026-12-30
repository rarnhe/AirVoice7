# AirVoice7 PR #1 本地测试报告

2026-12-31，基线 5039c8a，Linux x64，Node 24.24.0，Theos，iPhoneOS 11.4 SDK，arm64 iOS 7.0 部署目标。GitHub Actions 状态以 PR 当前提交的 Checks 为准。

| 本地执行 | 结果 | 覆盖范围 |
|---|---|---|
| npm ci、npm run check:manifest | 通过 | 依赖和生成文件一致性 |
| npm run typecheck、npm run build | 通过 | TypeScript、ES5 单文件 |
| npm test | 通过 | 架构、JSC 模拟、HTTP、ASR 空文本与标签、取消和 AI 路由 |
| npm test 内的 C 用例 | 通过 | 未接管控制放行、预热、快速完成、重复停止、取消、静音、极值、短录音、奇数长度、超长、逐字节破坏 WAV 头 |
| checkDictation 通过真实 Node 回环 HTTP 调用 | 通过 | 检查 idle → /start → recording → /stop 非空 → idle，使用模拟音频和模拟识别服务 |
| npm run build:ios7 | 通过 | 生成 IPA 和 DEB，分别为 1,223,997 与 1,225,286 字节 |
| 复用 ci.yml 原生包验证步骤 | 通过 | 插件 40,240 字节，小于 51,200。守护进程无 UIKit 依赖，内嵌 plist，麦克风签名项存在，禁用符号检查通过 |

网卡枚举在本地返回权限错误时，Node 使用回环地址。原生构建补齐了 rsync 与 libpopt。没有放宽 CI 体积或符号限制。

## iPad 真机待验

未连接 iPad，未上传真实语音。按 README 的排查步骤分别执行独立录音和键盘听写。检查 [AVT] 的实际类、类型编码、preheat 和 start 命中顺序，确认两次提示音可闻、音量随声音改变、识别文字只插入一次。再测试快速完成、取消、切后台、静音、识别服务错误及关闭开关。系统声音完成回调不能证明扬声器实际发声，签名项不能证明设备授权成功。

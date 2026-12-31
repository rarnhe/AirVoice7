# AirVoice7 模块化原生工程测试报告

2027-01-01，Linux x86_64，Node 24.24，Theos，iPhoneOS 11.4 SDK，arm64，部署目标 iOS 7.0。

| 本地检查 | 结果 |
| --- | --- |
| npm run check:manifest、npm run typecheck | 通过 |
| npm test | 通过。覆盖六个目录及编译清单、控制路由、PCM 电平、录音时长、WAV 校验、诊断脚本成功和空文本路径 |
| npm run build:ios7 | 补齐 rsync 和 libpopt 后通过，生成 AirVoice7.ipa 和 com.local.airvoice7_1.0.0_iphoneos-arm.deb |
| 运行 CI 的安装包验收脚本 | 通过。对比 IPA 与 DEB 中的守护进程和插件，分别逐字节一致。两个包均无 JS，Tweak 39792 字节，守护进程无 UIKit、JavaScriptCore 及被禁符号，内嵌 Info.plist 与麦克风签名检查通过 |

GitHub Actions 独立运行三平台检查、macOS 原生模拟测试与 Linux 交叉编译。以当前提交的 Actions 状态为准。原生模拟测试替换录音与网络，覆盖识别清洗、AI 回退、重复启动、取消、关闭及重新录音。

未连接真实 iPad。未验证实际系统动画、提示音、麦克风权限、云端识别、跨应用上屏或长期内存表现。真机步骤见 README 和 task.md。

## 开始和结束提示音

本地重新运行清单同步检查、类型检查、npm test、npm run build:ios7 和 CI 解包验收，全部通过。已在打包后的 airvoice7d 中确认 jbl_begin、jbl_confirm、begin_record 和 end_record 的引用。

macOS 模拟测试通过替身控制播放完成的时刻，检查开始音结束前不采集、取消及过期回调不误启动、重复完成只启动一次、正常及过短录音均在停止后触发结束音。该测试不播放真实音频。

真机验收时关闭静音并调高音量，检查开始音后说话、点完成后及时出声、断网时结束音仍然播放。使用 USB 设备日志筛选 [AVT] cue，检查播放路径、输出音量、超时及降级信息。

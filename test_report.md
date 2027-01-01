# AirVoice7 模块化原生工程测试报告

2027-01-01，Linux x86_64，Node 24.24，Theos，iPhoneOS 11.4 SDK，arm64，部署目标 iOS 7.0。

| 本地检查 | 结果 |
| --- | --- |
| npm run check:manifest、npm run typecheck | 通过 |
| npm test | 通过。覆盖六个目录及编译清单、控制路由、PCM 电平、录音时长、WAV 校验、诊断脚本成功和空文本路径 |
| npm run build:ios7 | 补齐 rsync 和 libpopt 后通过，生成 AirVoice7.ipa 和 com.local.airvoice7_1.0.0_iphoneos-arm.deb |
| 运行 CI 的安装包验收脚本 | 通过。对比 IPA 与 DEB 中的守护进程和插件，分别逐字节一致。两个包均无 JS，Tweak 57296 字节，守护进程无 UIKit、JavaScriptCore 及被禁符号，内嵌 Info.plist 与麦克风签名检查通过 |

GitHub Actions 独立运行三平台检查、macOS 原生模拟测试与 Linux 交叉编译。以当前提交的 Actions 状态为准。原生模拟测试替换录音与网络，覆盖识别清洗、AI 回退、重复启动、取消、关闭及重新录音。

未连接真实 iPad。未验证实际系统动画、提示音、麦克风权限、云端识别、跨应用上屏或长期内存表现。真机步骤见 README 和 task.md。

## 开始和结束提示音

本地重新运行清单同步检查、类型检查、npm test、npm run build:ios7 和 CI 解包验收，全部通过。已在打包后的 airvoice7d 中确认 jbl_begin、jbl_confirm、begin_record 和 end_record 的引用。

macOS 模拟测试通过替身控制播放完成的时刻，检查开始音结束前不采集、取消及过期回调不误启动、重复完成只启动一次、正常及过短录音均在停止后触发结束音。该测试不播放真实音频。

真机验收时关闭静音并调高音量，检查开始音后说话、点完成后及时出声、断网时结束音仍然播放。使用 USB 设备日志筛选 [AVT] cue，检查播放路径、输出音量、超时及降级信息。

## 光标占位符与共用音频会话

- 本地通过原生交叉编译及包检查。录音停止路径先销毁输入队列，结束音完成或超时后才释放空闲会话。开始音和结束音共用录音器管理的 PlayAndRecord 会话，系统不支持时保留录音优先的降级路径。

## 点击完成后退回桌面的回归检查

本次恢复插件全模块 ARC 和标准链接布局，插件尺寸限制从小于 50 KiB 调整为不超过 64 KiB。保留禁用符号检查。npm test 增加源码检查，防止再次构造私有语音短语、调用原生短语成功代理或关闭 ARC。

macOS 的 tests/result.m 使用模拟键盘和编辑器，运行实际的 FinishVoice 和 AVResult.m。覆盖连续 30 次交付、清理期间停止与取消重入、重复结果、系统先移除及迟到的重复移除、取消、识别失败、清理前和清理中切换输入框、写入后抛出异常及下一次听写。执行结果见同一提交的 GitHub Actions。

尚无设备崩溃栈。请在备忘录和 Safari 中检查点完成后结束音及时播放、光标转圈消失、短句只插入一次、应用保持前台且可继续听写。断网、取消和切换输入框时应无误写。对照 README 的 ASR_SUCCESS 至 SESSION_RELEASE 日志定位中断阶段。

# Interline｜并语

Interline 是一个面向 iPhone / iPad 的长时间设备端双语字幕 MVP。支持语言以设备上可下载的 Apple 语音与翻译模型为准，最低系统为 iOS / iPadOS 26。

## 已实现

- `AVAudioEngine` 持续采集麦克风，不写入原始录音文件。
- `SpeechAnalyzer` + `SpeechTranscriber` 输出临时和稳定识别结果；中日韩优先使用低延迟 `DictationTranscriber` 作为仅显示的增量预览。
- 稳定语句立即写入 SwiftData，避免长会话结束前的数据丢失。
- `TranslationSession` 使用低延迟策略节流翻译未定句并实时显示可替换的粗译；稳定句优先进入正式翻译，过期粗译自动丢弃。
- 句子稳定后才交给 Foundation Models；每个修正任务携带当前句、粗译、最近 5 句原译文和术语。
- 初译与 AI 修正使用两条独立串行队列，AI 不阻塞后续语句初译或语音识别。
- AI 不可用时保留初译，并标记“未经 AI 上下文修正”。没有云端翻译降级。
- 实时识别与目标语言各占一个独立分栏，新内容固定从栏底出现并将旧内容向上推进。
- 全界面采用纯黑内容层与 iOS 26/27 原生 Liquid Glass 控件；主界面仅保留菜单、语言选择和录音控制。
- 历史从左侧菜单滑出并按新到旧排列，长按可重命名或删除；设置入口固定在菜单底部。
- 暂停、继续、结束、电话 / Siri 音频中断提示和音频路由名称更新。
- 本地历史、标题编辑、复制、TXT / Markdown 导出、单条删除和全部清除。
- 字号、Apple Intelligence 上下文修正和屏幕常亮设置；会话与稳定字幕始终实时自动保存。
- 实时页面只保留最近 500 条字幕对象；更早的稳定语句仍保存在 SwiftData，避免 UI 内存无界增长。

## 运行

1. 使用 Xcode 27 或兼容 iOS 26/27 Liquid Glass API 的更新版本打开 `Interline.xcodeproj`。
2. 设置自己的 Development Team 和 Bundle Identifier。
3. 选择支持 Apple Intelligence 的真机（iPhone 15 Pro 或更新机型）。SpeechAnalyzer、TranslationSession 和 Foundation Models 不适合用模拟器做完整验收。
4. 在“准备”页授权麦克风与语音识别，并下载中英文语音及翻译资源。
5. 等待 Apple Intelligence 状态变为就绪。若它暂时不可用，核心初译仍可运行。
6. 完成首次资源准备后，开启飞行模式进行离线验收。

## 验收建议

- 先进行 5–10 分钟冒烟测试，覆盖暂停、恢复、蓝牙麦克风切换和中断。
- 使用电源和 Memory Gauge 进行完整 120 分钟真机 soak test。
- 测试中每隔一段时间强制结束 App，确认已经稳定的字幕仍在历史记录中。
- 在飞行模式下分别验证识别、初译、AI 修正、保存和两种导出格式。

项目没有网络客户端、服务器地址、API Key、账户或订阅代码。首次模型下载由系统框架负责。

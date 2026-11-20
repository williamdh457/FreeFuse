# Mac 播放成熟度与验收记录（2026-11-15）

目标是个人长期主力使用的 Mac 版 Infuse 替代品。Infuse 对照功能与体验，QuickTime/Apple 公开框架对照系统播放行为；保留 FuseCore + 自管 VT + FFmpeg + Metal，不链接/自动回退 mpv。iCloud 暂停、不做 Trakt、家长控制不动。Android 不在本轮修改范围。

2026-11-16 画面续验见 [画面验证报告](picture-validation-2026-11-16.md)：修复 current/potential 余量造成的 EDR 表面反馈切换；补 HLG/P5/P8 像素与 seek 历史检查。保留真实窗口 SDR 中灰差异、60 fps P5 早段掉帧与高级 HDR 缺口，不能称为与 Infuse 全格式等效。

## 当前无声问题

用户现场：Finder 快速打开，AirPods，其他播放器正常；FreeFuse 无声，暂停/跳转偶有滋啦声。用户现有 HEVC 4K + TrueHD 7.1 文件可以产生非静音 PCM；系统 renderer.status 为 rendering、音量 1、未静音。CoreAudio 确认 FreeFuse 的输出设备是当前 AirPods，设备音量非零、未静音。上述指标不能证明耳机实际有声。

第一批串行化与恢复修复后，用户仍反馈无声。因此不能把这些改动称为已经解决了故障。

进一步观察 `/usr/bin/log`：CoreMedia 的 `Resyncing AQ timeline` / `FigAudioQueueTimingShimFlush ... Calling AudioQueueFlush` 在旧供数方式下反复出现，采样窗口内各 4960 条；App 层自动 flush 通知计数仍为 0。说明系统内部重同步不一定通过该通知上报，renderer.status 正常不能作为真实出声的验收。

逐 PCM 段核对结果：解码器输出的 PTS 与累计采样数连续，没有超过一个采样的跳变。TrueHD 每帧仅 40 个采样，48 kHz 下约 1200 次 sample-buffer 提交/秒。新增 `PCMFrameBatcher` 将连续 PCM 合成 1024 采样块，保持样本字节、顺序、声道与时间线；EOF 输出不足一块的尾部，seek/重置丢弃旧尾部，不跨格式/时间跳变合并。相同文件短测降至约 47 次提交/秒，CLI 系统日志采样未再出现该内部重同步。用户随后分别确认：Mac 自带扬声器的立体声 PCM/自动模式，以及 AirPods 自动模式，均正常有声且暂停恢复/跳转后无杂音（见末节）。系统日志与本次有效试听共同支持这次修复，但不扩大为所有格式/设备或 Atmos 验收。

## 已实施的基础修复

- 音频 renderer 的 enqueue/flush/attach/detach/格式缓存与供数启停统一在串行队列；回调不反向同步进入引擎。
- 解码队列由空变非空时通知供数，避免空队列忙轮询；seek 等待匹配 serial，不吞掉中间代的新帧。
- 自动 flush / 输出配置变化后停止旧供数，去抖合并设备事件，按当前时间重新预滚；保留暂停意图。10 秒内最多三次通知恢复，持续失败报错。
- PCM/SWR/解码错误明确上报；拒绝非有限采样、非有限处理设置和不匹配的布局。一次处理使用同一个设置快照，致命失败后不持续刷错误。
- `AudioOutputDiagnostics` 提供实际供数模式、声道标签/采样率、PTS、时钟、音量、静音、峰值/RMS、入队计数、系统状态和恢复事件；不把这些指标当作物理出声证明。
- 设置与播放器高级选项提供自动/立体声 PCM/多声道 PCM。默认自动；立体声仅为明确的兼容选项，不据 AirPods 两个物理声道关闭所有空间化。
- 快速窗口/后台会话的终止快照保留 failureMessage；视频/音乐界面显示失败，不把失败当作正常播完自动跳下一项。
- 媒体信息中可手动导出诊断 JSON；排除任意后台错误、来源 URL 与完整字幕路径。系统显示层的解码状态显示“系统管理”，不误报成软件解码。

## HDR 修复与能力描述

原生 VT 原先只使用流级 ColorInfo，遗漏只在码流 SEI 中存在的母版/MaxCLL。现读取 H.264/HEVC 的 MDCV/CLL，按访问单元捕获 ColorInfo 再提交异步解码；持久状态在 seek/reset/新 extradata 时清理。解析有大小与长度校验，不把后续元数据倒灌给已经提交的旧帧。

既有 600 nit 母版测试先前硬/软解约差 2.9%；本轮 HDR 数值考试已通过该一致性项。SDR 屏为保高光而压缩中间调的两条提醒仍保留，不伪造通过。

`VideoOutputCapabilities` 新增逐格式支持的 supported/unsupported/unknown 判断。macOS 的通用 HDR eligibility + EDR 余量不再推导出 HLG/DV 全格式支持；DV 能力未知时自动走已有 Metal 重建。明确请求系统路径仍用于对照，提交元数据与物理输出认证分开。

## 功能与验收台账

| 领域 | 当前依据与未完成项 | 下一验收门槛 |
| --- | --- | --- |
| 无声/滋啦 | 同文件内置扬声器与 AirPods 已由用户有效确认，见末节 | 其他格式/设备、长期稳定性、物理多声道与 Atmos 独立验收 |
| 快速打开/续播 | 已接直接播放会话；本轮补错误保留 | 多文件、冷/热打开、关闭重开与失败提示实测 |
| PCM 声道/同步 | 既有公式信号考试；新增采样块完整性、恢复与重复打开测试 | 解码、系统下混/空间化、物理输出分别验收 |
| SDR/HDR10 | 数值与参考对照已有；本轮补 SEI 与能力描述 | 当前 App 的显示模式切换及真实屏幕测量 |
| HLG / DV P5/P8 | 已有路径与样片；不能代替所有余量/设备验证 | 动态余量、RPU seek、字幕/显示路线变化 |
| HDR10+ / P7/FEL | Metal 多窗口/完整 trim、P7/FEL 未完整实现 | 获得可核实的参考、片源与显示条件后单独实施；此前明确降级 |
| 字幕 | 文本/ASS 字体与动态效果已有考试 | 真实 PGS/VobSub 与复杂片源、系统/Metal 组合实测 |
| 片库/多版本/离线 | 有实现和历史局部实测 | 当前版本完成扫描、纠错、离线恢复、范围与进度闭环 |
| 来源/云盘 | 常用协议/服务器及十家云盘适配已有；真实账号覆盖不足 | 先验收本人实际使用的来源；MEGA/光鸭保持明确缺口 |
| PiP/AirPlay | 本机 PiP 局部实测；默认音轨及字幕/DSP限制存在 | 所选音轨/字幕继承、真实接收端、返回本地位置与暂停 |
| TV 模式/遥控器 | 已有焦点/搜索/来源等实现 | 实体遥控、语音和连续播放闭环 |
| 独立分发/旧系统 | 当前 Homebrew 依赖存在 macOS 27 vs 15 警告 | 未作为第一版个人验收通过项；后续单独做打包兼容 |

## 验证口径与日志

- 完整自动考试第一轮：`.build/quality-output-reliability/report.{json,txt}`，384.1 秒；画面 54、声音 34、跳转 17、音画 8、字幕 22、抗压 7、HDR 3 通过，HDR 提醒 2、编码器布局跳过 3，失败 0。这是加入 PCM 合并之前的版本，不冒充当前合并版本验收。
- 第二轮完整考试在 590 秒上限主动结束，停在字幕项目，未生成完整 PASS；日志 `/tmp/freefuse-playback-final-quality.log`。不继续扩大长测，后续针对本轮新改动验证音频/同步。
- HDR 针对报告：`.build/quality-hdr-final/report.{json,txt}`；3 通过、2 提醒、0 失败。
- PCM 合并后的最终根包：FuseCore 90 项（1 项条件性跳过）、Backend 21 项（2 项真实服务测试未启用而跳过），失败 0；日志 `/tmp/freefuse-batched-root-final.log`。四种音频各 10 次从头打开、10 次续播，以及 50 次跨 GOP seek/暂停恢复通过；都是静音/系统提交层验收。
- PCM 合并后的音频/同步：`.build/quality-batched-audio/report.{json,txt}`，197.6 秒，声音 34、音画 8 通过，编码器布局跳过 3，失败 0；同目录 `build-manifest.json` 记录 CLI/App SHA-256。
- 最终签名 Debug App 构建通过：`/tmp/freefuse-audio-batching-app.log`；根包 release 构建通过：`/tmp/freefuse-batched-release.log`。实际文件 release 立体声/多声道短冒烟见 `/tmp/freefuse-batched-release-smoke.log`。
- App 的 45 秒系统日志采样也未见内部 AQ 重同步：`/tmp/freefuse-batched-app-coremedia.json`。这不是声学验收。
- 测试信号/PCM tap 在系统音量和空间化之前，静音自动考试不代表 AirPods/功放验收。
- 实际窗口观察到 8→2→8 声道切换保持暂停位置。并行编译/考试时的掉帧不作为日常性能结论。

## 公开依据

- [Apple 音频自动 flush 与重新供数](https://developer.apple.com/documentation/avfoundation/implementing-flexible-enhanced-buffering-for-your-content)
- [Apple EDR 与动态显示余量](https://developer.apple.com/videos/play/wwdc2021/10161/)
- [Infuse 官方能力范围](https://firecore.com/infuse)
- [Infuse 音频/Atmos 能力](https://support.firecore.com/hc/en-us/articles/217735707-Audio-Options-Capabilities)
- [mpv CoreAudio 输出设计](https://github.com/mpv-player/mpv/blob/master/audio/out/ao_coreaudio.c)
- [libplacebo 色调与色域映射对照](https://libplacebo.org/options/)

## 当前试听现场

用户明确说明此前两份问卷填错，相关回答全部作废，不作为不同版本或输出模式的验收依据。重新询问后的最新有效反馈为：含 PCM 合并的新版本在 Mac 自带扬声器上“声音正常，没有杂音”。当时 App 的实际配置为立体声 PCM，因此该反馈确认的是此设备/模式组合；AirPods 与自动下混的后续有效结果见下表；Atmos 仍未验收。

随后已在同一新版本窗口恢复“自动”，HUD 确认源 TrueHD 7.1 的 8 声道 PCM 交给系统处理，输出为 MacBook Air Speakers；切换保持约 47:28 的位置与暂停状态。用户已进一步确认：自动模式在 Mac 自带扬声器上正常有声，暂停恢复和跳转后也没有杂音。这确认了系统对 8 声道 PCM 的本机下混输出，不等同于独立 7.1 扬声器、AirPods 或 Atmos 验收。本轮未通过工具修改系统声音输出、代理或 IPv6。

### 已由用户确认的音频组合

| 输出设备 | App 模式 | 用户有效反馈 | 边界 |
| --- | --- | --- | --- |
| Mac 自带扬声器 | 立体声 PCM | 声音正常，没有杂音 | 不是物理 7.1 输出 |
| Mac 自带扬声器 | 自动（TrueHD 7.1→8 声道 PCM 交系统） | 正常有声，暂停恢复/跳转后无杂音 | 确认系统下混，不代表 Atmos |
| AirPods | 自动 | 用户确认正常有声，暂停恢复/跳转后无杂音 | 本次文件与设备组合通过，不扩大为 Atmos/所有格式 |

### 本次故障验收结论

用户最终确认 AirPods 自动模式也正常有声，暂停恢复和跳转后无杂音。最初无声/滋啦问题在本次实际文件、内置扬声器与 AirPods 上验收通过；代码默认自动，不以强制立体声作为修复完成条件。保留其他格式、设备、长期稳定性、物理多声道与 Atmos 的独立验证边界。此前用户声明填错的两份问卷继续作废。

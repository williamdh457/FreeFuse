# 本机 Infuse 内核观察与 FreeFuse 实现映射

观察日期：2026-11-07。对象是 `/Applications/Infuse.app`，版本8.5.9、构建8.5.5799，主程序包含 arm64 与 x86_64 两个架构。主程序 SHA-256：`5c74cd83464174c718cca533dab7bdd0d8e5334a3bf4d11b191aba91a7461501`。以下均为本地安装包的只读静态观察：Info.plist、动态链接清单、ObjC 类／选择器／方法表、一个很小的方法及其常量。没有启动或注入进程，没有读取账户／媒体库／用户偏好，没有修改应用或解密资源，也未把私有 shader 内容复制到项目。

本文区分三类结论：**确认**表示包中直接可见的结构或指令；**推断**表示依据名称／结构作出的解释；**FreeFuse 实现**是我们自主实现的对应能力，不意味着实现与 Infuse 相同。

## 1. 包与依赖：已确认

`Contents/Frameworks` 中存在 `libavformat`、`libavcodec`、`libavfilter`、`libavutil`、`libswresample`、`libswscale`、`libavdevice`、`libdav1d`、`libbluray`、`libudfread`、`libnfs` 以及 `StratospherixLibSMB` 等 framework。

这确认 Infuse 包含这些组件；**不能仅凭存在就认定某一片源、某个解码器或某条输出路线实际调用了它们**。同样不能由库名推导版本、补丁内容、性能或认证状态。

`Contents/Resources/FCMetalRenderingShader.metal` 与 `FCSharedMetalTypes.h` 确实存在，但本次读到的是二进制／不透明内容，不作为可读 Metal／头文件源码。没有解密或复制其实现。

## 2. 视频选路、HDR 与音频：结构确认，算法未知

本机二进制可见以下类／选择器：

| 本地证据 | 能确认什么 | FreeFuse 落点与边界 |
|---|---|---|
| `FCAVDLAvailabilityChecker`、`layerCanDecodeVideoDescriptor:` | 存在显示层可解码性检查入口 | `PlaybackPolicy`、`SystemVideoRenderer`；实际系统 DV／外接显示效果仍需硬件验收 |
| `FCAVDisplayLayerDecoder`、`passesInitializationChecks:`、`provideSamplesForLayer` | 存在向系统显示层提供 sample 的独立路线 | 我们的 compressed sample-buffer 系统路线；不会把 headless 供帧成功视为 DV 显示正确 |
| `FCVTDecodingSession`、`setupSession`、`decodePacket`、`FCHWDecodingEngine` | 存在 VT 会话与硬解引擎封装 | 我们自主管理 VT session、帧关联／重排、flush、seek 与软件回退 |
| `deviceSupportsNativeHDR`、`gpuSupportsHDR` | 分别存在设备和 GPU HDR 能力入口 | 路线策略／显示能力输入；具体探测条件无法由名称还原 |
| `FCDolbyVisionMetadata` 及 polynomial／MMR 相关类型 | DV 元数据存在多项式／MMR 表达 | 自己的 libdovi 解析、reshaping 和色彩变换；并非复制 Dolby／Infuse 显示管理算法 |
| `FCSampleBufferAudioRenderer`、`updateOutputDeviceSync:`、`queueWasAutomaticallyFlushed:` | 存在系统 sample-buffer 音频输出及设备／flush 响应 | 我们的 AudioOutput、AudioRouteMonitor 和回退处理 |
| `FCMacAudioRouteService`、`setupAudioDeviceUID`、`canUseAtmosPlaybackForStream:playbackRate:routeService:` | 存在 Mac 输出设备与音轨／倍速／路由联合判断入口 | 我们的播放策略按可观测能力判断；送入系统并不证明 AVR 收到 Atmos |

由这些结构可以合理推断：Infuse 会根据内容及设备条件选择系统显示或自有硬解／渲染路线，音频也不只根据 codec 名称判断。但具体分支、错误白名单、超时、DV target trim 与 HDR10+ 算法尚未还原，不能写成“已经复刻”。

## 3. 缓存与重连：一个方法的指令级核对

缓存相关可见证据包括 `FCHTTPInputStreamConfigFactory`、`FCFileInputStream`、`readAheadLimitReached`、`diskCache`、`diskCacheSize`、`diskCacheLock`、`cleanExpiredDiskCache` 和 `backgroundCleanExpiredDiskCache`。这支持“存在配置化预读与磁盘缓存／清理”的判断，**不能据此确定容量、淘汰算法、持久化策略或断网恢复行为**。

为避免只看名称作结论，本次跟踪了 `reconnectionIntervalWithAttemptsCount:`：

1. arm64 方法名字符串地址为 `0x101fff859`，选择器引用为 `0x104a68ed8`。
2. ObjC 方法表把它归属到 **`FCPlexNotificationService`**，实现地址为 `0x1002deca4`，类型编码为 `d24@0:8q16`（返回 Double，参数为有符号整数）。
3. 实现的7条指令把参数与4比较，选取两者较小值，再到 `0x1021af560` 的 Double 表中取值并返回。
4. 该表的5个常量为 **5、30、300、1800、3600**。在非负尝试次数范围内，对应 `table[min(attempts,4)]`；这个小方法自身没有负数保护。

因此，能确认的是 **Plex 通知服务使用上表返回重连间隔**；单位和调用次数语义仍应结合调用点确认。它**不是 HTTP 视频读取器的重连方法**，不能把它的策略当成视频流重连算法。之前仅从“reconnection”名称推测通用网络逻辑是不充分的。

FreeFuse 自主实现：`StreamingCacheConfiguration` 提供 Auto／Limited／Memory Only／Legacy；内存与会话磁盘容量受限，磁盘不超过当前空闲空间的10%，关闭清理并跳过仍持有锁的旧目录；磁盘故障回退内存。HTTP 读取使用有限重试、可取消退避与资源身份检查。**指数退避是本项目的实现选择，不声称来自上面的 Infuse 方法。**

## 4. 服务器转码：会话结构确认

本地可见 `TranscodingQualitySelector`、`TranscodingQuality`、`PlexTranscodingParameters`、`EmbyPlaybackInfoRequest`、`TranscodeSeekInfo`，以及 Plex 的 `universal/decision`、`start.m3u8` 请求路径文字和“Failed to stop replaced transcoding session”日志文字。

这确认存在质量选择、播放信息协商、转码 seek 与替换会话清理相关结构。仅凭这些证据仍无法确定完整请求参数、服务端能力配置、所有重试或心跳规则。

FreeFuse 的对应实现通过各服务器公开协议自行协商，并由后端管理会话。HLS 子资源通过 `NestedHTTPInput`／`HTTPResourceReader` 加载，不将来源凭据交给 FFmpeg 的跨域重定向处理；同源检查、超时、取消、资源数与总内存均有边界。当前整体读取路线限制单 playlist4MB、单 segment64MB、每个 nested reader 总计128MB（含未完成请求预留）。超大单文件 BYTERANGE HLS 与 `crypto+http` URL 不在该路线的已支持范围。

## 5. 光盘与字幕：针对性结构确认

可见 `FCBlurayTimestampGapsHandler`、`FCDVDTimestampGapsHandler`、`FCDVDVideoSet` 的 `determineStartOffsetAndMainPGC`，以及 `IFOHelpers` 的 `logicalSpuStreamForStreamID`。这些说明存在光盘时间戳断点、DVD 主PGC／起始位置及字幕流映射相关处理；不能只用“拼接最大的 VOB 文件”推断其 DVD 语义。

字幕相关可见 `FCFFMPEGSubtitlesDecoder`、`FCASSSubtitlesDecoder`、`FCMetalSubtitleRenderer`，支持将格式解码、ASS 渲染与 GPU 合成分层的解释。具体布局、字体回退、强制字幕判断和复杂 ASS 行为不因这些名字得到验证。

FreeFuse 已按自身格式模型修复／完善光盘与字幕路线；真实光盘、复杂 PGS／VobSub／ASS 仍应以短样片逐项验收。libbluray 能打开某个路径、字幕分支能编译，均不等于所有标题／时间轴／字幕语义正确。

## 6. 复核办法与结论边界

可使用系统工具只读复核：`PlistBuddy` 读取版本、`file` 核对 Mach-O 架构、`otool -L` 查看链接依赖、`strings -a` 按指定类／选择器筛选，以及 `otool -arch arm64 -ov` 获取相对方法表和 `otool -arch arm64 -tvV` 按地址筛出很小的函数。上述虚拟地址只对本次安装的版本／构建有效。

本地静态检查比功能广告多提供了真实的分层证据，但不等于获得源代码。当前落实的是可解释、可测试的对应后端；尚不能据此宣称画质、Atmos 输出、兼容范围、性能或稳定性已与 Infuse 等效。后续应围绕实际失败片源／设备补短测试，不重复扩大长测。

## 7. 界面观察（2026-11-07，只看本机 Infuse 8.5.9 界面）

- 详情页（PrePlayback）：背景图占满内容区上部并向底色渐隐；左列为片名 logo、宽胶囊 Resume 按钮（浅灰轨道上白色填充到续播点）、五个圆形按钮（Mark as Watched / Watchlist / Trailers / Rate / Collections）；右列为 “S1 • E1 - Pilot”、时长/日期/分级描边徽章/分辨率/类型、两行简介 + MORE、TMDB/IMDb/烂番茄/爆米花评分；下方 “Cast and Crew” 圆角方形头像，名字 + 角色两行。
- 工具栏：返回圆钮 + 标题，右侧书签与 “…” 菜单；列表页中间是 All/Synced 胶囊切换，右侧网格模式按钮。
- 主页：首排无标题的大横版卡片（底部贴边橙色进度条，下方粗体标题 + 灰色 “S1 • E1 - Pilot”），其余分区标题粗体、右侧橙色 “See All”；共享以渐变色磁贴显示。空列表为禁止符号 + “Empty Folder”。
- 侧边栏：Home / Library 为带橙色图标的可折叠父级行，子项缩进且图标同为橙色线条风格；搜索框为描边胶囊。
- FreeFuse 对应实现见 App/FreeFuse/Common/Hero.swift（PrePlayHero、PlayCapsule、CircleButton、EpisodeCard、CastTile、PillPicker）。

## 8. 播放函数的指令级复核（2026-11-07）

本次继续只读检查同一安装包的 arm64 方法表与指令，未执行 Infuse、注入进程、读取账号数据或修改 App/ 与播放业务代码。以下结论比第2节的类名观察更强；仍不是获取了原始项目源码。复核工具及临时指令观察位于 `/tmp/freefuse-infuse-audit/`，重启后可能清除。

### 自管 VT 路径：已从实际调用确认

- `FCVTDecodingSession.setupSession`：IMP `0x10027e058`。构造包含 pixel format、width、height、Metal compatibility 的输出字典，在 `0x10027e1b0` 直接调用 `VTDecompressionSessionCreate`，随后设置 `OutputPoolRequestedMinimumBufferCount`。
- 该创建调用的 `decoderSpecification` 参数为 nil。这只能确认此函数未通过创建字典强制硬解；不能外推全部设备选择逻辑。FreeFuse 的 RequireHardware + 检查硬件状态 + 自动回退是本项目自己的策略，不应写成与 Infuse 逐分支相同。
- `decodePacket:bewareInterlacing:discardPicture:skipMode:`：IMP `0x10027e3bc`，在 `0x10027e520` 直接调用 `VTDecompressionSessionDecodeFrame`。这确认存在直接操作 VT 的路线，不只是包内附带 VT 符号。

### 软件解码、解封装与字幕：已确认 FFmpeg 调用

| 调用方 | 实际调用点 | 目标 |
|---|---|---|
| `FCSoftwareAudioDecoder.sendPacketWithContext:` | `0x10013847c` | `avcodec_send_packet` |
| `FCSoftwareAudioDecoder.receiveFramesWithContext:` | `0x100138684`、`0x1001386fc` | `avcodec_receive_frame` |
| `FCSoftwareDecoder.sendPacket:` | `0x100140c30`、`0x100140c68` | `avcodec_send_packet` |
| `FCSoftwareDecoder.receiveMediaUnit:currentTime:` | `0x100140d54` | `avcodec_receive_frame` |
| `FCFFMPEGSubtitlesDecoder.decode:outMediaUnit:` | `0x100084b3c` | `avcodec_decode_subtitle2` |
| `FCFFMPEGDemuxingStream.performOpenOperationWithProbesizeLimit:` | `0x1000814c8` | `avformat_open_input` |

上述调用经短跳转包装到动态导入 stub，已核对目标，不只是根据方法名称推测。59个打包 framework 的动态依赖与主程序导入未发现 mpv/libVLC 委托证据；这不构成“绝无静态/改名/动态加载代码”的数学证明。

### 系统 DV 格式描述：已确认配置装配

`FCHEVCDecodingEngine.createDolbyVisionDescWithHevcDesc:dolbyVisionConf:`，IMP `0x10021f8e8`：读取并复制已有 CM 格式扩展/atoms，取 `dolbyVisionConf.dvccAtom`，写入 `dvcC` 键，再结合配置的 `codecType` 与视频宽高，在 `0x10021fa30` 调用 `CMVideoFormatDescriptionCreate`。这与 FreeFuse 装配 DV 系统格式描述的方向相似，但没有证明两者支持的 profile/level、所有参数或显示效果一致。

### Atmos 选路：已确认实际条件

类 `AudioPlayerModeSelector` 的 `canUseAtmosPlaybackForStream:playbackRate:routeService:`，ObjC IMP `0x1008b0a24`，实际 Swift 逻辑入口 `0x1008b0ae0`：

1. 通常要求倍速严格等于1.0；`isTemporaryChangingPlaybackRate` 标记可绕过这一检查。
2. `stream.codecId` 必须为 `0x15028`（E-AC3）。
3. 要求 `stream.traits` 的 bit0 为真；该 bit 的命名/完整语义尚未核对。
4. 路由条件为 `AVAudioSession.maximumOutputNumberOfChannels > 8`，或 `currentRouteCapabilities` 的 bit0 为真；不能把这个 bit 直接称为 HDMI 原码直通能力。
5. 同时要求设备的 `supportsDolbyAtmos` 判断为真；这是所见消息入口，不宣称为通用公开 Apple 能力探测 API。

所以，Infuse 的 Atmos 选择并不等同于“E-AC3 能被系统解码就启用”。FreeFuse 已有 codec/rate/DSP/rejection 判断，但对端 Atmos 能力仍明确未确认；这一差距不能用类似类名或供帧成功抹平。

`FCAVDLAvailabilityChecker.layerCanDecodeVideoDescriptor:`（IMP `0x100109cf8`）也已读到 codec、transfer、DV signal compatibility、设备 family/model、availableHDRModes 与 dynamicRange 的实际分支。部分内部枚举尚未独立映射，因此不在这里将数值擅自命名为某个 codec/机型，也不能把单个 gate 当作最终输出认证。

仍未确认：Infuse 的完整私有 shader、DV target trim/HDR10+ 全窗口算法，以及是否使用 libdovi。本项目使用 libdovi 是自己的实现选择，不能因为双方都使用 DV 元数据就认定依赖相同。

## 9. 系统显示层（AVSampleBufferDisplayLayer）选路复核（2026-11-11）

只读静态检查同一安装包 arm64 切片：`otool -tvV` 全量反汇编存到 `/tmp/freefuse-infuse-audit/full.asm`，用 `otool -ov` 解析方法表，配合脚本 `find_calls.py`（selector → msgSend stub → 调用点）、`owner.py`（地址 → 所属 ObjC 方法）、`dis.py`（区间反汇编并注解 stub selector）、`cfstr.py`（解 CFString）、`codec_desc_id.py`（从打包 libavcodec 的静态描述表读 codec id）。全程没有执行、注入或修改 Infuse，也没有读账户数据。`/tmp` 下的文件重启后可能被清除。

### 9.1 前提：本机 Infuse 是 Mac Catalyst 版

- `LC_BUILD_VERSION platform 6`（Mac Catalyst），minos 18.0；UIKit 的 `UIDevice` 类别在这里照样生效。
- 打包的 libavcodec 版本是 `FFmpeg n8.0.1-14-gff95688e6f`（Lavc 62.11.100）。**已确认**：它的静态 `AVCodecDescriptor` 表里 `hevc` 的 id 为 173（0xad），`h264` 为 27，`vp9` 为 167，`av1` 为 225。本机 Homebrew FFmpeg 9.0.2 里 HEVC 为 172，差的那 1 来自版本之间的枚举变化。所以第 8 节里比较 0xad 的那一条确实是“HEVC”。

### 9.2 调用链（已确认）

`DecoderFactory`（Swift，`_TtC6infuse14DecoderFactory` 附近，调用点 `0x100489fa0`）按下面的顺序选视频解码器：

1. 有 DV 配置且辅助函数 `0x10033a890` 返回真，或 AV1（0xe1）且 `physicalMemory >> 22 <= 0x1da`（约 1.85 GiB）时，抛 FCPlayerError 7。
2. 读 `options.decoderSelectionOptions`（位掩码，以下记作 opt）；`fakeDecoding` 或 opt bit6 走假解码/AVPlayer 分支，与本题无关。
3. 当 `stream.shouldUseHWDecoding` 为真且 opt bit0 为 0 时：调 `+[FCAVDLAvailabilityChecker shouldUseForVideo:]`；**若 opt bit1 为 1，强制视为 NO**。为 YES 则创建 `FCAVDisplayLayerDecoder`，`outputColorFormatWithInputFormat:forDecoder:` 之后 `openWith:outError:`；打开成功就返回它，**失败只释放错误、不抛出**，接着往下走。
4. `UIDevice.supportsVideoToolbox` 且 opt bit2 为 0 → `FCVTHardwareDecoder`（`setAvoidSoftSwitchToSW:` 取 opt bit3），打开失败同样继续往下走。
5. 若第 3 步选中过 AVDL 但第 4 步因为没有 VT 被跳过 → FCPlayerError 10。
6. 最后用 `FCSoftwareDecoder`：硬解本来允许时会先调 `forbidHWDecoding`，并设置 `deinterlacingMode`。

`shouldUseHWDecoding`（`FCVideoStreamDescriptor`，IMP `0x1001abb6c`）= ivar `hardwareDecodingIsSupported == 1 && !isInterlaced`。**隔行片源不会进 AVDL**。

`shouldUseForVideo:`（IMP `0x100109c78`）= `UIDevice.currentDevice.gpuSupportsHDR && !self.failedToSwitchToHDR && layerCanDecodeVideoDescriptor:`。`failedToSwitchToHDR`（IMP `0x100109cf0`）在本构建里是常量 `return NO`。

### 9.3 设备判断：Mac 上恒为 NO（已确认指令，含义为推断）

- `-[UIDevice hwMachine]`（`0x1001f6120`）读 `sysctl hw.machine`；本机为 `arm64`（`hw.model` 为 Mac17,3）。
- `-[UIDevice deviceFamily]`（`0x10017d868`）按 hwMachine 前缀返回：`x86_64` 或 `arm64` → 5，`iPhone` → 0，`iPod` → 1，`iPad` → 2，`AppleTV` → 3，其余 → 7（最后一次比较的仍是 `x86_64`，实际到不了 4）。所以**第 3 类就是 Apple TV**；Mac 是第 5 类。
- `-[UIDevice fcModel]`（`0x10017d820`）在本构建里：hwMachine 等于 `iFPGA` 返回 0x600，否则返回 0x500。它在 iOS/tvOS 上看来是按机型编码的数值，“型号 > 0x403”可能对应较新的 Apple TV 世代。这一点只是推断：Mac 构建里看不到真实的编码表。
- `-[UIDevice gpuSupportsHDR]`（`0x10021b588`）：第 0 类（iPhone）且 model > 0x10d；第 2 类（iPad）且 model > 0x30c；第 3 类（Apple TV）且 model > 0x402；第 6 类恒真；**其余（包括 Mac 的第 5 类）恒为 NO**。

**结论（来自静态控制流）**：在这台 Mac 上的 Infuse 8.5.9 里，`shouldUseForVideo:` 恒为 NO，DecoderFactory 不会选 `FCAVDisplayLayerDecoder`，HDR10/DV 也走 VT（或软解）+ 自己的渲染。`layerCanDecodeVideoDescriptor:` 的规则实际只在 iPhone/iPad/Apple TV 上生效。这只是静态推断，没有运行 Infuse 去验证；也不排除运行时有方法替换（未发现 swizzle 证据）。

### 9.4 `layerCanDecodeVideoDescriptor:`（IMP `0x100109cf8`）

1. `codecId != 173`（HEVC）→ NO。
2. 读 `+[AVPlayer availableHDRModes]`，用 DDLog 记 `[AVDL] HDR Mode: 0x%lx`。在 iOS/tvOS 上，这个 API 的位含义是 HLG=1、HDR10=2、DolbyVision=4；**原生 macOS SDK 把它标为 API_UNAVAILABLE(macos)**，Mac 上能用的公开替代是 `AVPlayer.eligibleForHDRPlayback`。
3. `trc != 18`（HLG）→ 返回 `dynamicRange != 0`。
4. `trc == 18`：`dolbyVisionConf.signalCompatibility == 4`（DV 8.4）→ 返回 `dynamicRange != 0`。
5. 否则若 `deviceFamily == 3`（Apple TV）且 `fcModel > 0x403` → 返回 `dynamicRange != 0`。
6. 否则返回 `(availableHDRModes & 1) == 1`（辅助函数 `0x1000f78e0`），也就是系统报告支持 HLG。

### 9.5 `dynamicRange` 的计算（`FCVideoStreamDescriptor`，IMP `0x1001abc5c`，已确认）

| 条件（按顺序） | 返回 |
|---|---|
| ivar `pixelFormat` 为 0 或 12（FFmpeg 8 的 yuv420p / yuvj420p，即 8 位 4:2:0） | 0（SDR） |
| `dolbyVisionConf.hasDynamicRange` | 2（DV） |
| `hasHDR10PlusMetadata` | 3（HDR10+） |
| `trcIsHDR(trc)`：`(trc & ~2) == 16`，即 trc 为 16（PQ）或 18（HLG） | 1（HDR） |
| 其余 | 0 |

`DolbyVisionConfiguration.hasDynamicRange`（`0x1006c73f8` → `0x1006c73b0`）= `profile ∈ {5, 8}` 且 DV 配置里的 `trc ∈ {2（未指定）, 16, 18}`。所以 DV P5、P8.1（PQ）、P8.4（HLG）算 DV 档；P8.2（SDR 兼容，trc 为 BT.709）不算 DV，会按 SDR 处理。HDR10+ 单独算一档，但在 `layerCanDecode` 里，非 HLG 只看是否非 0，所以 HDR10+ 和 HDR10 待遇相同。

DV 播放模式（`0x1006c7124`）：`isDoViPlaybackFailed` → 不按 DV 播；P8 且 signalCompatibility 为 4 → 按 DV 播；其余分支会参考 `doviProfile`、`hasMasteringMetadata` 和用户设置 `sharedSettings.dolbyVisionEnabled`（经 `shouldPlayAsDolby`）。`signalCompatibilityForDecoder` 在 `hasMasteringMetadata` 时返回 1，否则返回原值。

### 9.6 AVDL 内部检查与运行时失败（已确认）

- `openWith:outError:`（`0x10012ea08`）：再查一次 codec 是否为 173，要求 `outputDataFormat` 非 0，通过 `engineForVideoDescriptor:` 得到 `FCHEVCDecodingEngine`，设 `avDisplayLayerCompatibleMode = YES`，必须拿到 `formatDescription`（日志 `[AVDL] Can't get format description`），然后注册层错误观察者。
- `passesInitializationChecks:`（`0x10012f490`）**不是能力检查**，而是逐包的起播闸门：没有用关键帧初始化之前，非关键帧包会被 `addEmptyPictureWithDts:pts:skip:` 占位丢掉；第一个关键帧到来时设 `initializedWithKeyFrame`/`movieHasKeyFrames`。iPhone 上另外丢弃 PTS 早于起点的包。
- 层错误观察者（`openWith:outError:` 的 block，`0x10012ecd0` 起）：读 `AVSampleBufferDisplayLayerFailedToDecodeNotificationErrorKey`。AVFoundation 错误 -11847（`AVErrorOperationInterrupted`，进入后台）直接忽略。`isDecoderMalfunctionError` 且尚未处于 `seekToKeyFramesOnly` → FCPlayerError 11（`[AVDL] Detected malfunction error`）。其余错误让 `errorsInARow` 加 1；对 `shouldPlayAsDolby` 且 `signalCompatibilityForDecoder != 0` 的 DV，连续 61 次及以上 → FCPlayerError 5（`[AVDL] Will consider DoVi decoding as failed`）。
- 回退（`Playback_PlayerDelegate playerBuffering:`，`0x10056f72c` 起，按 FCPlayerError 码改 opt 后重开）：码 11 → `setSeekKeyframesOnly:YES`；码 10 → opt |= 0x2（以后不再用 AVDL）；码 5 → opt |= 0x20（看来是不再按 DV 播，推断）；码 4 → opt |= 0x1（不用硬解）；码 3 → opt |= 0x1，或在 fcModel == 0x403 且另一检查为真时 opt |= 0x4 | 0x8。`Playback_Configurator initWithModelContainer:` 加载条目设置后清掉 opt bit2；PiP 恢复路径（`makeStorageHandlerForChunkedBufferAfterPIP:`）会置 bit2。

### 9.7 未发现 / 未确认

- 静态范围内**没有发现**把“系统显示层”直接暴露为用户开关的设置项。opt bit1 只由错误码 10 置位；`Playback_Configurator` 与 `FCPlaybackSettings` 会持久化/复制 opt，但没有逐一追到 UI。
- 在 DecoderFactory 和 AVDL 的检查里**没有发现**对字幕叠加、倍速或画面处理的判断。Infuse 的字幕由独立视图绘制，不依赖视频合成；这一点只是推断。
- `0x10033a890`（DV 拒绝条件）、opt 其余位的命名、码 3 分支里 `0x100418788` 的含义还没有展开。

### 9.8 FreeFuse 的对应实现（2026-11-11，自写，只用公开 API）

规则对齐 9.4、9.5，机型判断换成公开能力探测：`VideoToolbox.VTIsHardwareDecodeSupported(HEVC)`、`AVPlayer.eligibleForHDRPlayback`、`NSScreen.maximumPotentialExtendedDynamicRangeColorComponentValue`。macOS 没有逐模式的 HDR 报告，所以 HLG 可用与否按 `eligibleForHDRPlayback` 推导。**和 Infuse Mac 的差异**：Infuse 在 Mac 上恒走自绘；FreeFuse 在显示与硬件满足条件时，对 HEVC HDR10/DV 选系统显示层。这是按本项目需求作出的选择，不是从 Infuse Mac 还原出来的行为。

实现位置：`PlaybackPolicy.video(preference:codec:color:output:...)` 与 `PlaybackPolicy.dynamicRange`（`Sources/FuseCore/Player/PlaybackPolicy.swift`）；能力探测 `VideoOutputCapabilities.probe/evaluate`（`Sources/FuseCore/Render/VideoOutputProbe.swift`）；`MetalVideoView` 在窗口、屏幕或 HDR 资格变化时上报能力，并把 `SystemVideoRenderer.displayLayer` 按同样的画面比例、缩放和平移规则叠在 Metal 层之上（`allowsSystemVideoLayer = false` 可关闭）。Annex-B 的 hvcC 由 `CompressedVideoFormat.hevcConfiguration(fromAnnexB:)` 从 SPS 解析 profile/tier/level、色度和位深后拼出，DV 用 `makeDolbyVision` 加 24 字节 dvcC。另外修正了 Annex-B 拆包会把 trailing_zero_8bits 算进 NAL 的问题，它曾让 TS 的 extradata 和码流内参数集比较不相等，导致系统路线一启动就回退。

与 Infuse 规则的已知差异：DV 档用 `profile == 5`，或 `profile == 8` 且 transfer 为 PQ/HLG 判断（我们的 TransferFunction 没有“未指定”这一档）；HDR10+ 没有单独分档（结果相同）；没有实现 Infuse 的“DV 连续 61 次解码错误后关闭 DV”，我们在系统层出任何失败时都整体回退 Metal。

# FreeFuse 色彩、亮度与声音对标及 Codex 独立审计记录（2026-11-25）

## 1. 顶尖专业播放器筛选（剔除“水货”）

本次对标先剔除仅套壳 `AVPlayer` / `VLCKit` / 简化 Metal Shader 的项目（常见通病：无真实 DV P5/P7/P8 RPU 重塑、无 `AVChromaLocation` 色度对齐、强制 AC-3 DRC 压扁动态、无 5.1/7.1 缩混防削波或依赖系统黑盒），最终选定 6 个业内公认的真正参考级基线：

| 参考项目 / 引擎 | 为什么属于非“水货”顶尖基线 | 重点对标维度 |
| --- | --- | --- |
| **`haasn/libplacebo` + `mpv --vo=gpu-next`** | 开源色彩科学与 HDR 渲染金标准：精确色域/Bradford 色适应、BT.2390 / 自适应 Spline、场景切换感知动态峰值检测、精确色度 siting、蓝噪声/TPDF 抖动、CoreAudio 无损与缩混控制 | 色彩矩阵、HDR 色调映射、色度定位、动态测峰、同帧 ΔE 实测对照 |
| **`Infuse 8 Pro`（本机 8.5.9 只读审计对照）** | macOS/Apple 生态商业画质标杆：自管 VideoToolbox + FFmpeg、桌面 sRGB ~2.2 SDR 约定（中灰 117，不压暗至 109）、Apple EDR 适配、原始/标准化缩混音量与 AC-3/E-AC-3/Atmos 路由 | macOS ColorSync 呈现约定、多屏 EDR、缩混策略、系统压缩音频直通 |
| **`quietvoid/dovi_tool`（`dolby_vision` 3.4.0）** | 杜比视界 RPU 解析与 CM v2.9 / v4.0 元数据事实标准，含官方 L8 `target_display_index` 与 L10 目标显示规范 | DV P5/P7/P8.1 RPU、L8 预设目标显示表、母版峰值中性锚点 |
| **`VLC 4.0`** | 多端独立视频输出管线（含 `libplacebo` 与 Apple sample-buffer 路径）、全像素格式（RGB/YUV/浮点）与流媒体/光盘兼容标准 | 全像素格式覆盖、打包/平面 RGB、BT.2020 CL、线性/影院传递函数 |
| **`Kodi`（ActiveAE + PAPlayer）** | 家庭影院音频工程标杆：禁用 FFmpeg 默认 AC-3 DRC、精确多声道声道映射、ReplayGain 增益与峰值防削波、高质量重采样与无爆音缩混 | AC-3/E-AC-3 DRC、ReplayGain + 峰值保护、声道布局与重采样排空 |
| **`FFmpeg` / `LAVFilters`** | 全封装/编解码/元数据/静态与动态 HDR side-data 规范参照 | 帧级色彩覆盖、静态/动态 HDR 元数据、软解与 swscale 色彩一致性 |

> 注：热门开源壳项目如 **IINA**（受限于旧版 `libmpv` OpenGL 渲染 API，尚未全面切换 `gpu-next` Metal/Vulkan）与 **KSPlayer**（以 `AVSampleBufferDisplayLayer` 黑盒为主、自定义 Metal 色彩科学较浅）仅作生态参考，不作为核心技术标杆。

---

## 2. 本轮发现的既有核心短板与实施升级

### 2.1 色彩科学与传递函数
- **macOS ColorSync 中灰对齐 Infuse / mpv**：将 BT.709 SDR 表面标签从 `CGColorSpace.itur_709`（macOS ColorSync 按 ~2.4 压暗导致中灰 117 变 109）统一至 `CGColorSpace.sRGB`（中灰 117→117，与 Infuse 8 Pro 及 mpv `gpu-next` 桌面呈现一致）；Display P3 SDR 标记为 `displayP3`，BT.2020 SDR 标记为 `itur_2020_sRGBGamma`，DCI-P3 在广色域屏转换至 Display P3。
- **扩展色域原色与 Bradford 色适应**：新增 `BT.601 PAL (BT.470BG)`、`DCI-P3 (SMPTE 431)`、`SMPTE 240M` 矩阵及 `SMPTE ST 428-1 (2.6)` / `Linear` 传递函数；`ColorMath.gamut(from:to:)` 在白点不同（如 DCI-P3 影院白点 → D65）时执行标准 **Bradford 锥体色适应变换**。
- **精确 CIE Y 亮度权重**：用目标/源原色精确 CIE Y 行替换硬编码 BT.709 系数，覆盖 HLG OOTF、色域压缩及画面调色。
- **BT.2020 恒定亮度（`.bt2020c`）独立解码**：在 `ColorMath.swift` + `video.metal` 按 ITU-R BT.2020 / BT.2380 恒定亮度公式独立解算（`1.9404/1.5816` 与 `1.7184/0.9936` 非对称色差缩放 + 线性域 G 通道重建），并由 `PlaybackPolicy` 明确路由至 Metal。
- **奇偶尺寸精确色度定位（`AVChromaLocation`）**：实现 `chromaUVTransform`（同时传递 `offset` 与 `scale`），兼容 `left` / `topleft` / `center` / `bottomleft` 等全部定位与奇数尺寸 4:2:0 / 4:2:2，并同步作用于 DV Profile 7 FEL 增强层采样。
- **零均值 ±1 LSB TPDF 抖动**：在 8-bit 目标（`.bgra8Unorm` / `.bgra8Unorm_srgb`）对高位深或经过色彩/色调映射的画面执行两路独立无关伪随机差值 TPDF 抖动，消除色带同时保持 8-bit SDR 直出逐位精确。

### 2.2 亮度、HDR / EDR / 杜比视界 / HDR10+ 与多屏适配
- **多屏物理色域与参考模式适配**：`MetalVideoView` 动态检测屏幕真实 `DisplayGamut`（`sRGB` / `Display P3` / `BT.2020`）与 `maximumReferenceExtendedDynamicRangeColorComponentValue`；广色域 SDR 屏（如 MacBook Air / P3 SDR 显示器）保留 `extendedLinearDisplayP3` 完整 P3 色彩体积而不再裁切到 sRGB；Apple 参考模式下自动按 100 nit 参考白对齐并将有效峰值上限收敛至 `referenceHeadroom`。
- **自适应 $C^1$ 连续 Spline 色调映射**：新增 `ToneMapping.spline`，基于场景平均 PQ 自适应膝点，采用跨左右两段的联合 Fritsch–Carlson 圆约束保证严格单调与 $C^1$ 斜率连续，并在 `dstPeak -> srcPeak⁻` 平滑收敛至恒等映射（零跳变）。
- **HDR10+ 目标显示适配与多窗口修正**：读取 `targeted_system_display_maximum_luminance`，在低于、等于、高于作者目标亮度及趋近源峰值时全段连续且严格达到 `dstPeak`（无峰值下陷与平顶）；按 SMPTE ST 2094-40 Annex B 在线性 `maxRGB` 域求解并按 §B.6.4 修正加权平均模式在局部窗口中心的权重（消除全局 50% 稀释）。
- **杜比视界 L8 官方预设表与中性锚点**：同步 `quietvoid/dovi_tool` 2.3.4 官方 CM v4.0 L8 `target_display_index` 预设表（修正索引 `1=100 nit BT.709`、`27=600 nit P3`、`48=1000 nit P3`、`37=2000 nit P3`，过滤 `16/18/21/42` 影院预设及无 L10 的未知索引）；在高于最高显式 trim 的 `sourceMaxNits` 处插入隐式中性锚点并平滑过渡黑位 `effMinPQ`，避免高亮度 HDR/XDR 屏套用 100-nit SDR trim。
- **场景切换感知动态峰值检测（`PeakDetector`）**：同时支持硬件 `CVPixelBuffer` 与软件 `AVFrame`（PQ/HLG 共享精确 `hlgPeakNits` 与系统 gamma），99.5 分位过滤孤立噪点，切镜立即重置无泵浦拖尾，按帧对象身份缓存避免重复绘制二次推进 IIR。
- **色域压缩上界连续性**：`gamut_compress` 溢出区去饱和量改为 `0.35 * overshoot`，在 `mx == peak` 处连续趋零，消除色域边界跳变；非 BT.2020 HDR（如 P3 PQ/HLG）采用源原色亮度比色调映射。

### 2.3 全像素格式与字幕管线适配
- **原生平面 RGB 与浮点 RGB / 打包 RGB 修复**：原生零拷贝上传 `GBRP` / `GBRP10LE` / `GBRP12LE` / `GBRP16LE` 与浮点 `GBRPF32LE`（`.r32Float`）；打包/含 Alpha/大端 RGB 无损转 `GBRP16LE` 并保留源 limited/full range 语义；拒绝非三独立平面（如 `NV21`）与负 linesize 进入直传分支，强制校验 `sws_scale == h`，并为打包 YUV（`YUYV422` 等）显式设置 `sws_setColorspaceDetails`。
- **字幕 Revision 级按需重绘与广色域 SDR 适配**：`SubtitleOverlay` 使用精确 sRGB EOTF/OETF 并支持广色域 SDR 目标色域转换；以 `preparedRevision` / `presentedRevision` 配合 `MetalVideoView` 提交确认，彻底消除静止字幕时 60/120 Hz 空转重绘，且 `nextDrawable() == nil` 跳过绘制时不丢字幕更新；全局设置更新同步写入副字幕并保留 `topAligned`。

### 2.4 音频保真、直通与多格式适配
- **禁用 FFmpeg AC-3 / E-AC-3 隐藏默认 DRC**：打开解码器时显式设置 `drc_scale=0`，恢复与 Infuse / mpv / Kodi / 源码直通一致的完整电影动态范围。
- **5.1 / 7.1 缩混防削波与响度标准化解耦**：修复 App 将“缩混音量=标准化”误接到 `loudnorm` 的历史缺陷；现准确映射为 `rematrix_maxval=1.0`（防爆音矩阵归一），原始模式保留完整声道电平并在峰值超限时自动启用柔限幅；新增独立 `响度标准化（−16 LUFS）` 开关。
- **ReplayGain + 峰值保护 + 双向路由**：解析 `AV_PKT_DATA_REPLAYGAIN`（含长度校验及 peak 字段）、流/容器 `REPLAYGAIN_*_GAIN/PEAK` 与 Opus RFC 7845 `R128_*_GAIN`（严格 `Int16` Q7.8），正增益按 peak 自动防削波封顶；仅当当前音轨存在有效非零 ReplayGain 时才切换 PCM，无标签音轨和纯缩混设置均保留 E-AC-3 Atmos 源码直通；音乐窗口在 `engine.open` 之前即应用 ReplayGain 与 EQ（首采样零延迟生效）。
- **E-AC-3 可变包长与 Core Media 修复**：E-AC-3 ASBD 设置 `mFramesPerPacket=0` 使 Core Media 真正采纳 `mVariableFramesInPacket`，并按 ETSI TS 102 366 解析同步帧头（精确区分 `256/512/768/1536` 采样及跳过 `strmtyp=1` 依赖 Atmos 子流），全量校验 Core Media 返回状态。
- **Hi-Res 采样率整数降频、重采样排空与声道标签**：`>384 kHz` 流（如 DSD256 705.6/768 kHz）整数倍安全降频至 352.8/384 kHz；EOF 时排空 `swr_convert` 尾部样本防止截断；`AudioChannelMapping.labels` 补齐全部高度/宽声道/LFE2 标签，并按实际是否含侧环绕（而非总声道数 `>=7`）区分 `5.1.2` 与 `7.1` 的后置/环绕标签；夜间模式 `acompressor` 增加 `:link=maximum` 防止多声道声场漂移。

---

## 3. Codex `gpt-6.2-sol`（`xhigh`）独立审计与闭环结果

以只读沙盒调用本地 Codex `gpt-6.2-sol`（`model_reasoning_effort="xhigh"`，消耗 291,848 tokens）对本轮全部 27 个改动文件进行对抗式审计：

- **P0 严重故障**：**0 项**。
- **P1 高影响问题（10 项，全部核实为真问题并已 100% 闭环修复 + 增补反例回归测试）**：
  1. `tonemap_bezier_adapted` 在 `targetDisplay < dstPeak < srcPeak` 出现峰值下陷与 `maxRGB` vs `ICtCp` 映射域问题 → 已修正为归一化连续适配 + 线性 `maxRGB` 域求解。
  2. HDR10+ 多窗口加权平均在局部窗口中心混入 50% 全局曲线 → 已按 ST 2094-40 §B.6.4 修正权重归一化。
  3. Dolby Vision L8 `target_display_index` 预设表错误（如 `1/27/42/48`） → 已对齐 `dovi_tool 2.3.4` 官方表并排除影院预设与未知索引。
  4. `tonemap_spline` 在 `D -> S⁻` 出现中间调跳变及 pivot 两侧切线不等 → 已改为 `comp` 平滑恒等收敛 + 联合 Fritsch–Carlson $C^1$ 约束。
  5. SDR `.linear` 与 DCI `SMPTE 428 (2.6)` 未解源传递函数及帧级 SDR 覆盖缺失 → 已完整补齐源 EOTF 线性化与帧级覆盖。
  6. 打包 RGB 强写 `fullRangeOverride=true` 破坏有限范围 RGB，及浮点 `GBRPF32LE` 误上传为 `.r16Unorm` → 已保留源 range 语义并原生支持 `.r32Float`。
  7. `.bt2020c` 恒定亮度复用了 NCL 矩阵及 `.smpte240m` 缺失 CV 矩阵扩展 → 已实现独立 BT.2020 CL 着色器解码、路由至 Metal 并补齐 `kCVImageBufferYCbCrMatrix_SMPTE_240M_1995`。
  8. Core Media 在 `asbd.mFramesPerPacket=1536` 时忽略 E-AC-3 `mVariableFramesInPacket` → 已改为 E-AC-3 `mFramesPerPacket=0` + ETSI TS 102 366 帧头解析与全状态校验（本机 Core Media API 实测 256/48000s = 5.33ms 通过）。
  9. ReplayGain 开启时系统压缩音频可绕过增益 → 已在 `PlayerEngine` 路由前解析实际有效增益并支持双向切路。
  10. `MusicPlayer` 在 `engine.open` 预滚之后才应用 ReplayGain/EQ → 已提前至 `beforeOpen` 钩子在打开前生效。
- **P2 / P3 项闭环**：一并修复了 `apply_dovi_trim` 中性锚点黑位跳变、奇数尺寸色度缩放偏移（`W=5, C=3` 精确对齐 `0/1/2`）与 FEL EL 色度定位、`NV21`/负 stride/`sws_scale` 返回校验、`PeakDetector` HLG 模型统一与同帧缓存、`gamut_compress` 边界 $C^0$ 连续性、非 BT.2020 HDR 亮度比映射、参考模式 `referenceHeadroom` 封顶、Spline/动态测峰自动路由 Metal、字幕 `preparedRevision`/`presentedRevision` 防丢帧与副字幕同步、`swr` EOF 尾样本排空、ReplayGain peak 保护与 Opus `Int16` 校验、`5.1.2` 声道标签判别、真无关双通道 TPDF 抖动，以及 UI 标注准确性（`Spline（自适应曲线）`、`响度标准化（−16 LUFS）`）。

---

## 4. 修复后全量实测验收结果

| 验证项目 | 结果 | 关键实测指标 |
| --- | --- | --- |
| **`FuseCoreTests` 单元测试** | **189 项通过，1 项跳过（缺本地对话对齐样本），0 失败** | 含全部 16 项新增色彩/多屏/HDR/DV/音频及 Codex 反例回归测试（`ColorAudioParityTests`） |
| **`BackendTests` 单元测试** | **27 项通过，2 项跳过（需测试服务器），0 失败** | 播放策略、会话、可用性、协商播放、在线字幕等全通过 |
| **macOS App 构建** | **编译成功** | `./scripts/build_app.sh` → `.build/app-dd/Build/Products/Debug/FreeFuse.app` |
| **自动画面质量考试（`--video`）** | **54 / 54 PASS，0 提醒，0 失败** | 18 种编码/色域/传递/范围/位深（H.264/HEVC/VP9/AV1/ProRes/MJPEG/MPEG-2/4/FFV1/WMV2，709/601/2020/PQ/HLG）+ 18 项硬软解一致（8-bit/ProRes `inf dB`，10-bit/HDR `74.5–81.5 dB`） |
| **自动音频质量考试（`--audio`）** | **34 / 34 PASS，0 提醒，0 失败，3 跳过（编码器限制）** | AAC / AC-3 / E-AC-3 / DTS / TrueHD / FLAC / Opus / PCM，覆盖 Stereo / 2.1 / 5.1 / 5.1(side) / 7.1 及多音轨切换 |
| **自动 HDR 亮度与高光考试（`--hdr`）** | **3 PASS，2 提醒，0 失败** | EDR 余量 1/2/4/8 单调不倒退、无平顶、饱和色相误差达标、硬软解一致（2 项提醒为 SDR 屏 203 nit 中间调为高光留余地的预期压缩） |
| **`mpv --vo=gpu-next (libplacebo)` 直接同帧对照** | **全部高度一致** | `sdr_709` ΔE **0.10** (47.3 dB)、`sdr_601` ΔE **0.11** (46.1 dB)、`sdr_2020` ΔE **0.16** (47.7 dB)、`sdr_inception` ΔE **0.21**、`dv_p5` ΔE **0.26** (45.0 dB)、`hlg_patches` ΔE **1.43**、`hdr10_patches` ΔE **1.65**、`dv_p81` ΔE **2.62** (饱和度比 **0.980**) |

---

## 5. 诚实的硬件与验收边界

以下边界受限于当前单机环境，**不得**宣称已通过物理硬件认证：
- **物理色度计 / 外接真 HDR 电视 / XDR 参考模式实机**：本机内建屏 `potentialEDR = 2.0`、`referenceHeadroom = 0`，外接 BT.2020 HDR 电视、1000-nit XDR 参考模式及双屏动态拖屏仍需实体显示设备与色度计复测。
- **杜比认证与实体 Atmos 功放 / USB DAC 独占硬件**：DV P5/P7/P8.1 管线与 `libplacebo` 对照误差极低（P5 ΔE 0.26），但路径一致不等于官方 Dolby Vision 认证；E-AC-3 Atmos 空间音频与 >8 声道 PCM 设备输出、USB DAC Hog 独占模式仍需实体 AVR / 声卡验收。
- **真实复杂片源边界**：HDR10+ 多窗口、真实 DV P7 FEL 商业蓝光片源、实时切换 DSP/EQ 无缝交叉淡化仍建议结合真实商业片源持续补充覆盖。

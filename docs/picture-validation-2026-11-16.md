# Mac 画面验证：2026-11-16

目标：按成熟播放器的要求分别验证文件解释、解码后的像素、显示转换、实际窗口与播放节奏。Infuse 是体验与输出对照，不能代替已知答案的信号测试；截图不能证明屏幕的物理亮度、色准或 Dolby 认证。本轮未新增下载、依赖、样片授权或显示硬件。

## 已确认并修复

`MetalVideoView` 之前在尚未开启 EDR 时使用 potential headroom，开启后使用 current headroom；`VideoRenderer` 又在 current 降到 1 时退出 EDR。这样在系统启用 EDR 的过渡期或高亮度设置下，输出配置会从 P3/EDR 切回 sRGB/SDR，下一次又按 potential 开启。这是可复现的配置反馈循环，不是已测量的物理闪烁。

现在 potential 只决定是否启用 EDR 表面，current 决定当前色调映射上限；current 暂时为 1 时仍保持具备能力的 P3/浮点表面。真正的 SDR 屏、关闭 HDR 与离屏 SDR 输出仍退出 EDR。暂停时余量变化超过 0.01 也会重绘。

`DisplayPipelineTests.testEDRSurfaceSurvivesTemporaryUnitHeadroom` 修改前失败，修改后通过。另一个实际 MetalFX 读回测试验证 16/64/128/192/235 五档平坦灰阶，超分前后误差不超过 2 个码值；没有根据截图猜测 MetalFX 改坏灰阶。

## 自动信号与像素验证

| 项目 | 本次结果 | 证明范围 |
| --- | --- | --- |
| 18 种视频变体：硬/软解与彼此对照 | 54 项通过 | 709/601/2020、有限/全范围、无标签推断、8/10 bit、PQ/HLG 等现有公式样片 |
| PQ 灰阶/饱和色，余量 1/2/4/8 | 3 通过，2 提醒，0 失败 | 数值单调、高光层次、灰阶/色相与硬软解静态 HDR 元数据一致性 |
| HLG、DV P5、P8.1 像素 | 新增针对测试通过 | 每份既有样片在余量 1/1.02/2/4/8 的浮点像素有限、有界；硬软解 PSNR >45 dB；前后跳转回原帧后像素逐值一致 |
| 与 mpv gpu-next/libplacebo 的 SDR 同帧对照 | 4 项通过 | 709/601/2020/真实 Inception，平均 ΔE 0.14/0.16/0.25/0.29；这是渲染对照，不是屏幕色度计测量 |
| FuseCore 全套 | 93 项，1 条件性跳过，0 失败 | 对应本轮行为修改后的内核测试；最后追加计时/诊断字段另经编译与针对测试 |

PQ 两条提醒不能删除：SDR 余量 1 为保存高光，会压缩接近参考白的中间调；197 nit 测试点在不同模拟余量下分别落到 154～197 nit（1000 nit 母版）或 168～197 nit（600 nit 母版）。100 nit 以下差异不超过 2%。这不是所有 HDR 观感都已通过的结论。

报告：`.build/quality-picture-fixed-20261116/report.{json,txt}`、`.build/quality-reference-20261116/report.{json,txt}`；日志 `/tmp/freefuse-display-before.log`、`/tmp/freefuse-display-after.log`、`/tmp/freefuse-picture-core-final.log`。没有重新扩大完整长压测。

## 真实窗口对照

- 用既有 709 静态色块派生的 60 秒重复片分别打开 Infuse、FreeFuse、QuickTime。QuickTime 使用相同视频码流的 MP4；未重新编码。FreeFuse 的窗口→全屏→窗口可显示相同色块，比例和黑边随屏幕尺寸改变。
- 三个 App 的截图中灰数值确实不同，约为 FreeFuse 109/110/109、Infuse 117/118/117、QuickTime 128/129/128。这是该位置截图 RGB，**不是色度计亮度，也不是原始视频码值**。源色块是约 46% 中灰，不能误当 50% 灰。
- 差异与传递曲线/显示约定不同相符，但尚未建立统一显示标定，不能据此宣称谁绝对正确，更没有把它写成“色差已修复”。后续需统一目标传递、参考白、窗口大小、显示设置与截图色彩约定，再验收窗口颜色。
- Infuse 与新 FreeFuse 都已打开保留 DV P5 配置的重复样片，观察到正常紫色测试图案；FreeFuse HUD 确认 `Metal-DV-reconstruction-and-tone-mapping`，没有把系统未知的 DV 能力冒充支持。截图不是精确同 PTS、同 EDR 条件的定量认证。
- 第一次普通转封装丢失 dvcC，结果退为 SDR 并出现错误青色，**已排除该派生文件的所有 DV 对照结论**。后续派生采用 FFmpeg `-strict unofficial` 并由 ffprobe 核实 Profile 5/RPU/BL 配置；原始两份 DV 样片未修改。无配置的错误派生片已清理。

截图与派生信号在 `.build/picture-validation/`。它们只用于本机工程验证。

## 帧节奏：仍未完全通过

12 秒 60 fps P5 实际 Metal 窗口测试出现持续掉帧；另一次始终可见窗口也发生早期掉帧，不能仅归因于被遮挡。增加了真实回调数、CPU 编码耗时、`nextDrawable` 等待、GPU 耗时、窗口可见/激活状态；名义显示刷新率 60 不再被单独作为“实际输出 60 帧”的证据。

显示链现在明确请求当前屏幕刷新节奏。8 秒复测最后 4 秒呈现计数每秒约增加 60、掉帧数保持 56；但启动与前段仍有丢帧，**不宣布性能问题已经解决**。记录中的 GPU 通常约 0.5～5 ms，部分 CPU 时间主要花在等待 drawable；仍需继续检查冷启动、主线程/显示提交调度及真实 App 负载。

日志：`/tmp/freefuse-p5-window.log`、`/tmp/freefuse-p5-window-profile.log`、`/tmp/freefuse-p5-window-visible.log`、`/tmp/freefuse-p5-window-cadence.log`。这些短采样不构成普遍性能基准。24 fps Inception 对照在早段累计 4 次丢帧后，后续计数未再增加，见 `/tmp/freefuse-sdr-window.log`。

手动导出的播放诊断升级为 schema 2，新增显示余量、EDR 请求、输出色彩空间和上述计时；字段表示请求/管线状态，不声称屏幕实际应用了 HDR/DV。

## 达到长期主力标准前的剩余门槛

1. **优先：60 fps HDR/DV 冷启动与帧节奏。** 在可见窗口、没有并行构建的条件下，分开统计启动、稳态、seek/暂停恢复和字幕切换；定位等待与丢帧，修复后再设可重复门槛。
2. **优先：统一 SDR 实际显示对照条件。** 保留本轮已发现的窗口差异，不能用离屏平均 ΔE 很小代替 App 窗口验收，也不能只调 gamma 迎合一份截图。
3. HDR/DV 的当前屏幕外观检查与有参考能力的显示器/色度计验收分开；当前 Mac 屏幕 potential headroom 约 2、reference headroom 0，不具备本轮可验证的参考级母版输出保证。
4. HDR10+ 多窗口/完整目标 trim、DV P7/FEL 完整增强层重建仍未完成。遇到不支持的格式应明确降级；不能用能解码、有 HDR 标签替代完整效果支持。
5. 外接显示、实际系统 DV 输出、真实 PGS/VobSub、HDR 全屏/跨屏/字幕切路由组合仍需分别验收。本轮没有外接显示器或色度计的新证据。

平台依据：[Apple EDR 讲解及 potential/current 区分](https://developer.apple.com/videos/play/wwdc2021/10161/)、[Apple MetalFX perceptual 模式](https://developer.apple.com/documentation/metalfx/mtlfxspatialscalercolorprocessingmode/perceptual)。

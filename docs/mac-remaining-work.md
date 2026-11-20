# Mac 剩余功能接续（2026-11-08）

用户本轮要求：继续补齐 Mac 版当前能做的剩余功能；安卓版在独立会话推进，仅修改 Android/。
iCloud / CloudKit 同步已明确暂停；不做 Trakt，家长控制不动。保持 IPv6 关闭，不改代理；新下载先列来源、文件名、大小并确认；不初始化 Git，不提交；单次长测最多 10 分钟。

## 本轮已完成

- **云盘扩展**：Dropbox 团队 Path-Root / 根迁移重试，个人授权保持默认根；OneDrive 可见多驱动器、remoteItem、指定共享文件夹的添加/取消。共享根与虚拟盘根不允许文件删除/改名，快捷方式管理作用于外层入口。节点配置存在 Keychain，旧来源实例刷新不覆盖新加/移除的入口。细节与公开参考见 [cloud-drives.md](cloud-drives.md)。没有真实账号授权。
- **本地光盘镜像**：`.iso/.img` 统一经 Demuxer 识别，蓝光先尝试 libbluray 直接读；DVD/UDF 由 hdiutil 在私有目录只读挂载，再复用 IFO/VOB。仅卸载此次创建的卷，取消、失败和关闭会回收；工具输出/运行时间有界、不开交互协议或密码提示。生成 UDF 测试实际挂载、验证只读、读取 VOB、探测 MPEG2 并卸载通过。
- **跳过片段**：提取纯状态策略，四模式（关/按钮/5秒可取消/立即）覆盖；暂停/缓冲时冻结倒数，手动跳过或取消后 seek 回去不反复触发，新项目才重置。广告标记只给手动按钮。拒绝非有限时间值，服务器标记保持原片时间线。
- **HLS / AirPlay**：中继准备移到可取消后台任务，切换/关闭清理旧任务，写线程退出后才删片段；HTTP 分块发送、严格 Range、最多32连接，stop 关闭未完成请求。PiP 中继仅绑定 IPv4 loopback，AirPlay 使用 LAN IPv4；不启用 IPv6。保留音量/倍速/暂停意图，准备结束先跨过关键帧预滚，再交接精确位置。
- **外部播放器进度**：后端有带 ID 的外部播放状态，暂停的本地引擎不覆盖 AVPlayer 的进度；关窗/停止/返回保存正确位置，旧 ID 更新被拒绝。服务器转码 HLS 的外部请求保留 nestedHTTP 和原片时间线偏移。诊断将外部 HDR/Atmos 标为未核实，不沿用本地输出结论。
- **原生 Mac 画中画**：改为 AVPlayerLayer + 本机 HLS 中继。已用现有 Inception 样片实机点测：约3.29秒暂停进入系统 Picture in Picture 浮窗、实际出图、浮窗播放/暂停、约6.38秒返回本地窗口且仍暂停、主页显示约13秒剩余。过程中发现的关键帧回退到0秒问题已修复，并补 AVPlayer 精确 seek 测试。
- **App**：系统播放时禁用不适用的音轨/字幕/画面处理/DSP选项并说明限制；修复从详情页点击当前已选侧栏目的地不能返回。实机重复点击“主页”返回成功。来源菜单选本地影库、重启保留、恢复全部来源成功；深色详情页与通用/元数据/合集/播放设置核对，外观恢复自动。没有修改家长控制。

## 验证

最终代码验证（短测，无长压测）：

| 范围 | 结果 | 日志 |
| --- | --- | --- |
| 根包 `FREEFUSE_IT=1 swift test --skip-update` | FuseCore 62 + Backend 20，均通过，无跳过 | `/tmp/freefuse-mac-root-final.log` |
| MediaSources，同样启用既有真实服务 | Swift Testing 85 + XCTest 7，均通过 | `/tmp/freefuse-mac-sources-final.log` |
| MediaLibrary，离线 | Swift Testing 60，通过 | `/tmp/freefuse-mac-library-final.log` |
| 云盘最终针对回归 | 16，通过；包括双实例 Keychain 更新与共享入口取消 | `/tmp/freefuse-mac-cloud-final.log` |
| HLS最终针对回归 | 5，通过；含AVPlayer精准seek、Range、停止连接与取消清理 | `/tmp/freefuse-mac-hls-final.log` |
| 签名 Mac App Debug | 构建通过 | `/tmp/freefuse-mac-app-final.log`、`.build/app-build.log` |
| 根包 `swift build -c release` | 构建通过 | `/tmp/freefuse-mac-release-final.log` |
| 最新release一秒无窗口播放 | 原生VT、22帧、0丢帧，正常退出 | `/tmp/freefuse-mac-release-smoke.log` |

本轮测试复用既有服务和样片，临时 UDF/FLAC 为本机生成。没有下载依赖/样片或拉取镜像，没有改变代理/IPv6，没有 Git 操作。系统 contactsd 的 CoreData 服务错误出现在 NetFS 测试日志中，测试本身通过；没有据此宣称网络或账户验收。

## 仍未实现或未验收

- **同步暂停**：CloudKit 不推进，不需要用户现在配置容器。
- **MEGA 未实现**：独立登录/2FA、节点属性与文件密钥、随机偏移解密和完整性验证不能由现有链接型提供商代替。本轮没有获得新增 SDK/依赖下载许可，也未加入猜测协议实现。**光鸭**没有已核实的公开 API 契约，入口保持禁用。
- **硬件/账号验证**：真实云盘、Plex/Emby转码与Plex通知/评分、NFS实挂、局域网SSDP、AirPlay实际接收端、DV/EDR/Atmos及物理音画同步仍需相应环境；本机 AVPlayer/PiP 通过不替代它们。
- **系统视频限制**：PiP/AirPlay 只支持 H.264/HEVC 转发；使用默认音轨，本机字幕/DV重建/DSP不随输出。未证明远端 HDR/Atmos 元数据应用；不把中继称为全格式无损投屏。
- **光盘**：只覆盖本地未加密镜像/顺序标题；DVD VM/菜单、多角度/交错PGC、完整时间戳间隙修正和复杂真实光盘仍未补全。网络镜像不经此挂载路线。
- **HDR/DV**：本轮没有新增缺少参考对照的 target trim、HDR10+ 多窗口参考变换或 P7/FEL 重建；保持既有能力与明确回退，不扩大等效性结论。
- 深色页面只核对了上述主要入口，未宣称每个弹窗、遥控语音或所有媒体详情组合均已验收。当前Homebrew库按macOS27构建，macOS15/独立分发兼容仍未覆盖。

## 公开接口依据

- [Apple：原生macOS与sample-buffer PiP支持范围（DTS）](https://developer.apple.com/forums/thread/830764)
- [Apple：AVPictureInPictureController(playerLayer:)](https://developer.apple.com/documentation/avkit/avpictureinpicturecontroller/init(playerlayer:))
- Dropbox / Microsoft 原始 API 参考见 [cloud-drives.md](cloud-drives.md)。

安卓版新会话：FreeFuse 安卓版继续补齐，threadId `01a1bc1b-9f5c-76c0-9818-e2d9c22276f7`。它只写 Android/ 和 Android/HANDOFF.md，Mac 会话维护本文件与根交接文档。该会话已报告完成本轮 NFO/插图/元数据、范围、TV文件与来源管理和播放选项，具体以 [Android/HANDOFF.md](../Android/HANDOFF.md) 为准；Mac会话没有改写安卓实现。

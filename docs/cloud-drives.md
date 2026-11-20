# 原生云盘接续记录（2026-11-08）

## 接续位置

Claude Code 会话 `31c8244d-17a5-4c60-ab36-726881c50f07` 于写入
`Cloud/Providers/ChinaProviders.swift` 后额度耗尽。当时提供商文件尚未编译，来源工厂、App 授权和测试尚未接通。
本次保留其共享 API / OAuth / 云盘浏览器分层，完成下面的接线与修复。没有读取 Infuse 的应用密钥。

## 已接通

- 来源类型 `cloud` 和可选 `cloudProvider` 向后兼容持久化；来源 ID 绑定提供商，不允许换类型后复用旧令牌。
- Dropbox、OneDrive、Google Drive、Box、pCloud、Yandex.Disk、阿里云盘、百度网盘、115、123 的提供商适配。
- 设置 → 通用 → 云盘开发者凭据；添加文件 → 云服务 → 配置凭据并授权；文件页来源右键 → 重新授权。
- 标准授权码 + 按提供商选择 PKCE，115 扫码，123 client credentials。浏览器授权使用系统 ASWebAuthenticationSession。
- Google 桌面 OAuth 默认使用 IPv4 loopback：`http://127.0.0.1:0/callback`，端口 0 在运行时替换成空闲端口，默认浏览器完成授权。
  在 Google Console 创建“桌面应用”客户端，并填写其 Client ID / Client Secret（若提供）。回调接收器只绑定 127.0.0.1，
  限制请求大小、连接数量和等待时间，校验 state；不监听局域网、不要求或开启 IPv6。其他支持 IPv4 本机回调的提供商也可填写该地址。
- 提供商需要固定回调时，在凭据编辑器填写其登记的回调。自定义 scheme 默认 `freefuse-oauth://<provider>/callback`；
  手动授权要求完整回调 URL，同时核对 scheme、host、port、path、state 和重复参数。pCloud 只接受 api.pcloud.com / eapi.pcloud.com 区域主机。
- OAuth 令牌和开发者凭据仅在 Keychain；令牌过期提前刷新，并发合并刷新。Google / Box 流在授权被拒绝后强制刷新授权头。
- 浏览分页只有完整结束才提交缓存；重复游标、页数或条目数上限、缺失列表字段会报错，不伪装成空目录。
  Google 共享盘、阿里备份盘/资源库、同名项目映射、目录重命名/删除后的子路径失效及目录身份去重已接线。
  Google 快捷方式播放目标文件，重命名/回收操作作用于快捷方式本身。
- API 响应最多 16 MiB，外挂字幕单文件 4 MiB、每次最多 16 个、会话缓存 64 MiB / 512 项；会话释放时清理。
  API 重定向限定同源；允许跨源的下载重定向仅走 HTTPS，并去掉授权头/Cookie。
- 云盘下载在出队时刷新链接，拒绝后有限重试；含授权头、签名查询或云盘 refresher 的 URL 和 URLSession resume blob
  只放内存，queue.json 使用无凭据占位符。**这些下载重启 App 后必须从来源重新发起**；无凭据普通 HTTP 下载仍可使用磁盘续传。
- Dropbox：从 get_current_account 判断团队根，团队内容请求带 Path-Root；迁移后的 invalid_root 响应有限重取根 ID 后重试。个人/App-Folder 授权沿用默认根，不强制团队覆盖。
- OneDrive：根目录增加“其他驱动器”；节点使用 driveID + itemID 身份，支持 remoteItem/共享盘路径。文件页来源右键→重新授权中，可添加自己已有权限的 OneDrive/SharePoint 共享文件夹链接，并取消固定入口。共享链接本身不保存，节点信息放 Keychain。移除入口不发送云端 DELETE；快捷方式改名/删除作用于外层快捷方式。虚拟驱动器/共享根拒绝文件改名/删除。
- 没有使用 Graph sharedWithMe 自动列出共享内容：该旧接口已弃用，改为用户明确提供共享文件夹链接。无需新的账号权限猜测或内置应用密钥。
- 多个来源实例更新 Keychain 时保留最新令牌和 extra；旧会话刷新不能覆盖新加/移除的共享文件夹入口。

## 验证范围

离线测试使用 URLProtocol / 本地 API 夹具，不代表真实云盘账号验收：

- 10 个提供商的列表/链接响应、HTTP 错误、异常响应字段；有分页的 9 个提供商的续页参数/端点。
- 空页仍有后续游标、冷路径解析、重复/无尽游标失败；文件夹重命名和删除不复用旧子路径。
- OAuth PKCE/state/回调核对、20 个并发调用合并刷新、401 后更新流授权头、115 成功/超时、123 grant。
- 真实 IPv4 loopback 请求：错误 state 返回 400，正确回调成功，超时关闭；没有外部账号授权。
- Keychain、注册表重载和移除、下载队列不含假测试密钥；有界响应。
- 后端本地云盘夹具：扫描 → 视频探测 → 自有播放器实际解码播放；失败子目录保留既有文件；目录循环不重复入库。
- 团队根迁移与个人默认根、OneDrive 多驱动器/共享节点/快捷方式删除目标、固定入口取消不触发远端删除，以及旧实例刷新不撤销配置修改。
- App 已编译并点测云服务入口、Dropbox 授权表单、开发者凭据窗口、缺少凭据时的错误提示。未填写/保存真实云盘凭据或启动真实账号授权。

最新测试结果见 AGENTS.md 追加节及 `/tmp/freefuse-cloud-*-final.log`，不以旧报告代替新验收。

## 保留的缺口

- **真实账号未验收**：各平台应用类型、权限审批、账号等级、限频和下载权益可能限制访问。没有凭据时不能把 mock 通过说成可用性保证。
- **光鸭**：Claude 写入的授权地址和字段有明确“未确认”标记；此次移除了猜测的请求实现，保留灰色入口，待取得可核对的公开契约后再接。
- **MEGA**：未实现。它需要独立登录/2FA、节点密钥和文件属性解密，以及按偏移的 AES-CTR 读取，不能套用链接型云盘冒充支持；按原计划保留为需单独处理的阶段。
- **CloudKit**：用户明确暂停同步，本次没有实现或启用；仍需容器/描述文件及同步引擎。
- Dropbox 团队空间和 OneDrive 共享项目/多驱动器已有实现与离线夹具；这些扩展及云盘原生字幕端点未作真实账号覆盖。OneDrive 只枚举账号可见驱动器与用户指定共享文件夹，不声称穷举所有 SharePoint 站点。
- API 默认重试上限 4 次；429/5xx 有界等待。并非所有提供商的业务错误码都支持自动刷新，部分情况仍需来源右键重新授权。

## 本次核对的公开文档

- [Google：原生应用 OAuth（桌面 loopback、PKCE、token grant）](https://developers.google.com/identity/protocols/oauth2/native-app)
- [pCloud：authorize（区域 hostname）](https://docs.pcloud.com/methods/oauth_2.0/authorize.html)
- [pCloud：Authentication](https://docs.pcloud.com/methods/intro/authentication.html)
- [115：扫码 PKCE（URL-safe challenge、state/status、设备码换 token）](https://www.yuque.com/115yun/open/shtpzfhewv5nag11)
- [115：文件列表（fid/fc/fn/fs/pc、offset/count）](https://www.yuque.com/115yun/open/kz9ft9a7s57ep868)
- [115：下载地址（pick_code、按文件 ID 返回 url.url）](https://www.yuque.com/115yun/open/um8whr91bxb5997o)
- [115：文件更新（file_id/file_name）](https://www.yuque.com/115yun/open/gyrpw5a0zc4sengm)
- [Dropbox：Path-Root 及 invalid_root](https://www.dropbox.com/developers/reference/path-root-header-modes)
- [Microsoft：列出驱动器](https://learn.microsoft.com/en-us/graph/api/drive-list?view=graph-rest-1.0)
- [Microsoft：通过共享链接取得项目](https://learn.microsoft.com/en-us/graph/api/shares-get?view=graph-rest-1.0)
- [Microsoft：sharedWithMe 弃用说明](https://learn.microsoft.com/en-us/graph/api/drive-sharedwithme?view=graph-rest-1.0)

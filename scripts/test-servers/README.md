# FreeFuse 测试服务器

给 `Packages/MediaSources` 的集成测试用的本地服务，全部跑在 docker（OrbStack）里，都以**只读**方式挂载 `Samples/`。

```bash
scripts/run_test_servers.sh up       # 启动并自动完成 Jellyfin 首次向导
scripts/run_test_servers.sh status
scripts/run_test_servers.sh down     # 删掉容器（Jellyfin 配置卷保留，下次 up 会快很多）
scripts/run_test_servers.sh reset    # down，再删掉 Jellyfin 卷和 wsgidav 镜像（下次 up 从头初始化）
```

然后：

```bash
cd Packages/MediaSources && FREEFUSE_IT=1 swift test
```

## 账号

所有服务用同一套测试账号：

| 用户名 | 密码 |
|---|---|
| `ffuser` | `ffpass` |

可以用环境变量 `FREEFUSE_IT_USER` / `FREEFUSE_IT_PASS` / `FREEFUSE_IT_HOST`（默认 `127.0.0.1`）覆盖测试里使用的值。

## 服务

| 服务 | 容器 | 地址 | 说明 |
|---|---|---|---|
| Samba | `freefuse-test-samba`（`dperson/samba`） | `smb://ffuser@127.0.0.1:4450/media` | 共享名 `media`，只读，强制 SMB2 及以上，开了 `fruit` 方便 macOS 访问 |
| WebDAV Basic | `freefuse-test-webdav`（wsgidav，本地构建镜像 `freefuse-test-wsgidav`） | `http://127.0.0.1:8081/` | 只接受 Basic 认证 |
| WebDAV Digest | `freefuse-test-webdav-digest` | `http://127.0.0.1:8082/` | 只接受 Digest 认证（MD5，qop=auth） |
| Jellyfin | `freefuse-test-jellyfin`（`jellyfin/jellyfin:latest`，测试时是 12.4.0） | `http://127.0.0.1:8096` | UDP 7359 用来做自动发现；库：`Movies` → `/media/Movies`，`TV Shows` → `/media/TV Shows` |

wsgidav 的配置在 `wsgidav/basic.yaml` 和 `wsgidav/digest.yaml`，镜像在 `wsgidav/Dockerfile`（python:3.12-alpine，装 `wsgidav` 和 `cheroot`）。

## Jellyfin 首次初始化

`up` 会调用 `jellyfin_setup.py`（只用标准库，`python3 -I` 运行）。这个脚本可以重复运行，做的事情如下：

1. 等 `/System/Info/Public` 能访问；
2. 如果 `StartupWizardCompleted == false`，就依次调用 `POST /Startup/Configuration`（en-US）、`GET /Startup/User`、`POST /Startup/User`（`ffuser`/`ffpass`）、`POST /Startup/RemoteAccess`、`POST /Startup/Complete`；
3. 用 `POST /Users/AuthenticateByName` 登录；
4. 调低续播阈值：`MinResumeDurationSeconds=1`、`MinResumePct=1`。样片只有约 20 秒，按默认配置（300 秒以下的影片不记进度）“继续观看”永远是空的；
5. 如果两个媒体库还不存在，用 `POST /Library/VirtualFolders` 创建，然后调 `/Library/Refresh`；
6. 等到 4 部电影和 5 集剧集都入库。

想手动做的话，打开 <http://127.0.0.1:8096>，按向导走一遍，用户名和密码用上面那套，再添加两个库，路径分别填 `/media/Movies` 和 `/media/TV Shows`。

> **Jellyfin ≥ 10.11 / 12.x 要注意：** 旧的认证方式默认是关闭的：`X-Emby-Authorization` 头、`X-Emby-Token` 头和 `?api_key=` 都不再认，登录时如果只发 `X-Emby-Authorization`，会得到 400（`request.App` 为 null）。必须用 `Authorization: MediaBrowser Client="…", Device="…", DeviceId="…", Version="…", Token="…"`，或者在 URL 里带 `?ApiKey=`。另外头里的值要做 URL 编码，否则设备名里有非 ASCII 字符（比如 “wang的MacBook Air”）时整个头都解析不出来。`JellyfinSource` 会把两套头都发上，同时兼容 Emby。

## macOS SMB 的一个怪癖

macOS 对同一台服务器只开一个 SMB 会话，这个会话在卸载后还会保留大约 1 秒。在这期间，用**错误密码**挂载也能成功，`kNetFSForceNewSessionKey` 也没用。集成测试因此先测错误密码，再做正常挂载。

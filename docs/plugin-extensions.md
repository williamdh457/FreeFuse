# FreeFuse Mac 插件扩展接口

插件继续通过原有清单声明权限。用户批准当前脚本后，设置的「插件」页会显示可浏览的来源和配置。播放侧栏的「插件」页显示可用字幕、弹幕及配置面板。插件停用后，尚未返回的调用会取消。

| 权限 | 注册入口 | 方法与返回值 |
| --- | --- | --- |
| `source.read` | `ff.source.register({id, name, list, resolve, read})` | `list({parent})` 返回 `[{id, name, isDirectory}]`，根目录的 `parent` 为 `null`。`resolve({id})` 返回 `{size}`，单位为字节。`read({id, offset, length})` 返回准确长度的 Base64 字符串。`offset` 是十进制字符串，单次 `length` 最多 40 KiB。 |
| `metadata.provide` | `ff.metadata.register({id, name, search})` | `search({title, kind, year, id})` 返回 `[{id, title, year?, overview?}]`。手动选择结果后，查询会携带该结果的 `id`。 |
| `subtitle.provide` | `ff.subtitle.register({id, name, search, download})` | `search({title, languages, year?, season?, episode?, imdbID?})` 返回 `[{id, title, format}]`。`download({id})` 返回字幕文本，支持 `srt`、`ass`、`ssa` 和 `vtt`。 |
| `danmaku.provide` | `ff.danmaku.register({id, name, fetch})` | `fetch` 接收与字幕搜索相同的影片信息，返回 Bilibili 格式的 XML 文本。 |
| `ui.panel` | `ff.ui.registerPanel({id, title, fields, update?})` | 字段为 `{key, label, type}`，类型支持 `string`、`number`、`boolean` 和 `secret`。`update({key, value})` 接收用户保存的值。密钥、密码及 `secret` 字段用钥匙串存储。 |

扩展方法可以直接返回 JSON 值，也可以使用第二个参数 `respond` 异步返回。异步方法应返回 `undefined`。每次请求、响应的 JSON 上限为 64 KiB，每个方向最多 16 个在途请求，等待上限为两秒。来源读取通过沙盒返回字节，宿主不会代插件打开返回的 URL。字幕和弹幕也直接返回文本。

`ff.rpc.handle(name, handler)` 注册自定义方法，`ff.rpc.call(name, params, callback)` 向宿主发起有限调用。当前宿主方法 `playback.info` 需要 `playback.read`，返回标题、位置、时长和播放状态。`callback` 接收结果和错误两个参数。

公网请求使用已有 `network` 权限。局域网 HTTP 另需 `network.lan`，并由用户在插件设置里逐一保存精确 IPv4 地址和端口。局域网请求禁止重定向。`ff.http.request` 接收 `url`、`method`、`headers`、可选 `body` 和 `responseType`。显式设置 `responseType: "base64"` 时，二进制响应通过 `bodyBase64` 返回。

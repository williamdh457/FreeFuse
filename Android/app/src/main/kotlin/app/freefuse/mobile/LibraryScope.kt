package app.freefuse.mobile

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.unit.dp
import app.freefuse.FreeFuseApplication
import app.freefuse.model.SourceInfo
import app.freefuse.nav.AppModel
import kotlinx.coroutines.launch

@Composable
fun LibraryScopeBar(model: AppModel) {
    val sources = rememberLoad(model, emptyList<SourceInfo>()) { model.repo.sources() }
    var open by remember { mutableStateOf(false) }
    Row(Modifier.fillMaxWidth().statusBarsPadding().padding(horizontal = 48.dp), horizontalArrangement = Arrangement.End) {
        TextButton(onClick = { open = true }) { Text("${sources.firstOrNull { it.id == model.sourceScope }?.name ?: "全部来源"} ▾") }
        TextButton(onClick = { model.select(app.freefuse.nav.Route.SETTINGS) }) { Text("设置") }
    }
    if (open) ScopeDialog(model) { open = false }
}

@Composable
fun ScopeDialog(model: AppModel, onDismiss: () -> Unit) {
    val sources = rememberLoad(model, emptyList<SourceInfo>()) { model.repo.sources() }
    AlertDialog(onDismissRequest = onDismiss, title = { Text("资料库范围") }, text = {
        androidx.compose.foundation.lazy.LazyColumn {
            item { TextButton(onClick = { model.selectScope(null); onDismiss() }) { Text(if (model.sourceScope == null) "✓ 全部来源" else "全部来源") } }
            items(sources.size) { i ->
                val s = sources[i]
                TextButton(onClick = { model.selectScope(s.id); onDismiss() }) { Text((if (model.sourceScope == s.id) "✓ " else "") + s.name + if (s.online) "" else "（离线）") }
            }
            item { Row(verticalAlignment = Alignment.CenterVertically) {
                Text("隐藏离线内容", Modifier.weight(1f)); Switch(model.hideOffline, model::changeHideOffline)
            } }
        }
    }, confirmButton = { TextButton(onClick = onDismiss) { Text("完成") } })
}

@Composable
fun MetadataDialog(onDismiss: () -> Unit) {
    val store = FreeFuseApplication.instance.store ?: return
    var key by remember { mutableStateOf(store.credentials.secret("tmdb.apiKey") ?: "") }
    var language by remember { mutableStateOf(store.credentials.secret("metadata.language") ?: "zh-CN") }
    var online by remember { mutableStateOf(store.credentials.secret("metadata.online") != "false") }
    AlertDialog(onDismissRequest = onDismiss, title = { Text("元数据与插图") }, text = {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) { Text("在线补全资料", Modifier.weight(1f)); Switch(online, { online = it }) }
            Text("本地 NFO 优先。剧集可用 TVmaze；电影需填写自己的 TMDB API key。服务器已有资料不会被覆盖。")
            OutlinedTextField(key, { key = it }, label = { Text("TMDB API key（可选）") }, singleLine = true,
                visualTransformation = androidx.compose.ui.text.input.PasswordVisualTransformation())
            OutlinedTextField(language, { language = it }, label = { Text("语言，如 zh-CN / en-US") }, singleLine = true)
            Text("TVmaze 数据：CC BY-SA · tvmaze.com；TMDB 数据：themoviedb.org。本产品使用 TMDB API，但未经 TMDB 背书或认证。", style = MaterialTheme.typography.bodySmall)
        }
    }, confirmButton = { TextButton(onClick = {
        store.credentials.setSecret("tmdb.apiKey", key.trim().ifEmpty { null })
        store.credentials.setSecret("metadata.language", language.trim().takeIf { it.matches(Regex("[a-z]{2}(-[A-Z]{2})?")) } ?: "zh-CN")
        store.credentials.setSecret("metadata.online", online.toString())
        store.metadataChanged(); onDismiss()
    }) { Text("保存并更新") } }, dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } })
}

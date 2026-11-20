package app.freefuse.mobile

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.FreeFuseApplication
import app.freefuse.design.PillPicker
import app.freefuse.model.SourceInfo
import app.freefuse.model.SourceKind
import app.freefuse.sources.SourceConfig
import kotlinx.coroutines.launch

private val addableKinds = listOf(
    SourceKind.JELLYFIN to "Jellyfin", SourceKind.EMBY to "Emby", SourceKind.SMB to "SMB",
    SourceKind.WEBDAV to "WebDAV", SourceKind.LOCAL to "本地",
)

private fun placeholder(kind: SourceKind) = when (kind) {
    SourceKind.JELLYFIN -> "http://192.168.1.10:8096"
    SourceKind.EMBY -> "http://192.168.1.10:8096"
    SourceKind.PLEX -> "http://192.168.1.10:32400"
    SourceKind.SMB -> "smb://192.168.1.10/共享名"
    SourceKind.WEBDAV -> "https://example.com/dav"
    SourceKind.LOCAL -> "/storage/emulated/0/Movies"
}

/**
 * 添加共享 (AddShareSheet on the Mac): type, address, account, and for servers the library-mode choice.
 * The connection is tested before saving; the password goes to the Keystore-backed store only.
 */
@Composable
fun AddSourceDialog(onDismiss: () -> Unit, onAdded: (SourceConfig) -> Unit) {
    val store = FreeFuseApplication.instance.store
    val scope = rememberCoroutineScope()
    var kind by remember { mutableStateOf(SourceKind.JELLYFIN) }
    var name by remember { mutableStateOf("") }
    var address by remember { mutableStateOf("") }
    var user by remember { mutableStateOf("") }
    var password by remember { mutableStateOf("") }
    var libraryMode by remember { mutableStateOf(false) }
    var showInLibrary by remember { mutableStateOf(true) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val server = kind == SourceKind.JELLYFIN || kind == SourceKind.EMBY

    AlertDialog(
        onDismissRequest = { if (!busy) onDismiss() },
        title = { Text("添加来源") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                var choosingKind by remember { mutableStateOf(false) }
                androidx.compose.foundation.layout.Box {
                    TextButton(onClick = { choosingKind = true }) { Text("类型：${addableKinds.first { it.first == kind }.second} ▾") }
                    androidx.compose.material3.DropdownMenu(choosingKind, { choosingKind = false }) {
                        addableKinds.forEach { (value, label) -> androidx.compose.material3.DropdownMenuItem(text = { Text(label) }, onClick = { kind = value; error = null; choosingKind = false }) }
                    }
                }
                OutlinedTextField(name, { name = it }, label = { Text("名称（可选）") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                OutlinedTextField(address, { address = it }, label = { Text("地址") }, placeholder = { Text(placeholder(kind)) },
                    singleLine = true, keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri), modifier = Modifier.fillMaxWidth())
                if (kind != SourceKind.LOCAL) {
                    OutlinedTextField(user, { user = it }, label = { Text("用户名") }, singleLine = true, modifier = Modifier.fillMaxWidth())
                    OutlinedTextField(password, { password = it }, label = { Text("密码") }, singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password), modifier = Modifier.fillMaxWidth())
                }
                if (server) {
                    SwitchRow("资料库模式（完整同步元数据）", libraryMode) { libraryMode = it }
                    if (!libraryMode) SwitchRow("在“全部”中显示", showInLibrary) { showInLibrary = it }
                } else {
                    SwitchRow("加入资料库（扫描并刮削）", showInLibrary) { showInLibrary = it }
                }
                error?.let { Text(it, color = MaterialTheme.colorScheme.error, fontSize = 13.sp) }
            }
        },
        confirmButton = {
            TextButton(enabled = !busy && address.isNotBlank() && store != null, onClick = {
                busy = true; error = null
                val loc = address.trim().let { if (server && !it.contains("://")) "http://$it" else it }
                val config = SourceConfig(
                    id = "", kind = kind, name = name.trim().ifEmpty { defaultName(kind, loc) }, location = loc,
                    username = user.trim().ifEmpty { null }, libraryMode = server && libraryMode, showInLibrary = showInLibrary,
                )
                scope.launch {
                    runCatching { store!!.addSource(config, password.takeIf { it.isNotEmpty() }) }
                        .onSuccess { onAdded(it) }
                        .onFailure { error = it.message ?: it.javaClass.simpleName }
                    busy = false
                }
            }) {
                if (busy) CircularProgressIndicator(Modifier.padding(end = 8.dp).size(16.dp), strokeWidth = 2.dp)
                Text("连接")
            }
        },
        dismissButton = { TextButton(enabled = !busy, onClick = onDismiss) { Text("取消") } },
    )
}

private fun defaultName(kind: SourceKind, location: String): String {
    val host = location.substringAfter("://").substringBefore('/').substringBefore(':')
    return when (kind) {
        SourceKind.LOCAL -> location.trimEnd('/').substringAfterLast('/').ifEmpty { "本地" }
        else -> host.ifEmpty { kind.name }
    }
}

@Composable
private fun SwitchRow(title: String, on: Boolean, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(title, Modifier.weight(1f), fontSize = 14.sp)
        Switch(on, onChange)
    }
}

/** Long-press menu on a source tile: rescan / remove (Mac: context menu on the Files page). */
@Composable
fun SourceActionsDialog(source: SourceInfo, onDismiss: () -> Unit) {
    val store = FreeFuseApplication.instance.store ?: return onDismiss()
    val scope = rememberCoroutineScope()
    var confirmRemove by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var busy by remember { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(source.name) },
        text = {
            Text(error ?: if (confirmRemove) "移除后，此来源的条目会从资料库中删除（不会删除服务器或磁盘上的文件）。" else source.address,
                fontSize = 14.sp)
        },
        confirmButton = {
            if (confirmRemove) TextButton(enabled = !busy, onClick = { busy = true; scope.launch {
                runCatching { store.removeSource(source.id) }.onSuccess { onDismiss() }.onFailure { error = "移除来源失败，请重试" }
                busy = false
            } }) {
                Text("移除", color = MaterialTheme.colorScheme.error)
            } else TextButton(onClick = { store.refresh(source.id); onDismiss() }) { Text("重新扫描") }
        },
        dismissButton = {
            if (!confirmRemove) TextButton(onClick = { confirmRemove = true }) { Text("移除来源", color = MaterialTheme.colorScheme.error) }
            else TextButton(onClick = onDismiss) { Text("取消") }
        },
    )
}

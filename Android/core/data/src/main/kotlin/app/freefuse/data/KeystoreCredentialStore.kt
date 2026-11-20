package app.freefuse.data

import android.content.Context
import android.content.SharedPreferences
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import app.freefuse.sources.CredentialStore
import app.freefuse.sources.ServerSession
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

/**
 * Passwords, server tokens and API keys, encrypted with an Android Keystore master key
 * (the Android counterpart of the Mac Keychain). Never written to the database or source JSON.
 */
class KeystoreCredentialStore(context: Context) : CredentialStore {
    private val prefs: SharedPreferences = EncryptedSharedPreferences.create(
        context, "freefuse.credentials",
        MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build(),
        EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
        EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
    )

    private fun put(key: String, value: String?) = prefs.edit().apply { if (value == null) remove(key) else putString(key, value) }.apply()

    override fun password(sourceId: String) = prefs.getString("pw:$sourceId", null)
    override fun setPassword(sourceId: String, password: String?) = put("pw:$sourceId", password)
    override fun session(sourceId: String) = prefs.getString("s:$sourceId", null)?.let { runCatching { Json.decodeFromString<ServerSession>(it) }.getOrNull() }
    override fun setSession(sourceId: String, session: ServerSession?) = put("s:$sourceId", session?.let { Json.encodeToString(it) })
    override fun secret(name: String) = prefs.getString("k:$name", null)
    override fun setSecret(name: String, value: String?) = put("k:$name", value)

    fun forget(sourceId: String) { setPassword(sourceId, null); setSession(sourceId, null) }
}

package app.freefuse.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/** Mirrors MediaLibrary.MediaKind (raw values are the database values). */
@Serializable
enum class MediaKind(val raw: String) {
    @SerialName("movie") MOVIE("movie"),
    @SerialName("episode") EPISODE("episode"),
    @SerialName("extra") EXTRA("extra");
}

/** Mirrors MediaLibrary.ExtraKind. */
@Serializable
enum class ExtraKind(val raw: String) {
    @SerialName("featurette") FEATURETTE("featurette"),
    @SerialName("trailer") TRAILER("trailer"),
    @SerialName("behindthescenes") BEHIND_THE_SCENES("behindthescenes"),
    @SerialName("deletedscene") DELETED_SCENE("deletedscene"),
    @SerialName("interview") INTERVIEW("interview"),
    @SerialName("scene") SCENE("scene"),
    @SerialName("short") SHORT("short"),
    @SerialName("other") OTHER("other");

    val defaultTitle: String
        get() = when (this) {
            FEATURETTE -> "Featurette"
            TRAILER -> "Trailer"
            BEHIND_THE_SCENES -> "Behind the Scenes"
            DELETED_SCENE -> "Deleted Scene"
            INTERVIEW -> "Interview"
            SCENE -> "Scene"
            SHORT -> "Short"
            OTHER -> "Extra"
        }
}

/** Source kinds supported by the Mac app (SourceConfiguration). */
@Serializable
enum class SourceKind { LOCAL, SMB, WEBDAV, JELLYFIN, EMBY, PLEX }

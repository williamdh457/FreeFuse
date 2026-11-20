plugins { alias(libs.plugins.kotlin.jvm); alias(libs.plugins.kotlin.serialization) }
kotlin { jvmToolchain(17) }
dependencies {
    api(project(":core:model"))
    api(libs.okhttp)
    api(libs.coroutines.core)
    implementation(libs.serialization.json)
    implementation(libs.smbj)
    testImplementation(libs.junit)
    testImplementation(libs.okhttp.mockwebserver)
}
// Integration tests against the local test servers only run with FREEFUSE_IT=1.
tasks.withType<Test> { environment("FREEFUSE_IT", System.getenv("FREEFUSE_IT") ?: "") }

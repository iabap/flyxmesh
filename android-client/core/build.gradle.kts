plugins {
    alias(libs.plugins.kotlin.jvm)
    alias(libs.plugins.kotlin.serialization)
}
kotlin { jvmToolchain(17) }
dependencies {
    api(libs.serialization)
    implementation(libs.snakeyaml)
    testImplementation(libs.junit)
}

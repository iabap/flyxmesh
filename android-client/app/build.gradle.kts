import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.kotlin.android)
    alias(libs.plugins.kotlin.serialization)
    alias(libs.plugins.kotlin.compose)
}

android {
    namespace = "io.flyxmesh.android"
    compileSdk = 36
    ndkVersion = "28.2.13676358"

    defaultConfig {
        applicationId = "io.flyxmesh.android"
        minSdk = 26
        targetSdk = 35
        versionName = providers.gradleProperty("flyxVersion").orElse("1.0.0").get()
        versionCode = providers.gradleProperty("flyxVersionCode").orElse("1").get().toInt()
        val manifestUrl = providers.gradleProperty("flyxUpdateManifestUrl")
            .orElse("https://github.com/iabap/flyxmesh/releases/download/updates-manifest/updates.json").get()
        buildConfigField("String", "UPDATE_MANIFEST_URL", "\"$manifestUrl\"")
    }
    flavorDimensions += "engine"
    productFlavors {
        create("full") {
            dimension = "engine"
            buildConfigField("boolean", "HAS_FLYX_CORE", "true")
            val abi = providers.gradleProperty("flyxAbi").orNull
            buildConfigField("String", "FLYX_ABI", "\"${abi ?: "universal"}\"")
            if (abi != null) ndk.abiFilters += abi
        }
        create("httpsOnly") {
            dimension = "engine"
            buildConfigField("boolean", "HAS_FLYX_CORE", "false")
            buildConfigField("String", "FLYX_ABI", "\"https-only\"")
        }
    }
    val releasePath = providers.environmentVariable("FLYX_KEYSTORE_PATH").orNull
    if (releasePath != null) {
        signingConfigs.create("flyxRelease") {
            storeFile = file(releasePath)
            storePassword = providers.environmentVariable("FLYX_KEYSTORE_PASS").get()
            keyAlias = providers.environmentVariable("FLYX_KEY_ALIAS").get()
            keyPassword = providers.environmentVariable("FLYX_KEY_PASS").get()
            enableV1Signing = true
            enableV2Signing = true
            enableV3Signing = true
        }
        buildTypes.getByName("release").signingConfig = signingConfigs.getByName("flyxRelease")
    }
    buildFeatures {
        compose = true
        buildConfig = true
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    packaging.jniLibs.keepDebugSymbols += "**/libflyxcore.so"
}
kotlin {
    jvmToolchain(17)
    compilerOptions.jvmTarget.set(JvmTarget.JVM_17)
}
dependencies {
    implementation(project(":core"))
    "fullImplementation"(files("libs/flyxcore.aar"))
    implementation(platform(libs.compose.bom))
    implementation(libs.compose.ui)
    implementation(libs.compose.foundation)
    implementation(libs.compose.material3)
    implementation(libs.compose.icons)
    implementation(libs.androidx.activity.compose)
    implementation(libs.androidx.core)
    implementation(libs.androidx.lifecycle.viewmodel)
    implementation(libs.androidx.work)
    implementation(libs.zxing)
}

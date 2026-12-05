import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
    id("org.jetbrains.kotlin.plugin.serialization")
}

// Your own application ID: set joinercode.applicationId in ~/.gradle/gradle.properties or pass
// -Pjoinercode.applicationId=com.yourname.joinercode. The Kotlin package stays com.joinercode.android.
val appId = (findProperty("joinercode.applicationId") as String?) ?: "com.joinercode.android"

// Release signing is optional. Copy keystore.properties.example to keystore.properties (git ignores it)
// and fill it in. Without it, release builds are unsigned and debug builds use the debug key.
val keystoreFile = rootProject.file("keystore.properties")
val keystore = Properties().apply { if (keystoreFile.exists()) keystoreFile.inputStream().use { load(it) } }

android {
    namespace = "com.joinercode.android"
    compileSdk = 37

    defaultConfig {
        applicationId = appId
        minSdk = 31
        targetSdk = 37
        versionCode = 1
        // The Mac's gateway rewrites newer session states for phone builds before 1.1.
        versionName = "1.1.0"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    // JVM tests read the shared wire fixtures straight from the repo (Tests/Fixtures/wire.tsv), no copy.
    sourceSets["test"].resources.srcDir(rootProject.file("../../Tests/Fixtures"))

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    signingConfigs {
        if (keystoreFile.exists()) {
            create("release") {
                storeFile = rootProject.file(keystore.getProperty("storeFile"))
                storePassword = keystore.getProperty("storePassword")
                keyAlias = keystore.getProperty("keyAlias")
                keyPassword = keystore.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            if (keystoreFile.exists()) signingConfig = signingConfigs.getByName("release")
            isMinifyEnabled = true
            proguardFiles(getDefaultProguardFile("proguard-android-optimize.txt"), "proguard-rules.pro")
        }
    }

    packaging {
        resources.excludes += setOf("/META-INF/{AL2.0,LGPL2.1}")
    }
}

dependencies {
    val composeBom = platform("androidx.compose:compose-bom:2026.08.00")
    implementation(composeBom)
    implementation("androidx.core:core-ktx:1.19.0")
    implementation("androidx.activity:activity-compose:1.13.0")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.11.0")
    // Window size classes and the fold's position and posture (Pixel Fold and other foldables).
    implementation("androidx.window:window:1.5.1")
    implementation("androidx.window:window-core:1.5.1")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.foundation:foundation")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.material:material-icons-core")
    // Local speech-to-text (MIT). Pinned; AAR sha256 65282ac1a1381ee99ecf1190f9059c9ef41684e8afb3fea90db8ca150865b52d.
    implementation("ai.moonshine:moonshine-voice:0.1.6")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.11.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.11.0")
    // QR scanning through Google Play services: no camera permission, the scan runs outside the app.
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
    debugImplementation("androidx.compose.ui:ui-tooling")

    testImplementation("junit:junit:4.13.2")
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.11.0")
}

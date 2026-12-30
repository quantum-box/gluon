plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

android {
    namespace = "com.quantumbox.gluon.dev"
    compileSdk { version = release(37) { minorApiLevel = 2 } }
    defaultConfig {
        applicationId = "com.quantumbox.gluon.dev"
        minSdk = 31 // the first that can keep this kind of key
        targetSdk = 37
        versionCode = 1
        versionName = "0.1"
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        // Names of our Firebase project, no secrets:  ./gradlew … -PfcmProject=… -PfcmApp=… -PfcmKey=… -PfcmSender=…
        // Without them the app works, but cannot be woken.
        for (name in listOf("fcmProject", "fcmApp", "fcmKey", "fcmSender"))
            buildConfigField("String", name, "\"${providers.gradleProperty(name).getOrElse("")}\"")
    }
    androidResources { generateLocaleConfig = true } // so that the language can be chosen for this app alone
    buildFeatures { compose = true; buildConfig = true }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    lint { warningsAsErrors = false; abortOnError = true }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("com.google.android.gms:play-services-code-scanner:16.1.0")
    implementation("com.google.firebase:firebase-messaging:26.0.3")
    // Google's libraries bring one that is too old for asking for a permission.
    constraints { implementation("androidx.fragment:fragment:1.8.9") }
    testImplementation("junit:junit:4.13.2")
    testImplementation("org.json:json:20261213")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("androidx.test:core:1.7.0")
    androidTestImplementation("androidx.test.ext:junit:1.3.0")
}

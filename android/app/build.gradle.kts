import groovy.json.JsonSlurper

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.plugin.compose")
}

// Names of our Firebase project, no secrets. From the file that Firebase gives for this app: android/google-services.json.
// Without it the app works, but cannot be woken.
@Suppress("UNCHECKED_CAST")
val fcm: Map<String, String> = providers.fileContents(rootProject.layout.projectDirectory.file("google-services.json")).asText.orNull?.let { text ->
    val all = JsonSlurper().parseText(text) as Map<String, Any>
    val project = all["project_info"] as Map<String, String>
    val app = (all["client"] as List<Map<String, Any>>).single { c ->
        ((c["client_info"] as Map<String, Any>)["android_client_info"] as Map<String, String>)["package_name"] == "com.quantumbox.gluon.dev"
    }
    mapOf(
        "fcmProject" to project.getValue("project_id"), "fcmSender" to project.getValue("project_number"),
        "fcmApp" to (app["client_info"] as Map<String, String>).getValue("mobilesdk_app_id"),
        "fcmKey" to (app["api_key"] as List<Map<String, String>>).first().getValue("current_key"))
}.orEmpty()

// The vault, for each kind of phone. Cargo knows by itself whether anything changed.
val rust = layout.buildDirectory.dir("rust")
val vault = tasks.register<Exec>("vault") { commandLine("../rust.sh", rust.get().asFile.path) }
tasks.matching { it.name.startsWith("merge") && it.name.endsWith("JniLibFolders") }.configureEach { dependsOn(vault) }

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
        for (name in listOf("fcmProject", "fcmApp", "fcmKey", "fcmSender"))
            buildConfigField("String", name, "\"${fcm[name].orEmpty()}\"")
        // The servers for sync, a trial for dummies only: SYNC=https://<server> RELAY=https://<server> ./gradlew … Without them there is none.
        for (name in listOf("sync", "relay")) {
            val server = providers.environmentVariable(name.uppercase()).orNull.orEmpty()
            require(server.isEmpty() || Regex("https://[A-Za-z0-9.-]+").matches(server)) { "not the address of a server: $server" }
            buildConfigField("String", name, "\"$server\"")
        }
    }
    androidResources { generateLocaleConfig = true } // so that the language can be chosen for this app alone
    buildFeatures { compose = true; buildConfig = true }
    compileOptions { sourceCompatibility = JavaVersion.VERSION_17; targetCompatibility = JavaVersion.VERSION_17 }
    sourceSets["main"].jniLibs.directories.add(rust.get().asFile.path)
    lint { warningsAsErrors = false; abortOnError = true }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2026.12.00"))
    implementation("androidx.compose.material3:material3")
    implementation("androidx.activity:activity-compose:1.13.1")
    implementation("androidx.credentials:credentials:1.6.0")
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

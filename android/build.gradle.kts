allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// Eski compileSdk kullanan eklentileri (örn. flutter_webrtc) Android 36 ile derle.
subprojects {
    val forceCompileSdk = {
        extensions.findByName("android")?.let { ext ->
            try {
                val method = ext.javaClass.getMethod("setCompileSdkVersion", Int::class.javaPrimitiveType)
                method.invoke(ext, 36)
            } catch (_: Exception) {
                try {
                    val prop = ext.javaClass.getMethod("compileSdkVersion", Int::class.javaPrimitiveType)
                    prop.invoke(ext, 36)
                } catch (_: Exception) {
                }
            }
        }
    }
    if (state.executed) {
        forceCompileSdk()
    } else {
        afterEvaluate { forceCompileSdk() }
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}

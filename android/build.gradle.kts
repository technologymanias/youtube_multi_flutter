allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

val newBuildDir: Directory = rootProject.layout.buildDirectory.dir("../../build").get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

// AGP 8 refuses to configure a library module that declares no `namespace`,
// and some plugins (flutter_app_badger) still ship without one. Derive it
// from the module path so the build can configure them at all. Registered
// here — before any subproject evaluates — this runs ahead of AGP's own
// configuration callback, which is where the complaint comes from.
subprojects {
    // AGP 8 also rejects `package="..."` in a library's source manifest, which
    // several older plugins still ship. Strip it here — before the subproject
    // evaluates — remembering the value so it can become the namespace below.
    // Relative component names in those manifests (`.BackgroundService`) resolve
    // against the namespace, so it must be the original package, not a path-derived
    // guess. The rewrite is a no-op on later runs once the attribute is gone.
    val manifest = file("src/main/AndroidManifest.xml")
    if (manifest.exists()) {
        val text = manifest.readText()
        val pkg = Regex("""\bpackage="([^"]+)"""").find(text)?.groupValues?.get(1)
        if (pkg != null) {
            manifest.writeText(text.replace(Regex("""\s+package="[^"]+""""), ""))
            extra.set("namespaceFromManifest", pkg)
            logger.info("Stripped package attribute from $path manifest, will use $pkg as namespace")
        }
    }
    // The block above forces `:app` to evaluate early, so a subproject can
    // already be evaluated by the time this runs.
    if (state.executed) return@subprojects
    afterEvaluate {
        val android = extensions.findByName("android") ?: return@afterEvaluate
        val getter = runCatching { android.javaClass.getMethod("getNamespace") }
            .getOrNull() ?: return@afterEvaluate
        if (getter.invoke(android) != null) return@afterEvaluate
        val setter = android.javaClass.getMethod("setNamespace", String::class.java)
        val fromManifest = extra.properties["namespaceFromManifest"] as String?
        val derived = fromManifest
            ?: path.removePrefix(":").replace(Regex("[^A-Za-z0-9_]"), "_")
        setter.invoke(android, derived)
        logger.info("Set missing Android namespace for $path to $derived")
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}

extension BuiltInSkills {
    static let androidDevelopment = SkillDocument(
        name: "luros-android-development",
        description: "Developing, building, signing, deploying, and debugging Android apps (.apk) on-device with Luros: templates, customizable SDK/Gradle/NDK/CMake versions and JVM heap in luros-project.json, OpenJDK 17 runtime constraints, Release keystores, and Wireless ADB.",
        body: """
        # Android development on Luros

        Luros compiles standard Android Gradle projects into signed `.apk` artifacts
        directly on this iOS device using OpenJDK 17 (with `libwx_jit.dylib` W^X JIT
        shim), multiple side-by-side Android SDK Platforms (API 33–36), retargeted
        Build-Tools (`34.0.0`, `35.0.1`, `36.0.0`), Gradle (`8.7`, `8.9`, `8.11.1`,
        `8.13`), Wireless ADB (`adb`), and optional CMake (`3.22.1`, `3.31.6`) +
        selective `arm64-v8a` NDK (`r26d`, `r27d`, `r28c`). An Android project
        produces an `.apk`, never a `.deb` or `.ipa`.

        ## Checking the environment first
        - Call `luros_android_status` before building or deploying to inspect
          `baseReady`, `ndkReady`, installed `components`, and active
          `defaultVersions` (`platform`, `buildTools`, `gradle`, `cmake`, `ndk`).
        - Multiple versions of SDK Platforms, Build-Tools, Gradle, NDK, and CMake
          can be installed side by side. If a project needs a specific version that
          is not installed yet (or a component's self-test failed), ask the user to
          install or switch defaults in **Settings ▸ Environment ▸ Android** (a
          regional mirror such as Tencent Cloud can be selected there).

        ## Creating or importing an Android project
        - Use `luros_project_create` with one of the three built-in templates —
          never pass iOS `output_format` (`deb` or `ipa`) for Android templates:
          - `com.fluoxetine.luros.android/kotlin-views` — Kotlin + Android Views
          - `com.fluoxetine.luros.android/kotlin-compose` — Kotlin + Jetpack Compose
          - `com.fluoxetine.luros.android/kotlin-ndk-cmake` — Kotlin + JNI / C++
            via CMake and NDK (`ndkEnabled: true`)
        - Optional `values` accepted by `luros_project_create` for Android
          templates (defaults to the user's active defaults in Android settings):
          `applicationId`, `compileSdk`, `buildToolsVersion`, `gradleVersion`,
          `ndkVersion`, `cmakeVersion`.
        - Each template writes `luros-project.json` with `"kind": "android"` and an
          `"android"` block supporting these customizable fields:
          - `templateID`, `applicationId`, `module` (default `"app"`)
          - `compileSdk`, `minSdk`, `targetSdk`
          - `buildToolsVersion` (optional; pins a specific installed Build-Tools)
          - `gradleVersion` (optional; pins a specific installed Gradle, e.g. `"8.11.1"`)
          - `ndkEnabled`, `ndkVersion`, `cmakeVersion` (optional for C/C++ projects)
          - `maxHeapMB` (optional integer in MiB; omit for automatic elastic heap
            up to 80% of device RAM with unlimited Metaspace)
          - `keystoreID` (optional managed Release keystore ID)
          - `extraGradleArgs` (optional array of extra CLI flags passed to Gradle)
        - An imported Git repository containing `settings.gradle` or
          `settings.gradle.kts` and an application module (`com.android.application`)
          is also detected automatically, reading `compileSdk`, `minSdk`,
          `targetSdk`, `buildToolsVersion`, `ndkVersion`, `cmake` version, and
          `gradle/wrapper/gradle-wrapper.properties` Gradle version.

        ## Building APKs (`luros_project_build`)
        - Always invoke `luros_project_build` rather than running Gradle manually in
          `shell_run`. The pipeline resolves the project's declared versions (falling
          back to the user's defaults, then highest installed), sets `JAVA_HOME`,
          `ANDROID_HOME`, `DYLD_INSERT_LIBRARIES` (`libwx_jit.dylib`), `LUROS_SH`,
          and passes:
          - `--no-daemon`, `--console=plain`
          - `-Dorg.gradle.native=false`, `-Dorg.gradle.vfs.watch=false`
          - `-Dkotlin.daemon.enabled=false`,
            `-Dkotlin.compiler.execution.strategy=in-process`
          - `-Pandroid.aapt2FromMavenOverride=<retargeted aapt2>`
        - Configuration `debug` runs `:<module>:assembleDebug`; `release` runs
          `:<module>:assembleRelease` and injects the managed keystore via a
          temporary init script so passwords never enter the repository.
        - After Gradle succeeds, the pipeline verifies the APK signature with
          `apksigner verify --verbose`, reads package metadata with `aapt2`, and
          records an artifact with `format: "apk"` and `architecture: "arm64-v8a"`.
        - Never pass an `.apk` artifact to `luros_package_install` or
          `luros_package_publish`: those are for iOS packages. Use
          `luros_android_install_apk` to deploy to an Android device, or
          **Distribute…** to share the `.apk`.

        ## On-device runtime constraints to respect
        - **SDK, Gradle & AGP versions**: Choose installed versions via
          `luros-project.json` (`compileSdk`, `buildToolsVersion`, `gradleVersion`,
          `ndkVersion`, `cmakeVersion`) and matching `build.gradle.kts` /
          `gradle.properties`. Keep `android.suppressUnsupportedCompileSdk=<api>`
          in `gradle.properties` if pairing an older AGP with a newer `compileSdk`.
        - **Memory & JVM heap**: OpenJDK 17 runs on iOS with
          `-XX:-UseCompressedClassPointers -XX:+UseCompressedOops -XX:+UseG1GC -XX:+UseStringDeduplication`.
          By default Luros sets **no fixed `-Xmx` or `MaxMetaspaceSize` cap**,
          using `-XX:MaxRAMPercentage=80.0` with lazy page commit and heap
          shrinking (`MinHeapFreeRatio=10`, `MaxHeapFreeRatio=25`), and forces
          Kotlin in-process (`-Pkotlin.compiler.execution.strategy=in-process`)
          so compilation shares the full elastic heap in one JVM. Only set
          `"maxHeapMB"` inside `"android"` in `luros-project.json` if you
          deliberately want a fixed ceiling. Keep parallel workers low under
          memory pressure.
        - **Native / NDK ABI**: Selective NDK packages (`r26d`, `r27d`, `r28c`)
          install the **`arm64-v8a`** sysroot and matching Clang/LLD alone.
          Restrict `ndk { abiFilters += "arm64-v8a" }` in `app/build.gradle.kts` —
          requesting `armeabi-v7a`, `x86`, or `x86_64` will fail because those
          sysroots are not downloaded.
        - **First build downloads dependencies**: The first Gradle run downloads
          Maven/AGP/Kotlin dependencies into the shared Gradle cache
          (`Android/gradle-home`, clearable in **Settings ▸ Storage ▸ Gradle
          Cache**); later builds reuse that cache.

        ## Release signing
        - Release builds require a signing config before building (checked in
          `luros_project_check` with `purpose: "distribution"` and during build).
        - Create a managed RSA-2048 keystore in **Settings ▸ Environment ▸ Android**
          or directly in **Distribute…** (stored under `Android/keystores/<id>.jks`,
          never committed to git), and bind it via `android.keystoreID` in
          `luros-project.json`.

        ## Wireless ADB deployment & debugging
        - Check connected devices with `luros_android_devices`.
        - If none are connected, ask the user to enable **Wireless debugging** in
          Android Developer options, then:
          1. Pair once using `luros_android_pair` (`address: "ip:pair_port"`,
             `pairing_code: "6-digit"`).
          2. Connect using `luros_android_connect` (`address: "ip:connect_port"`).
        - Deploy and optionally launch the built APK with
          `luros_android_install_apk` passing the build's `artifact_id` (and
          optional `serial` if multiple devices are attached, plus
          `launch_component: "<applicationId>/.MainActivity"`).
        - Inspect runtime crashes, stack traces, and app logs with
          `luros_android_logcat` (supports `serial`, `filter_spec` such as
          `AndroidRuntime:E *:S` or `<Tag>:D *:S`, `lines`, and
          `clear_before_read`).
        """,
    )
}

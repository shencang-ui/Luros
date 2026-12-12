<p align="center">
  <img src="Documents/Site/icon.png" width="108" alt="Luros">
</p>

<h1 align="center">Luros</h1>

<p align="center">
  <strong>写代码、编译、调试、发布，全在手机上完成。</strong>
</p>

<p align="center">
  <a href="https://github.com/1103945342/Luros/releases"><img src="https://img.shields.io/github/v/release/1103945342/Luros?style=flat-square&color=5E28D6&label=Release" alt="最新发布"></a>
  <img src="https://img.shields.io/badge/iOS%20%7C%20iPadOS-16.0%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="要求 iOS 与 iPadOS 16.0 或更高">
  <img src="https://img.shields.io/badge/Bootstrap-RootHide%20%7C%20Rootless-14B8A6?style=flat-square" alt="支持 RootHide 与 Rootless">
  <img src="https://img.shields.io/badge/UI-13%20%E7%A7%8D%E8%AF%AD%E8%A8%80-6366F1?style=flat-square" alt="支持 13 种语言">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-3B82F6?style=flat-square" alt="MIT 许可证"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <b>简体中文</b>
  &nbsp;|&nbsp;
  <a href="https://1103945342.github.io/Luros/">软件源</a> ·
  <a href="https://github.com/1103945342/Luros/releases">发布下载</a> ·
  <a href="Documents/Releases/">更新日志</a>
</p>

<p align="center">
  <img src="Documents/screenshots.jpg" alt="Luros 预览" width="100%">
</p>

Luros 是一款专为越狱 iOS 与 iPadOS 16.0+（同时支持 RootHide 与 rootless）打造的全功能本机 IDE。从编写代码到编译、签名、打包、安装、实时查看日志、崩溃符号化，以及分发 iOS 插件（Tweak）、App、命令行工具、设置面板乃至 Android APK，全部直接在手机或 iPad 上完成——无需 Mac、无需 Xcode，也无需 Apple ID。

---

## 核心亮点

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>iOS 本机全链路编译</h3>
      <ul>
        <li><strong>Command Line Tools 与 SDK：</strong>支持多版本 Apple CLT（14.2–27.2）并存与自测，覆盖 C、C++、Objective-C 与 Swift；支持从压缩包、本地目录或 Git 分支导入 iPhoneOS SDK。</li>
        <li><strong>多模板与封装格式：</strong>内置 UIKit App（支持 <code>.deb</code> 或带 <code>PlugIns/</code> 扩展的 <code>.ipa</code>，同 Bundle ID 就地替换升级）、Tweak、命令行工具、设置面板及自定义构建工作区，并自动生成 Mac 可直接打开的 <code>.xcodeproj</code>。</li>
        <li><strong>代码保护与签名分发：</strong>内置 LLVM IR 字符串加密、控制流混淆、Objective-C 符号重命名与符号剥离；支持增量编译缓存、<code>ldid</code> 签名、内置守护进程安装及双引导分发校验。</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>Android 开发与无线 ADB</h3>
      <ul>
        <li><strong>本机托管工具链：</strong>直接在设备内安装管理 OpenJDK 17、Android SDK、Build-Tools、Gradle、CMake 与 NDK，支持进度跟踪与缓存清理。</li>
        <li><strong>Kotlin / Compose / NDK：</strong>在手机上直接运行 Gradle 编译，提供自适应内存与性能档位、Release Keystore 签名注入及 <code>apksigner</code> 校验。</li>
        <li><strong>无线 ADB 调试：</strong>支持 Wi-Fi 配对与连接、设备管理、APK 推送安装，并在设置与 AI Agent 工具中实时读取 <code>logcat</code> 日志。</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>多服务商 AI Agent</h3>
      <ul>
        <li><strong>全面模型接入：</strong>支持 GitHub Copilot、Claude、ChatGPT Codex、DeepSeek、OpenCode、Antigravity、Trae、Raccoon、WorkBuddy、任意 OpenAI 兼容端点及直填 API Key，配合直观额度进度条。</li>
        <li><strong>可靠可控的自动化：</strong>提供规划（Plan）、严格（Strict）、宽松（Relaxed）、完全（Full）权限模式；每次改动前自动打 Git 检查点，支持随时回溯、分叉与运行中排队/插话。</li>
        <li><strong>深度扩展能力：</strong>支持多 Agent 子对话协作、设备端可编辑长期记忆、Skills 与斜杠命令、微信通道，以及 Capstone 反汇编器与 Keystone 汇编器。</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>全栈 JS 与原生 UIKit 插件</h3>
      <ul>
        <li><strong>完整插件平台：</strong>通过 <code>manifest.json</code>、<code>backend.js</code> 与 Web 面板扩展 Luros（支持弹窗或全屏显示，自适应安全区与键盘高度），热重载无需重启。</li>
        <li><strong>丰富挂载点：</strong>支持自定义 Agent 工具、对话生命周期 Hook、提示词注入、聊天卡片、输入框与导航栏插槽、侧边栏入口及定时任务。</li>
        <li><strong>原生 UIKit 引擎（<code>ctx.native</code>）：</strong>安全访问视图树、Hook Objective-C 方法并绘制原生图层与动画——所有修改自动追踪并在停用时完整还原。</li>
      </ul>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>桌面宠物 HUD</h3>
      <ul>
        <li><strong>跨应用悬浮伴侣：</strong>在系统任意界面悬浮展示 Agent 实时状态、气泡对话与快捷菜单。</li>
        <li><strong>细腻交互体验：</strong>支持尺寸与生命周期自定义、快捷隐藏、自定义精灵包，以及贴合真实绘图的贴边吸附点击响应。</li>
      </ul>
    </td>
    <td width="50%" valign="top">
      <h3>自包含工作区与 Git</h3>
      <ul>
        <li><strong>开箱即用底座：</strong>内置 Runestone 代码编辑器、无闪烁响应式 PTY 终端、结构化文件浏览器，以及第三方工具依赖自动解析器。</li>
        <li><strong>Git 与 GitHub 完整流程：</strong>分支、Stash、Squash、Force-with-lease 变更预览、<code>luros-backup/&lt;时间&gt;</code> 自动保护，以及 Issue 与 Pull Request 评审合并。</li>
        <li><strong>隐匿与便捷维护：</strong>RootHide 引导下控制路径隔离在引导目录内不外泄；支持工具链/SDK/工程跨设备导出、App 内置更新（SHA-256 校验）与 13 种界面语言。</li>
      </ul>
    </td>
  </tr>
</table>

---

## 安装

### 软件源安装（推荐）

在你的软件包管理器中添加官方源地址，或访问 [Luros 软件源引导页](https://1103945342.github.io/Luros/)：

```text
https://1103945342.github.io/Luros/repo/
```

安装完成后，后续新版本可直接通过 **设置 ▸ 关于 ▸ 检查更新** 在软件内完成 `SHA256SUMS` 校验与原地更新。

### 直接下载 `.deb`

前往 [Releases](https://github.com/1103945342/Luros/releases) 下载对应引导环境的安装包，并对照 `SHA256SUMS` 校验完整性：

| 引导环境 | 架构 | 安装包文件名 |
| --- | --- | --- |
| **RootHide** | `iphoneos-arm64e` | `com.fluoxetine.luros_<版本>_iphoneos-arm64e.deb` |
| **Rootless**（`/var/jb`） | `iphoneos-arm64` | `com.fluoxetine.luros_<版本>_iphoneos-arm64.deb` |

> [!NOTE]
> **系统要求：** iOS 或 iPadOS 16.0 及以上，A12 及更新芯片。Luros 为单包自包含发行版，安装守护进程、终端与文件浏览器均已内置，无需提前安装额外依赖。Swift 工具链支持的系统与芯片范围详见 [兼容性说明](Documents/Compatibility.md)。

<details>
<summary>内置模板与 Agent 扩展组件（已随 Luros.app 附带）</summary>

四个工程模板及 Agent 汇编器/反汇编器均已内置在应用中。如单独安装了同名扩展包，独立版本会优先生效；移除扩展后 Luros 仍可正常运行。

| 组件包名 | 提供能力 |
| --- | --- |
| `com.fluoxetine.luros.dev.app` | Objective-C / Swift UIKit 应用模板 |
| `com.fluoxetine.luros.dev.tweak` | 越狱插件（Tweak）模板（目标设备需有注入框架，Luros 本身不依赖） |
| `com.fluoxetine.luros.dev.cli` | C / Objective-C 命令行工具模板 |
| `com.fluoxetine.luros.dev.preferences` | 系统设置面板（Preference Bundle）模板 |
| `com.fluoxetine.luros.agent-tools.disassembler` | Agent 专用反汇编器（基于 Capstone） |
| `com.fluoxetine.luros.agent-tools.assembler` | Agent 专用汇编器（基于 Keystone，GPL-2.0，源码随版本一同发布） |

</details>

---

## 在 Luros 中打开

项目仓库的 README 可嵌入 **Open in Luros** 徽章，点击后会在确认仓库地址与分支后导入为新工程：

```markdown
[![Open in Luros](https://1103945342.github.io/Luros/open/badge.svg)](https://1103945342.github.io/Luros/open/?url=https%3A%2F%2Fgithub.com%2Fowner%2Frepo)
```

将 `url` 设为经过 URL 编码的仓库 HTTPS 地址，可选附加 `&branch=<分支名>`。链接不携带任何命令、提示词或凭据；导入前需要确认，私有仓库需先在 **设置 ▸ Git** 登录 GitHub。

---

## 从源码构建

Luros 同时支持**设备端增量构建**与 **Mac Xcode 构建**（不支持模拟器目标）：

- **本机端构建：** 参考 [本机构建指南](Documents/OnDeviceBuild.md)（`Scripts/build-on-device.sh` / `Scripts/ondevice`）。
- **Mac / Xcode 构建：** 使用最新 Xcode 打开 `Luros.xcodeproj`。通过你的软件包管理器安装 `dpkg`、`ldid`、`zstd` 与 `swiftformat` 后执行：

```sh
make harness      # 在 Mac 上运行单元测试与验证套件
make check        # 执行工程、打包、本地化字符串与无障碍检查
make deb-all      # 同时打包 RootHide 与 rootless .deb
make install DEVICE_HOST=<设备地址> FLAVOR=roothide
```

贡献规范请参阅 [AGENTS.md](AGENTS.md)，脚本化无头控制详见 [控制台文档](Documents/Console.md)。

---

## 文档导航

| 文档 | 内容 |
| --- | --- |
| [Releases](Documents/Releases/) | 各版本详细更新说明（`main` 分支领先于最新 Tag） |
| [Compatibility](Documents/Compatibility.md) | iOS 版本、CPU 架构与 Swift 工具链兼容矩阵 |
| [Plugins](Documents/Plugins.md) | 全栈 JavaScript 插件规范、Hook、Web 面板与 UI 插槽 |
| [PluginNative](Documents/PluginNative.md) | `ctx.native` 原生 Objective-C 运行时、视图树与 Hook 追踪 |
| [OnDeviceBuild](Documents/OnDeviceBuild.md) | 在越狱 iOS 设备本机直接编译并部署 Luros |
| [Distribution](Documents/Distribution.md) | 跨引导环境打包校验与软件源发布流程 |
| [Xcode](Documents/Xcode.md) | 自动生成的 `.xcodeproj` 工程与 Mac 协同说明 |
| [Console](Documents/Console.md) | 无头控制台与自动化脚本驱动说明 |

---

## 隐私与反馈

- **隐私安全：** Agent 与 Git 凭据仅保存在本机钥匙串中，绝不云端同步。没有任何遥测统计——对话内容仅发往你自行配置的模型服务商，诊断日志写盘前已自动脱敏。
- **问题反馈：** 请在 **设置 ▸ 反馈问题** 提交，或直接 [创建 GitHub Issue](https://github.com/1103945342/Luros/issues/new)。提交前请先检索已有 Issue，并在检查无敏感路径/工程名后附上 **设置 ▸ 日志** 中的记录。

## 致谢与许可证

Apple 的 Command Line Tools 与 iPhoneOS SDK 版权仍归 Apple 所有并受其条款约束，Luros 从不分发这些文件；默认读取的 SDK 源为 [1103945342/iOS-SDKs](https://github.com/1103945342/iOS-SDKs)。第三方开源声明位于 [Licenses/](Licenses/) 及应用内 **设置 ▸ 开源许可证**。

本项目基于 [MIT 许可证](LICENSE) 开源发布。

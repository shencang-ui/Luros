extension BuiltInSkills {
    static let createPlugin = SkillDocument(
        name: "luros-create-plugin",
        description: "When the user asks to create, edit, debug, or hot-reload a Luros full-stack JS plugin (Tools, Hooks, Declarative Global UI slots, ctx.native UIKit reflection/layers/hooks, in-process HTML UI panel, Chat cards, Desktop Pet HUD actions, or background HTTP/timer services).",
        body: """
        # Creating a Luros Full-Stack JS Plugin

        Luros plugins are self-contained folders under `~/Documents/com.fluoxetine.luros/Plugins/<plugin-id>/`
        (mobile's home: `<jbroot>/var/mobile/Documents/com.fluoxetine.luros/Plugins/<plugin-id>/` on roothide,
        `/var/mobile/Documents/com.fluoxetine.luros/Plugins/<plugin-id>/` on rootless).
        Backend code runs inside an isolated `JavaScriptCore` context in the mobile `Luros --plugin-host`
        process (falling back in-process when `lurosd` is absent). HTML panels and HTML overlays render
        in-process via `UIWebView` (`WebKitLegacy`) over `luros-plugin://` and communicate with `backend.js`
        through `window.luros`.

        ## 1. Directory Layout & Manifest

        ```text
        <DataRoot>/Plugins/<plugin-id>/
        ├── manifest.json   # Required metadata, 13-language names/descriptions, capabilities, settings & UI entry
        ├── backend.js      # CommonJS entry exporting { activate(ctx), deactivate() }
        └── ui/
            └── index.html  # Optional HTML UI panel (or panel.html; sibling assets served via luros-plugin://)
        ```

        - `<plugin-id>` must match `^[a-z0-9][a-z0-9._-]{0,94}[a-z0-9]$` (for example `community.device-stats`).
        - Provide 13 languages in `localizedNames` and `localizedDescriptions`:
          `en`, `zh-Hans`, `zh-Hant`, `ja`, `ko`, `de`, `fr`, `es`, `it`, `pt-BR`, `ru`, `ar`, `tr`.
        - Declare `"capabilities": ["native"]` in `manifest.json` if the plugin uses `ctx.native.*`.
        - Never hardcode a bootstrap prefix or `.jbroot-*` path; derive paths from `ctx.pluginDir` and `ctx.dataRoot`.

        ## 2. Entry Module & Lifecycle Conventions

        `ctx` is **never** a global variable — it is passed into the exported entry function:

        ```js
        var ctx = null;

        module.exports = {
          activate: function(pluginCtx) {
            ctx = pluginCtx;
            // Register tools, hooks, UI slots, commands, and optional native hooks.
          },
          deactivate: function() {
            // Cancel timers, remove dynamic UI slots, and call ctx.native.unhook / unsubscribe.
          }
        };
        ```

        Exporting `exports.activate = function(ctx) { ... }` or a bare `module.exports = function(ctx) { ... }`
        is also supported, but plugins with timers, native hooks, or subscriptions should always implement
        `deactivate()` to clean up deterministically on disable or hot-reload.

        ## 3. Declarative UI Surface (`ctx.ui.*`)

        Prefer declarative slots over `ctx.native` UIKit mutation whenever a slot covers the need. Declarative
        slots are diffed by `PluginGlobalUIEngine`, survive navigation transitions without flicker, and revert
        automatically when a plugin is disabled.

        - **Navigation bar (`ctx.ui.navbar`)**:
          ```js
          ctx.ui.navbar.setItem({
            id: "quick_git",
            screen: "ChatController",   // "*", exact class name, "Settings*", or comma-separated list
            position: "right",          // "right" (up to 3) or "left" (up to 2)
            kind: "icon",               // "icon" | "text" | "ring" | "badge"
            title: "Open Git",          // also used as accessibilityLabel
            symbol: "arrow.triangle.branch", // any valid SF Symbol on the device's iOS version (fallback: cube.transparent)
            iconSize: 17,               // optional point size (10..32)
            spacing: 8,                 // optional spacing adjustment (-8..24)
            color: "accent",            // optional named color or "#RRGGBB"
            order: 10,
            onTap: async function() { return { openPanel: false }; }
          });
          // ctx.ui.navbar.removeItem("quick_git");
          ```
          Specifying `iconSize` or `spacing` renders a native `UIButton.Configuration.plain()` bar item with
          vector `SymbolConfiguration(pointSize:)` and explicit layout constraints. Existing items whose spec
          did not change are preserved across `viewDidAppear` transitions.
        - **Composer (`ctx.ui.composer`)**: `setItem({ id, kind: "ring"|"badge"|"icon", title, progress, text, symbol, color, order, onTap })`, `removeItem(id)`.
        - **Banners (`ctx.ui.banners`)**: `set({ id, title, detail, actionTitle, color, onAction })`, `remove(id)`.
        - **Menus (`ctx.ui.menus`)**: `add` / `rename` / `hide` / `remove` on `slot: "chat.more" | "settings.more" | "message.actions" | "*" | "nav:<ScreenName>"`.
        - **Settings (`ctx.ui.settings`)**: `addRow` (supports `toggleValue` + `onToggle`), `overrideRow`, `hideRow` (`"plugins"` cannot be hidden), `remove` on `section: "chat" | "agent" | "environment" | "other" | "about"`.
        - **Sidebar (`ctx.ui.sidebar`)**: `setItem({ id, title, subtitle, symbol, order, onTap })`, `removeItem(id)`.
        - **Overlays (`ctx.ui.overlays`)**: `set({ id, screen, kind: "ring"|"pill"|"button"|"html", title, text, progress, symbol, color, html, anchor, offsetX, offsetY, width, height, draggable, onTap })`, `remove(id)`.
        - **View patches (`ctx.ui.patch`)**: `addTableRow`, `setText`, `setColor`, `hide`, `inject`, `remove`.
        - **Theme (`ctx.ui.theme`)**: `set({ accentColor, pageBackground, navBarTint, order })`, `reset()`.
        - **Slash commands (`ctx.ui.commands`)**: `register({ name, description, handler })`.
        - **Presentation (`ctx.ui.present`)**: `toast(title, message)`, `alert(title, message)`, `panel()`.
        - **Screens & live view tree**:
          - `ctx.ui.screens.current()` → `{ topScreen, title, visibleScreens, updatedAt }`
          - `ctx.ui.screens.onChange(fn)` — notified on screen appearance and foreground changes
          - `ctx.ui.inspect({ viewClass?, text?, id? })` — inspects the latest exported `ui-tree.json`
        - **Panel messaging**: `ctx.ui.onMessage(async (method, payload) => result)`, `ctx.ui.postMessage(panelID, payload)`.

        Slot callbacks (`onTap`, `onToggle`, command handlers) may return `{ title?, message?, openPanel?, sendPrompt?, bubble? }`.

        ## 4. Native Capability (`ctx.native.*`)

        Requires `"capabilities": ["native"]` in `manifest.json` and runtime user consent via
        `await ctx.native.requestGrant()`. All methods return Promises, run on the app's main actor, catch
        ObjC exceptions, and are bounded by a 10 s timeout, 60 ops/s/plugin rate limit, and 256 owned-handle cap.

        - **Inspect**: `query(match, { limit, handle })`, `tree({ depth, handle, layers })`, `layerTree({ handle, depth })`, `controllers({ depth })`, `menuItems(handle)` (flattens submenus, fulfills `UIDeferredMenuElement`, and retains materialized `UIAction`s until the next `menuItems` call or `restore`).
        - **Create & mutate**: `create({ class, interactive })` (supports ObjC `UIView`/`CALayer`/`NSObject` classes and app-registered Swift `UIViewController` subclasses such as `SettingsViewController` and its sub-pages), `set(handle, key, value, hint)`, `add(parentHandle, childHandle, index?)`, `remove(handle, releaseTree?)`, `release(handle)`, `constrain(...)`, `animate(...)`.
        - **Events, reflection & hooks**:
          - `subscribe({ handle?, event, keyPath?, name?, id? }, handler)` (`tap`, `pan`, `valueChanged`, `kvo`, `notification`, `displayLink`) / `unsubscribe(id)`.
          - `invoke({ handle | class, selector, args, hint, argHints })` — arbitrary ObjC reflection via `NSInvocation`; pass `{ $handle: id }` anywhere in `args` (including arrays). Returns weak `handle` / `handles`.
          - `hook({ class, selector, mode, signature?, classMethod?, id? }, handler)` (`before` | `after` | `replace`; signatures `v`, `o`, `vo`, `vB`, `voB`, `voo`, `oo`) / `unhook(id)`.
          - `restore()`.

        ### Native Engineering Rules

        - **Single-flight `requestGrant()`**: cache one in-flight promise so concurrent startup/panel calls never stack duplicate permission alerts.
        - **Never block touches with decorative overlays**: attach `CALayer`/`CAShapeLayer` to a view's layer, or create host `UIView`s with `{ class: "UIView", interactive: false }`.
        - **Respect weak vs owned handles**: `invoke`/`query`/`controllers` return weak handles (ephemeral autoreleased return values may deallocate between RPC calls). Always call `remove(oldRoot, true)` on subtree rebuilds and `release(handle)` after pushing/presenting a temporary `create()` controller.
        - **Debounce & guard hooks**: debounce layout/KVO/navigation hooks and guard against re-entrancy so bursts stay well below 60 ops/s.
        - **Explicit cleanup**: call `unhook(id)` and `unsubscribe(id)` in `deactivate()`. Granted `"native"` plugins are automatically re-activated when a fresh app process connects to `Luros --plugin-host`.

        ## 5. Tools, Hooks, Pet HUD & Host Services

        - **Agent tools**: `ctx.tools.register({ name, description, parameters, handler })` — handler returns a string or `{ text, isError?, card?: { title, html, height, panelId? } }`.
        - **Agent hooks**: `ctx.hooks.on("PreToolUse" | "PostToolUse" | "BeforePrompt" | "AfterTurn", handler)`.
        - **Desktop Pet**: `ctx.pet.registerAction({ id, title, icon, handler })`, `ctx.pet.showBubble(text, duration)`.
        - **Services & IO**:
          - `ctx.service`: `setInterval`, `clearInterval`, `setTimeout`, `clearTimeout`, `startHttpServer(port, handler)` (1024–65535), `triggerAgent({ projectId, prompt })`, `notify({ title, body })`
          - `ctx.quota.refresh(opts?)` — rate-limited provider quota refresh (never exposes credentials)
          - `ctx.fs`: `readFile`, `writeFile`, `exists`, `readDir`, `mkdir`, `remove`
          - `ctx.exec.run(command, args, { cwd, timeoutMs })`
          - `ctx.http.fetch(url, { method, headers, body, timeoutMs })`
          - `ctx.storage`: `get`, `set`, `delete`, `keys` (persisted to `.storage.json`)
          - `ctx.config`: `get`, `all`, `onChange`
          - `ctx.log` / `console`: `info`, `warn`, `error` (written to `.plugin.log`)

        ## 6. HTML Panel Bridge (`ui/index.html` / `panel.html`)

        Panels run in-process on `UIWebView` (`WebKitLegacy`) over `luros-plugin://<hostID>/...`.
        - `window.luros.plugin` → `{ id, name, version }`
        - `await window.luros.invoke(method, payload)` → calls `ctx.ui.onMessage`
        - `await window.luros.reload(pluginId?)`, `listPlugins()`, `getLogs(pluginId?, limit?)`, `sendPrompt(text)`, `onEvent(cb)`
        - CSS variables injected on `:root` (`document.documentElement.dataset.theme` is `"light"` or `"dark"`):
          `--luros-bg`, `--luros-card`, `--luros-fg`, `--luros-muted`, `--luros-accent`, `--luros-border`.
        - Keep panel JS/CSS offline-safe and compatible with `WebKitLegacy` (standard ES5/ES6, `Promise`/`async`, CSS variables, Flexbox/Grid; no external CDNs; escape dynamic text before inserting into HTML).

        ## 7. Creator Live Test Loop

        1. Write `manifest.json`, `backend.js`, and optional HTML panel into `<DataRoot>/Plugins/<plugin-id>/`.
        2. Call `luros_plugin_toggle` with `{ plugin_id, enabled: true }` to enable the plugin.
        3. Call `luros_plugin_reload` with `{ plugin_id }` after every edit.
        4. Call `luros_plugin_logs` with `{ plugin_id }` to confirm zero activation or runtime errors.
        5. Never use an unguarded variable in any shell `rm -rf` — always spell `${var:?}`.
        """
    )
}

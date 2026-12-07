# Luros Plugins Specification

Luros plugins are JavaScript bundles (optionally paired with HTML panels) that
extend the IDE's UI, agent tools, chat hooks, desktop pet actions, and
background services. Plugins run inside an isolated mobile host process
(`Luros --plugin-host`, supervised by `lurosd-session`), and automatically fall
back to an in-process `JavaScriptCore` runtime when `lurosd` is unavailable.

For low-level UIKit reflection, layer drawing, and Objective-C hooking, see
[PluginNative.md](PluginNative.md).

## Directory Layout

Installed plugins live under the app's data folder:

```
~/Documents/com.fluoxetine.luros/Plugins/
  state.json                     Registry state (enabled flags, config, native grants, sources)
  ui-slots.json                  Live declarative UI mirror written by the host
  ui-tree.json                   Live view-tree snapshot written by the app
  <plugin-id>/
    manifest.json                Plugin metadata and capability declarations
    backend.js                   Entry script (or the path named by `main`)
    panel.html / ui/...          Optional panel HTML and sibling static assets
    .storage.json                Private KV storage managed by `ctx.storage`
    .plugin.log                  Per-plugin log file
```

`~/Documents` is mobile's home (`<jbroot>/var/mobile/Documents` on roothide,
`/var/mobile/Documents` on rootless). Plugins never hardcode a bootstrap root
prefix; use `ctx.pluginDir` and `ctx.dataRoot`.

## Manifest (`manifest.json`)

```json
{
  "schemaVersion": 1,
  "id": "community.example",
  "name": "Example Plugin",
  "localizedNames": {
    "zh-Hans": "示例插件"
  },
  "version": "1.0.0",
  "author": "Author",
  "description": "Short summary of what the plugin does.",
  "localizedDescriptions": {
    "zh-Hans": "插件功能简述。"
  },
  "icon": "sparkles",
  "main": "backend.js",
  "capabilities": ["native"],
  "ui": {
    "entry": "panel.html",
    "title": "Example",
    "localizedTitles": {
      "zh-Hans": "示例面板"
    },
    "placement": ["plugins"]
  },
  "settings": [
    {
      "key": "refreshSeconds",
      "title": "Refresh Interval",
      "type": "number",
      "defaultValue": 30
    }
  ]
}
```

- `id`: reverse-DNS identifier matching the folder name.
- `main`: entry script path relative to the plugin directory (defaults to
  `backend.js`). Resolved with `realpath(3)` and confined inside the plugin
  directory.
- `capabilities`: optional capability declarations. `"native"` is required to
  use `ctx.native.*` and still requires explicit user consent via
  `ctx.native.requestGrant()`.
- `ui`: optional HTML panel rendered in-process when opened from Settings ▸
  Plugins or via `ctx.ui.present.panel()`.

## Entry Module & Lifecycle

The entry script runs in a CommonJS-compatible wrapper (`module`, `exports`).
**`ctx` is never a global variable**; it is passed to the exported lifecycle
function:

```js
var ctx = null;

module.exports = {
    activate: function(pluginCtx) {
        ctx = pluginCtx;
        // Register commands, tools, UI slots, handlers, and hooks.
    },
    deactivate: function() {
        // Clear timers, unsubscribe observers, unhook swizzles, and remove
        // any dynamic UI slots created by this plugin.
    }
};
```

Exporting a bare function (`module.exports = function(ctx) { ... }`) is also
supported for simple plugins without teardown logic.

### Teardown Discipline

- `deactivate()` runs synchronously before the JS context is torn down on
  disable, hot-reload, or host shutdown.
- Always cancel timers (`clearTimeout` / `clearInterval`), remove registered
  `ctx.ui.*` items, and call `ctx.native.unsubscribe` / `ctx.native.unhook` for
  every active native subscription or hook.
- Guard async initializers and permission requests with a single-flight promise
  so reload or concurrent triggers never stack duplicate prompts or duplicate
  registrations.

## Runtime Context (`ctx`)

### Identity

- `ctx.pluginID` — plugin identifier from `manifest.json`.
- `ctx.pluginDir` — absolute path to the plugin directory.
- `ctx.dataRoot` — absolute path to Luros's data folder.

### Declarative UI (`ctx.ui`)

Prefer declarative slots over `ctx.native` UIKit mutation whenever a slot covers
the use case. Declarative slots are managed by `PluginGlobalUIEngine`, survive
navigation transitions without flicker, and roll back cleanly when a plugin is
disabled.

- **Navigation bar (`ctx.ui.navbar`)**
  - `setItem({ id, screen, position, kind, title, text, progress, symbol, color, iconSize, spacing, order, onTap })`
  - `removeItem(id)`
  - `screen`: `"*"`, an exact screen class name (`"ChatController"`), wildcard
    (`"Settings*"`, `"*Detail*"`), or comma-separated list.
  - `position`: `"right"` (default, up to 3 items) or `"left"` (up to 2 items).
  - `kind`: `"icon"` (default), `"text"`, `"ring"`, or `"badge"`.
  - `symbol`: any valid SF Symbol name available on the device's iOS version;
    empty or unavailable names fall back to `cube.transparent`.
  - `iconSize`: optional point size (`10`–`32`, default `17`).
  - `spacing`: optional spacing adjustment (`-8`–`24`, default `8`).
  - When `iconSize` or `spacing` is specified, Luros builds a native
    `UIButton.Configuration.plain()` bar item with vector
    `UIImage.SymbolConfiguration(pointSize:)` and explicit layout constraints.
  - `PluginGlobalUIEngine` diffs injected item descriptors per screen and
    preserves existing bar button items across `viewDidAppear` transitions when
    their spec is unchanged.
- **Composer (`ctx.ui.composer`)**: `setItem(spec)`, `removeItem(id)`.
- **Banners (`ctx.ui.banners`)**: `set(spec)`, `remove(id)`.
- **Menus (`ctx.ui.menus`)**: `add(spec)`, `hide(spec)`, `rename(spec)`,
  `remove(id)`.
- **Settings (`ctx.ui.settings`)**: `addRow(spec)`, `overrideRow(spec)`,
  `hideRow(spec)`, `remove(id)`.
- **Sidebar (`ctx.ui.sidebar`)**: `setItem(spec)`, `removeItem(id)`.
- **Overlays (`ctx.ui.overlays`)**: `set(spec)` (`kind`: `"pill"`, `"ring"`,
  `"button"`, `"html"`), `remove(id)`.
- **Declarative view patches (`ctx.ui.patch`)**: `set`, `setText`, `setColor`,
  `hide`, `inject`, `addTableRow`, `remove`.
- **Theme (`ctx.ui.theme`)**: `set({ accentColor, pageBackground, navBarTint, order })`,
  `reset()`.
- **Slash commands (`ctx.ui.commands`)**:
  `register({ name, description, handler })`.
- **Presentation (`ctx.ui.present`)**: `toast(title, message)`,
  `alert(title, message)`, `panel()`.
- **Screen observation (`ctx.ui.screens`)**:
  - `current()` → `{ topScreen, title, visibleScreens, updatedAt }` or `null`.
  - `onChange(fn)` — notified via Darwin notification whenever the app exports
    an updated screen tree (`viewDidAppear`, app foreground).
- **View inspection (`ctx.ui.inspect(filter?)`)** — reads the latest exported
  `ui-tree.json` snapshot.
- **Panel messaging**: `ctx.ui.registerPanel(spec)`,
  `ctx.ui.onMessage(async (method, payload) => result)`,
  `ctx.ui.postMessage(panelID, payload)`.

Action callbacks (`onTap`, `onToggle`, command handlers) may return an action
response object: `{ title?, message?, openPanel?, sendPrompt?, bubble? }`.

### Agent & Automation

- **Tools (`ctx.tools`)**: `register({ name, description, parameters, handler })`
  — exposes a tool to the agent. `handler` may return a string or
  `{ text, isError?, card?: { title?, html, height?, panelId? } }`.
- **Hooks (`ctx.hooks`)**: `on(event, handler)`.
- **Desktop Pet (`ctx.pet`)**: `registerAction({ id, title, icon?, handler })`,
  `showBubble(text, durationSeconds)`.
- **Background services (`ctx.service`)**: `setTimeout`, `clearTimeout`,
  `setInterval`, `clearInterval`, `startHttpServer(port, handler)` (ports
  `1024`–`65535`, loopback), `triggerAgent({ projectId?, prompt })`,
  `notify({ title, body })`.
- **Quota (`ctx.quota`)**: `refresh(opts?)` — triggers a rate-limited provider
  quota refresh without exposing credentials.

### System & Persistence

- **Storage (`ctx.storage`)**: `get(key)`, `set(key, value)`, `delete(key)`,
  `keys()` — persisted atomically to `.storage.json`.
- **Config (`ctx.config`)**: `get(key)`, `all()`, `onChange(fn)` — reads
  manifest-declared settings stored in `state.json`.
- **Filesystem (`ctx.fs`)**: `readFile`, `writeFile`, `exists`, `readDir`,
  `mkdir`, `remove` — runs under mobile permissions with `realpath(3)`
  canonicalization.
- **Subprocess (`ctx.exec`)**: `run(command, args?, { cwd?, timeoutMs? })` →
  `Promise<{ exitCode, stdout, stderr }>`.
- **HTTP (`ctx.http`)**: `fetch(url, { method?, headers?, body?, timeoutMs? })`
  → `Promise<{ status, ok, text, headers }>`.
- **Logging (`ctx.log` / `console`)**: `info`, `warn`, `error` — written to the
  ring buffer and `.plugin.log`.

## HTML Panels (`ui.entry`)

Luros renders plugin panels and HTML overlays in-process using `UIWebView`
(`WebKitLegacy`) because the app retains `com.apple.private.security.no-sandbox`.
Sibling static files (`.js`, `.css`, `.svg`, images, fonts) are served through
`luros-plugin://<hostID>/...` and confined to the plugin directory by
`realpath(3)`.

### Panel Bridge (`window.luros`)

Luros injects `window.luros` before the page loads:

- `window.luros.plugin` — `{ id, name, version }`.
- `window.luros.invoke(method, payload?)` → `Promise<any>` — dispatches to
  `ctx.ui.onMessage` in `backend.js`.
- `window.luros.reload(pluginId?)` → `Promise<any>`.
- `window.luros.listPlugins()` → `Promise<PluginSummary[]>`.
- `window.luros.getLogs(pluginId?, limit?)` → `Promise<PluginLogEntry[]>`.
- `window.luros.sendPrompt(text)` → `Promise<any>`.
- `window.luros.onEvent(callback)` — receives `ctx.ui.postMessage` pushes.

### Theme Variables

Luros injects CSS variables onto `:root` and updates them when the system
appearance changes (`document.documentElement.dataset.theme` is `"light"` or
`"dark"`):

| Variable | Role |
|---|---|
| `--luros-bg` | Page background |
| `--luros-card` | Card / surface background |
| `--luros-fg` | Primary text color |
| `--luros-muted` | Secondary text color |
| `--luros-accent` | Tint / interactive accent color |
| `--luros-border` | Hairline border color |

### WebKitLegacy Authoring Conventions

- Prefer ES5 / standard ES6 syntax (`Promise`, `async`/`await`, CSS variables,
  Flexbox, Grid) and avoid bleeding-edge CSS/JS features without fallbacks.
- Keep panel HTML self-contained or load sibling assets via relative paths
  (resolved through `luros-plugin://`); avoid external CDN dependencies so
  panels work offline.
- Never embed raw untrusted strings into `innerHTML`; escape HTML entities.

## Examples

- `Documents/Plugins/examples/chat-toolbar/` — customizable chat navigation bar
  shortcuts combining declarative `ctx.ui.navbar`, an HTML configuration panel,
  and `ctx.native` controller/menu dispatch.
- `Documents/Plugins/examples/composer-vines/` — decorative `CAShapeLayer`
  animation attached to `ComposerView.layer` using `ctx.native`.

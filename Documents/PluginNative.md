# Plugin native capability (`ctx.native`)

Luros plugins run JavaScript in an isolated mobile host (`Luros --plugin-host`,
or in-process when `lurosd` is absent). The declarative surface (`ctx.ui.*`,
`ctx.tools`, `ctx.hooks`) is documented in [Plugins.md](Plugins.md). The
**native capability** adds a bidirectional channel into the app so a plugin can
inspect and modify the real UIKit view tree, define views/layers/animations,
subscribe to events, and hook Objective-C methods — with per-plugin grant, a
global kill switch, and full restore on revoke.

## Enabling

1. Declare the capability in `manifest.json`:
   ```json
   { "capabilities": ["native"] }
   ```
2. On first use call `await ctx.native.requestGrant()`. The app shows a prompt
   listing what the plugin asks for; the answer is persisted.
3. The user can revoke per-plugin in **Settings ▸ Plugins ▸ <plugin> ▸ Native
   Access**, or flip the global **Native Capability** switch in Settings ▸
   Plugins. Revoking, disabling, uninstalling, or turning the master switch off
   removes tracked injections, hooks, constraints, and observers and restores
   tracked `set` properties on existing objects. For each object and property
   key, the first successful writer keeps the original value until restored;
   other plugins get a conflict for that key, even through a different handle.
   This does not track side effects of `invoke` or unrelated UIKit properties.

Without a grant every `ctx.native.*` op rejects; the declarative API keeps
working.

## Transport

The existing length-prefixed JSON-RPC Unix socket is upgraded to a persistent
bidirectional connection: the app sends `registerAppExecutor` and keeps the fd;
the host sends `native.exec` / `native.requestGrant` requests down it and the
app answers with response frames; the app pushes `native.event` frames up it
for executor callbacks (`subscribe` and `hook`). Outbound app frames (`reply`
and `native.event`) are write-serialized, and event pushes run off the main
actor on a dedicated serial queue so UIKit hooks never block on socket I/O.
When a new app process connects via `registerAppExecutor`, the host
automatically re-activates enabled plugins whose `"native"` grant is active so
hooks, observers, and injected layers attach to the fresh UIKit process without
a manual reload. In the in-process fallback the same contract dispatches
directly between `PluginNativeExecutor` and `PluginRuntimeEngine` on the main
actor. Ops time out (10 s) and are rate-limited (60 ops/s/plugin) and
object-capped (256 live owned handles/plugin; weak queried handles do not
consume the owned quota).

## API (all return Promises)

- `requestGrant()` → `Bool`
- `query(match, { limit, handle })` → `{ views: [descriptor] }`. `match` accepts
  `className`, `classSuffix`, `classContains`, `identifier`, `text`, `regex`,
  `predicate` (NSPredicate format). `className` matches the full runtime name
  (`Luros.ComposerView`) or, when it carries no dot, the base name
  (`ComposerView`) — a plugin never has to guess the module. `classSuffix` and
  `classContains` match a fragment of the full name.
  No node budget; results capped by `limit` (default 200, max 1000).
- `tree({ depth, handle, layers })` → nested window/view descriptors.
  `layers: true` adds each view's own `layer` descriptor (no sublayer recursion).
- `layerTree({ handle, depth })` → `{ layer: descriptor }` for the layer the
  handle names — a view handle gives its own layer — recursing into `children`
  (default depth 8, max 64; `0` returns just the node). Without a handle it
  answers `{ layers: [...] }`, the windows' layers, so a plugin that lost its
  handle can still see what is on screen. Every node carries a weak `handle`, so
  a plugin can inspect or address any sublayer it finds. This is the self-check: `class`,
  `frame`, `bounds`, `position`, `anchorPoint`, `opacity`, `hidden`,
  `masksToBounds`, `cornerRadius`, `backgroundColor`, `borderColor`,
  `shadowColor`/`shadowOpacity`/`shadowRadius`/`shadowOffset`/`shadowPath`,
  `sublayers` (count), `superlayer` (class name, `null` when detached), and for a
  `CAShapeLayer` `fillColor`, `strokeColor`, `path` (`{ empty, elements, bounds }`),
  `lineWidth`, `strokeStart`, `strokeEnd`, `fillRule`, `lineCap`, `lineJoin`.
  `CAGradientLayer`, `CATextLayer` and `CAEmitterLayer` add their own fields.
- `create({ class, interactive })` → `{ handle }`. Any `UIView`/`CALayer` or
  `NSObject` subclass instantiable by name, plus app-registered Swift
  `UIViewController` subclasses (such as `SettingsViewController` and its
  sub-pages) constructed through the app factory. A view defaults to
  `interactive: true`; a transparent host view laid over existing content
  intercepts touches unless you pass `interactive: false`. A `CALayer` never
  does. Owned handles created via `create` should be released with `release`
  (or `remove(handle, true)` for view/layer subtrees) when no longer needed.
- `set(handle, key, value, hint)` → `{ ok, applied, value? }`. `hint` selects
  the codec: `color`, `font`, `point`, `size`, `rect`, `transform`, `insets`,
  `path`; without one it is inferred from the key (`fillColor` → color, `path`
  → path, `frame` → rect, `position` → point, `transform` → transform, …).
  `applied` says which route took the key: `layer` for a CG-typed property, `kvc`
  for the rest. A layer's CG-typed properties are assigned through their real
  types, never KVC: `fillColor`/`strokeColor`/`backgroundColor`/`borderColor`/
  `shadowColor` take a `CGColor`, `path`/`shadowPath` a `CGPath`,
  `transform`/`sublayerTransform` a `CATransform3D` (the 2-D description or the
  full `m11`…`m44` matrix), and `CAGradientLayer.colors` an array of colors. For
  those keys the answer carries `value`, what the layer holds afterwards. A key
  the handle's class does not have is refused with its reason — `path` on a plain
  `CALayer` answers `badRequest: path is a CAShapeLayer property; this handle is
  CALayer` instead of a KVC exception. On a view handle a `layer.…` key addresses
  the view's own layer. Everything else stays KVC, where structs (`CGRect`,
  `CGPoint`, `CGSize`, `CGAffineTransform`) box themselves.
- `add(parentHandle, childHandle, index?)` → `{ ok, children, parentClass }`.
  addSubview / insertArrangedSubview / addSublayer (UIView→CALayer attaches to
  `view.layer`, honouring `index`). `children` is the parent's child count after
  the add — `sublayers.count` for a layer parent — so a plugin can prove the
  child landed without looking at the screen.
- `remove(handle, releaseTree?)`, `release(handle)`. `releaseTree` defaults to
  false (detach only). Pass **true whenever you rebuild a subtree**: it detaches
  the root and reclaims every handle this plugin owns inside it (plus observers
  attached to it), returning `{ ok, released }`. Without it, repeated rebuilds
  leak handles until the 256-object per-plugin cap rejects `create`.
- `constrain({ handle, anchor, toHandle, toAnchor, constant, priority, active })`.
- `animate({ handle, keyPath, from, to, duration, values, keyTimes, repeat, autoreverses, begin, fill, timing, hint, id })`
  — CABasicAnimation, or CAKeyframeAnimation when `values` is present. `begin`
  offsets the start (seconds from now), `fill` is a CAMediaTimingFillMode
  (default `both`, so delayed animations hold their from-value), `timing` is a
  CAMediaTimingFunction name (e.g. `easeOut`). `hint` decodes `from`/`to`/`values`
  like `set` does (inferred from `keyPath` when absent), and a color becomes a
  `CGColor` — a UIColor in `toValue` interpolates nothing.
- `subscribe({ handle, event, keyPath, name, id }, handler)` → subscription id.
  `event`: `tap`, `pan`, `valueChanged`, `kvo`, `notification`, `displayLink`.
- `unsubscribe(id)`.
- `controllers({ depth })` → `{ controllers: [...] }` walking every window's
  `rootViewController` tree (`children` and `presented`). Each node carries weak
  handles `handle`, `viewHandle`, `navigationItemHandle`, and
  `navigationControllerHandle`, plus `class`, `title`, and `isViewLoaded`.
- `menuItems(handle)` → `{ items: [...] }` for a `UIMenu`, `UIBarButtonItem`, or
  `UIButton` handle, recursively flattening submenus and fulfilling
  `UIDeferredMenuElement` providers. Each item carries `title`, `subtitle`,
  `identifier`, `destructive`, `disabled`, `hidden`, and a weak `handle` to the
  `UIAction` (triggerable via `invoke({ handle, selector: 'performWithSender:target:', args: [null, null] })`).
  The executor retains the latest batch of materialized `UIAction` objects per
  plugin until the next `menuItems` call or `restore`, so actions produced by
  uncached deferred menu elements remain live for the subsequent `invoke`.
- `invoke({ handle | class, selector, args, hint, argHints })` — arbitrary
  Objective-C reflection via `NSInvocation`, wrapped in an ObjC `@catch`.
  Supports instance and class selectors of any arity and standard ObjC types
  (objects, classes, `SEL`, `BOOL`, integers, floats/doubles, `CGRect`/`CGPoint`/
  `CGSize`/`UIEdgeInsets`/`NSRange`/`CGAffineTransform`, `null` for `nil`/blocks).
  Pass `{ $handle: id }` anywhere in `args` (including inside arrays such as
  `setRightBarButtonItems:animated:`) to supply a live object handle; `argHints`
  gives per-argument codec hints (including `url` and `indexPath`). Bare Swift
  class names resolve inside the app module automatically. When the result is an
  object, the response carries a weak `handle` (and `handles` when the result is
  an array of objects). Because returned handles are weak, freshly allocated
  autoreleased objects that are not cached by UIKit or retained by the receiver
  may deallocate between RPC calls; prefer `create` or UIKit-cached factories
  when passing an object into a later call.
- `hook({ class, selector, mode, signature, classMethod, id }, handler)` → hook id.
  `mode`: `before`, `after`, `replace`; `signature`: optional (auto-inferred when
  omitted) — `v`, `o`, `vo`, `vB`, `voB`, `voo`, `oo`. Supports subclass hooking
  of inherited methods (via `class_addMethod`) and class methods
  (`classMethod: true`). One active hook per `(class, selector)`. Hook events
  carry `{ self, class, args }` where `self` is a weak handle to the receiver.
  `replace` suppresses the original and fires the event (JS cannot return a value
  synchronously).
- `unhook(id)`, `restore()`.

View descriptors carry `handle`, `class`, `frame`, `bounds`, `center`, `alpha`,
`hidden`, `interactive`, `transform`, and `identifier`/`text` when present;
layer descriptors are listed under `layerTree` above.
Colors accept semantic names (`label`, `systemGreen`, …), `#RRGGBB[AA]`, or
`{r,g,b,a}`. Paths are command lists: `moveTo`, `lineTo`, `curveTo`/`cubicTo`,
`quadTo`, `close`.

## Decorative overlays

Decoration must not take touches. Two safe shapes:

- **Layers on the target's own layer** (preferred). A `CALayer` never intercepts
  touches, and it follows the target's layout for free:
  ```js
  var found = await ctx.native.query({ className: 'ComposerView' }, { limit: 1 });
  var composer = found.views[0];
  var canvas = await ctx.native.create({ class: 'CALayer' });
  await ctx.native.set(canvas.handle, 'frame', composer.bounds, 'rect');
  await ctx.native.add(composer.handle, canvas.handle);   // attaches to composer.layer
  ```
- **A host view**, when the overlay needs its own `clipsToBounds`, mask or
  transform. Create it **non-interactive**:
  ```js
  var host = await ctx.native.create({ class: 'UIView', interactive: false });
  ```
  `interactive` defaults to **true**, so a transparent host view laid over the
  composer eats every tap on it: the field never takes focus and the keyboard
  never comes up, while every op still answers ok. Passing `interactive: false`
  at creation is the fix; `set(handle, 'userInteractionEnabled', false)` afterwards
  works too (the KVC key is `userInteractionEnabled`, not `isUserInteractionEnabled`).

## Plugin Engineering Conventions

- **Prefer declarative slots first.** Use `ctx.ui.navbar`, `ctx.ui.composer`,
  `ctx.ui.menus`, `ctx.ui.settings`, `ctx.ui.overlays`, and `ctx.ui.theme`
  (see [Plugins.md](Plugins.md)) whenever they express the UI change. Reserve
  `ctx.native` for custom rendering, controller/menu dispatch, and behaviors
  that declarative slots do not expose.
- **Deduplicate `requestGrant()`.** Share one in-flight promise inside the
  plugin so concurrent startup hooks and panel messages never present stacked
  grant alerts.
- **Clean up explicitly in `deactivate()`.** Call `unhook(id)` and
  `unsubscribe(id)` for every active hook/subscription and release owned
  handles, rather than relying solely on host-side restore.
- **Debounce and guard high-frequency hooks.** Coalesce layout, KVO, and
  navigation callbacks with a timer and a re-entrancy flag so bursty UIKit
  updates stay comfortably below the 60 ops/s/plugin rate limit.
- **Release temporary controller handles after presentation.** When pushing or
  presenting a controller created with `create({ class })`, call `release` once
  UIKit retains it so the owned-handle quota stays bounded.

## Safety

- Main-actor execution; ObjC exceptions caught by `PluginNativeExceptionGuard`.
- Per-plugin grant + global master switch; revoke/disable/uninstall/master-off
  restores swizzles (saved IMP), injected views **and layers**, constraints,
  observers, handles. `remove(root, true)` also drops the tracking entries for
  everything inside the subtree, so a rebuild loop leaks neither handles nor
  detached views.
- Audit lines go to the plugin log (`native: …`).
- A `CAShapeLayer` added to a view's layer does not intercept touches, so
  decorative overlays are non-blocking by construction.

## Troubleshooting

- **`ctx.native` is `undefined` after reinstalling Luros.** The running process
  still holds the old image; a new build on disk changes nothing until the app
  restarts. In `icli proc list` the stale `Luros` is the one whose `executable`
  is empty; kill it and launch the app again.
- **A layer is attached but invisible.** Check it with `layerTree` instead of
  the screen: `superlayer` names the parent it really sits in, `path.empty` and
  `path.elements` say whether the geometry landed, `fillColor`/`strokeColor`
  report the color the layer holds, and `opacity`/`hidden`/`masksToBounds` and
  the parent's `bounds` explain a clipped or transparent draw. A `CGColor`
  property fed a UIColor paints nothing and raises nothing — the executor
  assigns those through their real types, so a color that reads back `null`
  means the value never decoded (check the JSON and the hint).
- **An op rejects: read the reason.** The executor's message reaches the plugin
  (`badRequest: path is a CAShapeLayer property; this handle is CALayer`,
  `badRequest: Handle 7 is not live: it was released (remove(…, true) or
  release) or belongs to another plugin`, `unavailable: Native op rate limit
  exceeded`). A build before `LurosError` carried its message shows only
  "…LurosError error 1" — install a current one before diagnosing anything else.
- **`set` answers `applied: "kvc"` for a key you expected to be typed**, or a
  handle stops working after a rebuild: `remove(root, true)` releases every
  handle the plugin owns inside the subtree, so re-`create` or re-`query` after
  it; and a CG-typed key only takes the `layer` route on a class that has it
  (`fillColor` needs a `CAShapeLayer`, `colors` a `CAGradientLayer`).
- **The composer stops taking taps, or the keyboard never comes up.** A host
  `UIView` created without `interactive: false` is interactive by default and
  covers the content beneath it. Recreate it with `interactive: false`, or set
  `userInteractionEnabled` to false, or attach the decoration as a `CALayer`
  instead — layers never intercept touches. See Decorative overlays above.
- `create` rejects with "Object quota exceeded" once a plugin holds 256 live
  handles; the rejection lands in the plugin log. Rebuild loops must call
  `remove(oldRoot, true)` (or `release` each handle) before creating again.
- Ops reject with "Native op timed out" after 10 s, or "rate limit exceeded"
  above 60 ops/s/plugin; batch work and debounce layout-driven rebuilds.
- "Plugin has not been granted the native capability" / "Native capability is
  turned off": call `requestGrant()` and check Settings ▸ Plugins.

## Verification

On a device with the Luros toolchain environment and `ldid`, run:

```sh
python3 Scripts/test-plugin-native-layer.py
python3 Scripts/test-plugin-native-socket.py
```

The first compiles the production codec and JS value conversion. It counts
pixels offscreen, checks that JS numbers `0`/`1` stay numbers, and that an
empty path has no `bounds` field. It also checks that an unencodable RPC result
becomes an error with the same request ID.

The second compiles the production JS native bindings, frame codec, host
bridge, app socket client, and main-actor executor into an isolated device
executable. A real, private Unix socket carries requests and events. Its
listener, grant store and UIKit window are fixtures; it does not start the
full plugin host or the installed app. It checks composer hit-testing,
settings view/constraint removal, and the order, arguments and rollback of
`vo` hooks. The device SDK lacks the `UIAction` Swift overlay link stub, so the
fixture excludes the `valueChanged` branch and verifies notification delivery
and removal instead. Neither script installs a package or opens an app.

The release gate still needs the full Luros app and host on Xcode, with a
private socket and test store. Run `make check` there as well. In that harness,
exercise production registration, disable, grant revocation and master-off;
check restoration of properties on pre-existing objects and conflicts between
two plugins. The device subset does not establish those guarantees.

## Examples

- `Documents/Plugins/examples/composer-vines/` grows a hand-drawn vine around
  the composer's glass card (`ComposerView` inset 10 pt, outset 4 pt): a
  perimeter sampled with organic wobble and closed Catmull-Rom cubics,
  stroke-grown with `strokeEnd`, leaves anchored at their base and scaled in,
  corner tendrils and small flowers, all transforms baked into path points. It
  subscribes to `ComposerView.layer` `bounds` (KVO) and re-grows on resize
  (keyboard, multiline, approval bar), releasing the previous canvas with
  `remove(canvas, true)` so the handle quota stays bounded.
- `Documents/Plugins/examples/chat-toolbar/` combines declarative
  `ctx.ui.navbar` items (with custom SF Symbols, `iconSize`, and `spacing`), an
  in-process HTML configuration panel, and `ctx.native` reflection
  (`controllers`, `menuItems`, `create`, `invoke`) to expose Settings pages,
  chat menu actions, quick prompts, URLs, and arbitrary Objective-C entry points
  from the chat navigation bar.
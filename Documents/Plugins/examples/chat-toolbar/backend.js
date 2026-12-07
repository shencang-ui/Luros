// Chat Toolbar — customizable chat title-bar controls.
// Declares navigation bar buttons through `ctx.ui.navbar` (with custom SF
// Symbols, `iconSize`, and `spacing`) and uses `ctx.native` for controller
// navigation, deferred menu dispatch, and optional `hideNativeMore`.

var STORAGE_KEY = 'chatToolbar.config.v1';
var ctx = null;

var SETTINGS_CLASS_MAP = {
    root: 'SettingsViewController',
    preferences: 'ChatPreferencesController',
    desktopPet: 'DesktopPetController',
    modelProviders: 'ModelProvidersController',
    defaultModels: 'DefaultModelsController',
    permissionMode: 'PermissionModeController',
    promptInjection: 'PromptInjectionController',
    memories: 'MemoriesController',
    skills: 'SkillsController',
    plugins: 'PluginsController',
    toolchain: 'ToolchainController',
    sdks: 'SDKListController',
    developmentTools: 'DevelopmentToolController',
    apps: 'AppsController',
    templates: 'TemplatesController',
    storage: 'StorageController',
    weChat: 'ChannelController',
    git: 'GitSettingsController',
    about: 'AboutViewController'
};

var MORE_MENU_KEYWORDS = {
    newChat: ['new conversation', '新建对话', '新对话'],
    rename: ['rename conversation', '重命名'],
    compact: ['compact context', '压缩上下文', '压缩'],
    git: ['open git', 'git'],
    terminal: ['open terminal', '终端', 'terminal'],
    files: ['browse files', '浏览文件', '文件'],
    team: ['team', '团队'],
    distribute: ['distribute', '分发', '打包'],
    delete: ['delete conversation', '删除对话', '删除']
};

// Fallback symbol for initial PluginSafeSymbol placeholder before ctx.native
// applies the exact arbitrary SF Symbol & point size.
var FALLBACK_SAFE_SYMBOL = {
    'arrow.triangle.branch': 'link',
    'folder': 'doc.text',
    'pencil': 'wand.and.stars',
    'square.and.pencil': 'wand.and.stars',
    'square.and.arrow.up': 'arrow.clockwise',
    'person.3': 'sparkles',
    'pawprint': 'star',
    'brain': 'sparkles',
    'shippingbox': 'hammer',
    'wrench.and.screwdriver': 'hammer',
    'app.badge': 'puzzlepiece.extension',
    'doc.on.doc': 'doc.text',
    'internaldrive': 'memorychip',
    'message': 'bell',
    'text.quote': 'doc.text',
    'sidebar.left': 'slider.horizontal.3',
    'paperplane': 'bolt',
    'ellipsis.circle': 'slider.horizontal.3'
};

var DEFAULT_CONFIG = {
    maxVisible: 3,
    hideNativeMore: false,
    iconSize: 17,
    iconSpacing: 8,
    items: [
        { id: 'settings', title: '设置', symbol: 'gearshape', kind: 'settings', target: 'root' },
        { id: 'terminal', title: '终端', symbol: 'terminal', kind: 'moreMenu', target: 'terminal' }
    ]
};

var state = {
    granted: false,
    grantPromise: null,
    hookID: null,
    navItemsHookID: null,
    slotSubID: null,
    activeSubID: null,
    registeredNavIDs: [],
    styleTimer: null,
    settleTimers: [],
    syncing: false,
    syncPending: false,
    overflowBackdropHandle: null,
    overflowSubIDs: []
};

function clone(obj) {
    return JSON.parse(JSON.stringify(obj));
}

function fallbackSymbol(name) {
    var key = String(name || 'sparkles').trim();
    return FALLBACK_SAFE_SYMBOL[key] || key;
}

function clamp(val, min, max, fallback) {
    var n = Number(val);
    if (!isFinite(n)) return fallback;
    return Math.max(min, Math.min(max, n));
}

function loadConfig() {
    try {
        var raw = ctx.storage.get(STORAGE_KEY);
        if (!raw || typeof raw !== 'object') return clone(DEFAULT_CONFIG);
        var items = Array.isArray(raw.items) ? raw.items.filter(function(it) {
            return it && typeof it === 'object' && it.kind;
        }) : clone(DEFAULT_CONFIG.items);
        return {
            maxVisible: Math.floor(clamp(raw.maxVisible, 0, 3, 3)),
            hideNativeMore: Boolean(raw.hideNativeMore),
            iconSize: Math.round(clamp(raw.iconSize, 12, 28, 17)),
            iconSpacing: Math.round(clamp(raw.iconSpacing, -8, 24, 8)),
            items: items
        };
    } catch (e) {
        return clone(DEFAULT_CONFIG);
    }
}

function saveConfig(cfg) {
    var clean = {
        maxVisible: Math.floor(clamp(cfg.maxVisible, 0, 3, 3)),
        hideNativeMore: Boolean(cfg.hideNativeMore),
        iconSize: Math.round(clamp(cfg.iconSize, 12, 28, 17)),
        iconSpacing: Math.round(clamp(cfg.iconSpacing, -8, 24, 8)),
        items: Array.isArray(cfg.items) ? cfg.items.map(function(it, idx) {
            return {
                id: String(it.id || ('item-' + idx + '-' + Date.now())),
                title: String(it.title || '快捷入口'),
                symbol: String(it.symbol || 'sparkles').trim() || 'sparkles',
                kind: String(it.kind || 'settings'),
                target: it.target !== undefined && it.target !== null ? String(it.target) : '',
                prompt: it.prompt ? String(it.prompt) : undefined,
                url: it.url ? String(it.url) : undefined,
                className: it.className ? String(it.className) : undefined,
                selector: it.selector ? String(it.selector) : undefined,
                args: Array.isArray(it.args) ? it.args : undefined,
                push: it.push ? true : undefined
            };
        }) : []
    };
    ctx.storage.set(STORAGE_KEY, clean);
    return clean;
}

function walkControllers(nodes, predicate) {
    if (!Array.isArray(nodes)) return null;
    for (var i = 0; i < nodes.length; i++) {
        var node = nodes[i];
        if (!node) continue;
        if (predicate(node)) return node;
        if (node.presented) {
            var p = walkControllers([node.presented], predicate);
            if (p) return p;
        }
        if (node.children) {
            var c = walkControllers(node.children, predicate);
            if (c) return c;
        }
    }
    return null;
}

async function findController(suffix) {
    var res = await ctx.native.controllers({ depth: 16 });
    var needle = suffix.toLowerCase();
    return walkControllers(res && res.controllers, function(node) {
        var cls = String(node.class || '').toLowerCase();
        return cls === needle || cls.endsWith('.' + needle);
    });
}

async function getRightBarItemHandles(chat) {
    if (!chat || !chat.navigationItemHandle) return [];
    var res = await ctx.native.invoke({
        handle: chat.navigationItemHandle,
        selector: 'rightBarButtonItems'
    });
    if (res && Array.isArray(res.handles) && res.handles.length > 0) {
        return res.handles;
    }
    var single = await ctx.native.invoke({
        handle: chat.navigationItemHandle,
        selector: 'rightBarButtonItem'
    });
    return (single && single.handle) ? [single.handle] : [];
}

async function findNativeMoreHandle(chat) {
    var handles = await getRightBarItemHandles(chat);
    for (var i = 0; i < handles.length; i++) {
        var menuCheck = await ctx.native.invoke({
            handle: handles[i],
            selector: 'menu'
        });
        if (menuCheck && menuCheck.handle) {
            return handles[i];
        }
    }
    return handles.length > 0 ? handles[0] : null;
}

async function makeSystemSymbolImage(symbolName) {
    var name = String(symbolName || 'sparkles').trim();
    if (!name) return null;
    try {
        var plain = await ctx.native.invoke({
            class: 'UIImage',
            selector: 'systemImageNamed:',
            args: [name]
        });
        if (plain && plain.handle) return plain.handle;
    } catch (e) {}
    return null;
}

async function applyStackSpacingFromButtonView(btnViewHandle, spacing) {
    var cur = btnViewHandle;
    for (var depth = 0; depth < 3 && cur; depth++) {
        var sup = await ctx.native.invoke({ handle: cur, selector: 'superview' });
        if (!sup || !sup.handle) break;
        var cls = (sup.result && sup.result.class) ? String(sup.result.class) : '';
        if (cls.indexOf('StackView') !== -1) {
            await ctx.native.set(sup.handle, 'spacing', Number(spacing));
            return sup.handle;
        }
        cur = sup.handle;
    }
    return null;
}

function clearSettleTimers() {
    for (var i = 0; i < state.settleTimers.length; i++) {
        clearTimeout(state.settleTimers[i]);
    }
    state.settleTimers = [];
}

async function applyGeometryOnly() {
    if (!state.granted || state.syncing) return;
    try {
        var cfg = loadConfig();
        var chat = await findController('ChatController');
        if (!chat) return;
        var handles = await getRightBarItemHandles(chat);
        if (!handles.length) return;

        var hasOverflow = cfg.items.length > cfg.maxVisible;
        var directLimit = hasOverflow ? Math.min(cfg.maxVisible, 2) : Math.min(cfg.maxVisible, 3);
        var visible = cfg.items.slice(0, directLimit);
        var validLabels = {};
        if (cfg.items.length > directLimit) validLabels['更多快捷入口'] = true;
        for (var j = 0; j < visible.length; j++) {
            validLabels[visible[j].title || '快捷入口'] = true;
        }

        var scale = Math.max(0.65, Math.min(1.8, Number(cfg.iconSize || 17) / 17.0));
        var stackDone = false;

        for (var i = 0; i < handles.length; i++) {
            var h = handles[i];
            var labelRes = await ctx.native.invoke({ handle: h, selector: 'accessibilityLabel' });
            var label = labelRes && typeof labelRes.result === 'string' ? labelRes.result : '';
            if (!validLabels[label]) continue;
            try {
                var cv = await ctx.native.invoke({ handle: h, selector: 'customView' });
                if (cv && cv.handle) continue;
            } catch (e) {}
            try {
                var viewRes = await ctx.native.invoke({ handle: h, selector: 'view' });
                if (viewRes && viewRes.handle) {
                    var imgs = await ctx.native.query({ className: 'UIImageView' }, { handle: viewRes.handle, limit: 4 });
                    var ivs = (imgs && Array.isArray(imgs.views)) ? imgs.views : [];
                    for (var m = 0; m < ivs.length; m++) {
                        await ctx.native.set(ivs[m].handle, 'transform', { scale: scale }, 'transform');
                    }
                    if (!stackDone) {
                        var stack = await applyStackSpacingFromButtonView(viewRes.handle, cfg.iconSpacing);
                        if (stack) stackDone = true;
                    }
                }
            } catch (e) {}
        }
    } catch (e) {}
}

function scheduleLegacySettlePasses() {
    clearSettleTimers();
    // Re-read live barItem.view after UIKit post-setImage layout and after
    // RootInterfaceController finishes async chat restore + syncBarItems.
    var delays = [160, 850, 1700];
    for (var i = 0; i < delays.length; i++) {
        (function(ms) {
            var t = setTimeout(function() {
                applyGeometryOnly();
            }, ms);
            state.settleTimers.push(t);
        })(delays[i]);
    }
}

async function applyCustomBarStyles(retryCount) {
    if (!state.granted) return;
    if (state.syncing) {
        state.syncPending = true;
        return;
    }
    var attempt = Number(retryCount || 0);
    var shouldRetry = false;
    state.syncing = true;
    try {
        var cfg = loadConfig();
        var chat = await findController('ChatController');
        if (!chat) {
            shouldRetry = attempt < 3;
            return;
        }
        var handles = await getRightBarItemHandles(chat);
        if (!handles.length) {
            shouldRetry = attempt < 3;
            return;
        }

        var hasOverflow = cfg.items.length > cfg.maxVisible;
        var directLimit = hasOverflow ? Math.min(cfg.maxVisible, 2) : Math.min(cfg.maxVisible, 3);
        var visible = cfg.items.slice(0, directLimit);

        // Build lookup by accessibilityLabel -> desired symbol.
        var symbolByLabel = {};
        if (cfg.items.length > directLimit) {
            symbolByLabel['更多快捷入口'] = 'ellipsis.circle';
        }
        for (var j = 0; j < visible.length; j++) {
            symbolByLabel[visible[j].title || '快捷入口'] = visible[j].symbol;
        }

        var scale = Math.max(0.65, Math.min(1.8, Number(cfg.iconSize || 17) / 17.0));
        var stackHandle = null;
        var imageViewHandles = [];
        var matchedLegacyCount = 0;

        for (var i = 0; i < handles.length; i++) {
            var h = handles[i];
            var labelRes = await ctx.native.invoke({ handle: h, selector: 'accessibilityLabel' });
            var label = labelRes && typeof labelRes.result === 'string' ? labelRes.result : '';
            var desiredSymbol = symbolByLabel[label];
            if (!desiredSymbol) {
                var menuCheck = await ctx.native.invoke({ handle: h, selector: 'menu' });
                if (menuCheck && menuCheck.handle) {
                    await ctx.native.invoke({
                        handle: h,
                        selector: 'setHidden:',
                        args: [Boolean(cfg.hideNativeMore)]
                    });
                }
                continue;
            }

            // If the upgraded native PluginGlobalUIEngine already created a styled
            // customView UIButton (with exact SF Symbol, pointSize, and spacing),
            // do not overwrite or double-scale it.
            try {
                var cv = await ctx.native.invoke({ handle: h, selector: 'customView' });
                if (cv && cv.handle) continue;
            } catch (e) {}

            matchedLegacyCount++;

            // 1) Set arbitrary SF Symbol (e.g. `arrow.triangle.branch`) on both
            //    UIBarButtonItem and its primaryAction.
            var imgHandle = await makeSystemSymbolImage(desiredSymbol);
            if (imgHandle) {
                await ctx.native.invoke({
                    handle: h,
                    selector: 'setImage:',
                    args: [{ $handle: imgHandle }]
                });
                try {
                    var pa = await ctx.native.invoke({ handle: h, selector: 'primaryAction' });
                    if (pa && pa.handle) {
                        await ctx.native.invoke({
                            handle: pa.handle,
                            selector: 'setImage:',
                            args: [{ $handle: imgHandle }]
                        });
                    }
                } catch (e) {}
            }

            // 2) Scale the real UIImageView inside the UIBarButtonItem's view
            //    and adjust the enclosing _UIButtonBarStackView spacing.
            try {
                var viewRes = await ctx.native.invoke({ handle: h, selector: 'view' });
                if (viewRes && viewRes.handle) {
                    var imgs = await ctx.native.query({ className: 'UIImageView' }, { handle: viewRes.handle, limit: 4 });
                    var ivs = (imgs && Array.isArray(imgs.views)) ? imgs.views : [];
                    for (var m = 0; m < ivs.length; m++) {
                        imageViewHandles.push(ivs[m].handle);
                        await ctx.native.set(ivs[m].handle, 'transform', { scale: scale }, 'transform');
                    }
                    if (!stackHandle) {
                        stackHandle = await applyStackSpacingFromButtonView(viewRes.handle, cfg.iconSpacing);
                    }
                }
            } catch (e) {}
        }

        if (matchedLegacyCount > 0 && (imageViewHandles.length === 0 || !stackHandle) && attempt < 3) {
            shouldRetry = true;
        } else if (matchedLegacyCount > 0) {
            // Follow-up geometry passes after UIKit layout and async launch restore settle.
            scheduleLegacySettlePasses();
        }
    } catch (e) {
        if (attempt < 3) {
            shouldRetry = true;
        } else {
            ctx.log.warn('chat-toolbar style sync: ' + (e && e.message ? e.message : String(e)));
        }
    } finally {
        state.syncing = false;
        if (state.syncPending) {
            state.syncPending = false;
            scheduleBarStyleSync(80, 0);
        } else if (shouldRetry) {
            var delays = [250, 500, 900];
            scheduleBarStyleSync(delays[attempt] || 900, attempt + 1);
        }
    }
}

function scheduleBarStyleSync(delayMs, retryCount) {
    if (state.styleTimer) {
        clearTimeout(state.styleTimer);
        state.styleTimer = null;
    }
    var nextRetry = Number(retryCount || 0);
    state.styleTimer = setTimeout(function() {
        state.styleTimer = null;
        applyCustomBarStyles(nextRetry);
    }, delayMs || 140);
}

async function dismissOverflowMenu() {
    var subs = state.overflowSubIDs.slice();
    state.overflowSubIDs = [];
    for (var i = 0; i < subs.length; i++) {
        try { await ctx.native.unsubscribe(subs[i]); } catch (e) {}
    }
    if (state.overflowBackdropHandle) {
        var h = state.overflowBackdropHandle;
        state.overflowBackdropHandle = null;
        try { await ctx.native.remove(h, true); } catch (e) {}
    }
}

async function showOverflowMenu(overflowItems) {
    await dismissOverflowMenu();
    var chat = await findController('ChatController');
    if (!chat || !chat.viewHandle) return;

    var tree = await ctx.native.tree({ depth: 1 });
    var rootWin = (tree && tree.windows && tree.windows[0]) || null;
    var hostHandle = (rootWin && rootWin.handle) || chat.viewHandle;
    var winBounds = (rootWin && rootWin.bounds) || { x: 0, y: 0, w: 390, h: 844 };

    var backdrop = await ctx.native.create({ class: 'UIView', interactive: true });
    state.overflowBackdropHandle = backdrop.handle;
    await ctx.native.set(backdrop.handle, 'frame', winBounds, 'rect');
    await ctx.native.set(backdrop.handle, 'backgroundColor', { r: 0, g: 0, b: 0, a: 0.14 }, 'color');
    await ctx.native.add(hostHandle, backdrop.handle);

    var dismissSub = await ctx.native.subscribe({ handle: backdrop.handle, event: 'tap' }, function() {
        dismissOverflowMenu();
    });
    state.overflowSubIDs.push(dismissSub);

    var rowHeight = 44;
    var cardWidth = 216;
    var cardHeight = Math.max(1, overflowItems.length) * rowHeight + 12;
    var cardX = Math.max(12, winBounds.w - cardWidth - 14);
    var cardY = 98;

    var card = await ctx.native.create({ class: 'UIView', interactive: true });
    await ctx.native.set(card.handle, 'frame', { x: cardX, y: cardY, w: cardWidth, h: cardHeight }, 'rect');
    await ctx.native.set(card.handle, 'backgroundColor', 'secondarySystemBackground', 'color');
    await ctx.native.set(card.handle, 'layer.cornerRadius', 14);
    await ctx.native.set(card.handle, 'layer.masksToBounds', false);
    await ctx.native.set(card.handle, 'layer.shadowOpacity', 0.2);
    await ctx.native.set(card.handle, 'layer.shadowRadius', 16);
    await ctx.native.set(card.handle, 'layer.shadowOffset', { w: 0, h: 6 }, 'size');
    await ctx.native.add(backdrop.handle, card.handle);

    var cfg = loadConfig();
    for (var i = 0; i < overflowItems.length; i++) {
        var item = overflowItems[i];
        var y = 6 + i * rowHeight;
        var rowView = await ctx.native.create({ class: 'UIView', interactive: true });
        await ctx.native.set(rowView.handle, 'frame', { x: 8, y: y, w: cardWidth - 16, h: rowHeight }, 'rect');
        await ctx.native.add(card.handle, rowView.handle);

        var iconImg = await makeSystemSymbolImage(item.symbol || 'sparkles');
        if (iconImg) {
            var iv = await ctx.native.create({ class: 'UIImageView', interactive: false });
            await ctx.native.set(iv.handle, 'frame', { x: 10, y: 11, w: 22, h: 22 }, 'rect');
            await ctx.native.set(iv.handle, 'contentMode', 1);
            await ctx.native.set(iv.handle, 'tintColor', 'label', 'color');
            await ctx.native.invoke({ handle: iv.handle, selector: 'setImage:', args: [{ $handle: iconImg }] });
            await ctx.native.add(rowView.handle, iv.handle);
        }

        var label = await ctx.native.create({ class: 'UILabel', interactive: false });
        await ctx.native.set(label.handle, 'frame', { x: 40, y: 0, w: cardWidth - 62, h: rowHeight }, 'rect');
        await ctx.native.set(label.handle, 'text', item.title || item.target || '入口');
        await ctx.native.set(label.handle, 'textColor', 'label', 'color');
        await ctx.native.add(rowView.handle, label.handle);

        var sub = await ctx.native.subscribe({ handle: rowView.handle, event: 'tap' }, (function(targetItem) {
            return function() {
                dismissOverflowMenu().then(function() {
                    return executeItem(targetItem);
                }).catch(function(err) {
                    ctx.log.error('overflow action error: ' + String(err));
                });
            };
        })(item));
        state.overflowSubIDs.push(sub);
    }
}

function applyToolbar() {
    var oldIDs = state.registeredNavIDs.slice();
    state.registeredNavIDs = [];
    for (var i = 0; i < oldIDs.length; i++) {
        try { ctx.ui.navbar.removeItem(oldIDs[i]); } catch (e) {}
    }

    var cfg = loadConfig();
    var hasOverflow = cfg.items.length > cfg.maxVisible;
    var directLimit = hasOverflow ? Math.min(cfg.maxVisible, 2) : Math.min(cfg.maxVisible, 3);
    var visible = cfg.items.slice(0, directLimit);
    var overflow = cfg.items.slice(directLimit);

    var order = 10;
    if (overflow.length > 0) {
        var overflowID = 'toolbar-overflow';
        ctx.ui.navbar.setItem({
            id: overflowID,
            screen: 'ChatController',
            position: 'right',
            kind: 'icon',
            symbol: 'ellipsis.circle',
            iconSize: cfg.iconSize,
            spacing: cfg.iconSpacing,
            title: '更多快捷入口',
            order: order++,
            onTap: function() {
                showOverflowMenu(overflow).catch(function(err) {
                    ctx.log.error('chat-toolbar overflow failed: ' + String(err));
                });
                return {};
            }
        });
        state.registeredNavIDs.push(overflowID);
    }

    // Reverse so visual left-to-right order matches the configured list.
    for (var k = visible.length - 1; k >= 0; k--) {
        var item = visible[k];
        var navID = 'toolbar-' + item.id;
        ctx.ui.navbar.setItem({
            id: navID,
            screen: 'ChatController',
            position: 'right',
            kind: 'icon',
            symbol: item.symbol || fallbackSymbol(item.symbol),
            iconSize: cfg.iconSize,
            spacing: cfg.iconSpacing,
            title: item.title || '快捷入口',
            order: order++,
            onTap: (function(targetItem) {
                return function() {
                    ctx.log.info('chat-toolbar: tapped ' + (targetItem.title || targetItem.target));
                    executeItem(targetItem).catch(function(err) {
                        var msg = err && err.message ? String(err.message) : String(err);
                        ctx.log.error('chat-toolbar action failed: ' + msg);
                        ctx.ui.present.toast('标题栏动作失败', msg);
                    });
                    return {};
                };
            })(item)
        });
        state.registeredNavIDs.push(navID);
    }

    // Let PluginGlobalUIEngine finish building PluginInjectedBarButtonItems,
    // then patch arbitrary SF Symbols, custom iconSize, iconSpacing, and hideNativeMore.
    scheduleBarStyleSync(160);
}

function ensureGrant() {
    if (state.granted) return Promise.resolve(true);
    if (state.grantPromise) return state.grantPromise;
    state.grantPromise = ctx.native.requestGrant().then(function(ok) {
        state.granted = Boolean(ok);
        state.grantPromise = null;
        return state.granted;
    }, function(err) {
        state.grantPromise = null;
        throw err;
    });
    return state.grantPromise;
}

async function executeItem(item) {
    if (!item || !item.kind) return;

    if (item.kind === 'chatAction' && item.target === 'openToolbarConfig') {
        ctx.ui.present.panel();
        return;
    }
    if (item.kind === 'chatAction' && item.target === 'sendPrompt') {
        var prompt = String(item.prompt || '').trim();
        if (!prompt) throw new Error('未填写 Prompt 内容');
        ctx.service.triggerAgent({ prompt: prompt });
        return;
    }

    if (!(await ensureGrant())) {
        throw new Error('请先在「设置 ▸ 插件」授予 Native 权限');
    }

    if (item.kind === 'settings') {
        var clsName = SETTINGS_CLASS_MAP[item.target] || item.className || 'SettingsViewController';
        var chat = await findController('ChatController');
        if (!chat || !chat.navigationControllerHandle) {
            throw new Error('未找到聊天导航控制器');
        }
        var vc = await ctx.native.create({ class: clsName });
        try {
            await ctx.native.invoke({
                handle: chat.navigationControllerHandle,
                selector: 'pushViewController:animated:',
                args: [{ $handle: vc.handle }, true]
            });
        } finally {
            try { await ctx.native.release(vc.handle); } catch (e) {}
        }
        return;
    }

    if (item.kind === 'moreMenu') {
        var chatForMenu = await findController('ChatController');
        var moreHandle = await findNativeMoreHandle(chatForMenu);
        if (!moreHandle) {
            throw new Error('未找到原生更多菜单按钮');
        }
        var menuRes = await ctx.native.menuItems(moreHandle);
        var actions = (menuRes && Array.isArray(menuRes.items)) ? menuRes.items : [];
        var keywords = MORE_MENU_KEYWORDS[item.target] || [String(item.target || '').toLowerCase()];
        var matched = null;
        for (var i = 0; i < actions.length; i++) {
            var a = actions[i];
            var titleLower = String(a.title || '').toLowerCase();
            var idLower = String(a.identifier || '').toLowerCase();
            for (var j = 0; j < keywords.length; j++) {
                var kw = String(keywords[j]).toLowerCase();
                if (kw && (titleLower.indexOf(kw) !== -1 || idLower.indexOf(kw) !== -1)) {
                    matched = a;
                    break;
                }
            }
            if (matched) break;
        }
        if (!matched) {
            throw new Error('当前对话的「更多」菜单中没有找到匹配项：' + (item.title || item.target));
        }
        if (matched.disabled) {
            ctx.ui.present.toast(matched.title, '当前状态下该操作不可用');
            return;
        }
        await ctx.native.invoke({
            handle: matched.handle,
            selector: 'performWithSender:target:',
            args: [null, null]
        });
        return;
    }

    if (item.kind === 'chatAction') {
        if (item.target === 'modelSheet') {
            var chatVC = await findController('ChatController');
            if (!chatVC) throw new Error('未找到 ChatController');
            await ctx.native.invoke({ handle: chatVC.handle, selector: 'presentModelSheet' });
            return;
        }
        if (item.target === 'toggleSidebar') {
            var rootVC = await findController('RootInterfaceController');
            if (!rootVC) throw new Error('未找到 RootInterfaceController');
            await ctx.native.invoke({ handle: rootVC.handle, selector: 'toggleSidebar' });
            return;
        }
        throw new Error('未知聊天动作: ' + item.target);
    }

    if (item.kind === 'url') {
        var urlStr = String(item.url || item.target || '').trim();
        if (!urlStr) throw new Error('未填写 URL');
        var app = await ctx.native.invoke({ class: 'UIApplication', selector: 'sharedApplication' });
        await ctx.native.invoke({
            handle: app.handle,
            selector: 'openURL:options:completionHandler:',
            args: [urlStr, {}, null],
            argHints: ['url', null, null]
        });
        return;
    }

    if (item.kind === 'native') {
        var targetClass = String(item.className || item.target || '').trim();
        if (!targetClass) throw new Error('未填写目标类名');
        if (item.push || !item.selector) {
            var hostChat = await findController('ChatController');
            if (!hostChat || !hostChat.navigationControllerHandle) {
                throw new Error('未找到导航控制器');
            }
            var page = await ctx.native.create({ class: targetClass });
            try {
                await ctx.native.invoke({
                    handle: hostChat.navigationControllerHandle,
                    selector: 'pushViewController:animated:',
                    args: [{ $handle: page.handle }, true]
                });
            } finally {
                try { await ctx.native.release(page.handle); } catch (e) {}
            }
            return;
        }
        var matchedVC = await findController(targetClass);
        if (matchedVC) {
            await ctx.native.invoke({
                handle: matchedVC.handle,
                selector: String(item.selector),
                args: Array.isArray(item.args) ? item.args : []
            });
        } else {
            await ctx.native.invoke({
                class: targetClass,
                selector: String(item.selector),
                args: Array.isArray(item.args) ? item.args : []
            });
        }
    }
}

async function initNativeHook() {
    if (!(await ensureGrant())) return;
    try {
        state.hookID = await ctx.native.hook(
            { class: 'ChatController', selector: 'viewDidAppear:', mode: 'after', signature: 'vB' },
            function() {
                scheduleBarStyleSync(80);
            }
        );
    } catch (e) {}
    try {
        // Catch every rightBarButtonItems assignment (PluginGlobalUIEngine.reapplyAll,
        // RootInterfaceController.syncBarItems, ChatController, etc.) and immediately
        // re-apply custom SF Symbol, iconSize, iconSpacing, and hideNativeMore.
        state.navItemsHookID = await ctx.native.hook(
            { class: 'UINavigationItem', selector: 'setRightBarButtonItems:animated:', mode: 'after', signature: 'voB' },
            function() {
                scheduleBarStyleSync(60);
            }
        );
    } catch (e) {}
    try {
        state.slotSubID = await ctx.native.subscribe(
            { event: 'notification', name: 'com.fluoxetine.luros.plugins.ui-slots-changed' },
            function() {
                scheduleBarStyleSync(60);
            }
        );
    } catch (e) {}
    try {
        state.activeSubID = await ctx.native.subscribe(
            { event: 'notification', name: 'UIApplicationDidBecomeActiveNotification' },
            function() {
                scheduleBarStyleSync(120);
            }
        );
    } catch (e) {}
    scheduleBarStyleSync(120);
}

module.exports = {
    activate: function(pluginCtx) {
        ctx = pluginCtx;

        ctx.ui.commands.register({
            name: 'toolbar',
            description: '打开聊天标题栏自定义控件配置面板',
            handler: function() {
                ctx.ui.present.panel();
                return { message: '已打开标题栏配置面板' };
            }
        });

        ctx.ui.onMessage(async function(method, payload) {
            if (method === 'getConfig') {
                return { config: loadConfig(), granted: state.granted };
            }
            if (method === 'saveConfig') {
                var saved = saveConfig(payload || {});
                applyToolbar();
                return { ok: true, config: saved };
            }
            if (method === 'resetDefault') {
                var reset = saveConfig(DEFAULT_CONFIG);
                applyToolbar();
                return { ok: true, config: reset };
            }
            if (method === 'runItem') {
                await executeItem(payload);
                return { ok: true };
            }
            if (method === 'checkSymbol') {
                var name = String((payload && payload.symbol) || '').trim();
                if (!name) return { valid: false };
                if (!state.granted) return { valid: null };
                try {
                    var img = await ctx.native.invoke({
                        class: 'UIImage',
                        selector: 'systemImageNamed:',
                        args: [name]
                    });
                    return { valid: Boolean(img && img.handle) };
                } catch (e) {
                    return { valid: false };
                }
            }
            if (method === 'listMoreMenu') {
                if (!(await ensureGrant())) return { items: [] };
                var chat = await findController('ChatController');
                var h = await findNativeMoreHandle(chat);
                if (!h) return { items: [] };
                return await ctx.native.menuItems(h);
            }
            return { error: 'Unknown method: ' + method };
        });

        // Works immediately even on builds before the native onEvent fix:
        // PluginGlobalUIEngine posts a Darwin notification after handleViewDidAppear
        // and didBecomeActive, which delivers `ctx.ui.screens.onChange`.
        try {
            ctx.ui.screens.onChange(function(snap) {
                if (!snap) return;
                var top = String(snap.topScreen || '');
                var visible = Array.isArray(snap.visibleScreens) ? snap.visibleScreens : [];
                if (top === 'ChatController' || visible.indexOf('ChatController') !== -1) {
                    scheduleBarStyleSync(30);
                }
            });
        } catch (e) {}

        applyToolbar();
        initNativeHook().catch(function(err) {
            ctx.log.warn('chat-toolbar init: ' + String(err));
        });
    },
    deactivate: function() {
        if (state.styleTimer) {
            clearTimeout(state.styleTimer);
            state.styleTimer = null;
        }
        clearSettleTimers();
        if (ctx) {
            if (state.hookID) {
                try { ctx.native.unhook(state.hookID); } catch (e) {}
                state.hookID = null;
            }
            if (state.navItemsHookID) {
                try { ctx.native.unhook(state.navItemsHookID); } catch (e) {}
                state.navItemsHookID = null;
            }
            if (state.slotSubID) {
                try { ctx.native.unsubscribe(state.slotSubID); } catch (e) {}
                state.slotSubID = null;
            }
            if (state.activeSubID) {
                try { ctx.native.unsubscribe(state.activeSubID); } catch (e) {}
                state.activeSubID = null;
            }
            var oldIDs = state.registeredNavIDs.slice();
            state.registeredNavIDs = [];
            for (var i = 0; i < oldIDs.length; i++) {
                try { ctx.ui.navbar.removeItem(oldIDs[i]); } catch (e) {}
            }
            if (state.granted) {
                findController('ChatController').then(function(chat) {
                    return findNativeMoreHandle(chat);
                }).then(function(moreHandle) {
                    if (moreHandle) {
                        return ctx.native.invoke({ handle: moreHandle, selector: 'setHidden:', args: [false] });
                    }
                }).catch(function() {});
            }
            dismissOverflowMenu().catch(function() {});
        }
    }
};

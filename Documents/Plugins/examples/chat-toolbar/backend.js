// Chat Toolbar — customizable chat title-bar controls powered by universal ctx.native.
// Supports:
//  - Settings root & all 18 Settings sub-pages (pushed directly via NSInvocation)
//  - Chat "More (…)" menu actions (resolved dynamically via ctx.native.menuItems)
//  - Chat quick actions (model sheet, sidebar toggle, preset prompt, toolbar config)
//  - Arbitrary ObjC controller/selector invocation & URL opening

var STORAGE_KEY = 'chatToolbar.config.v1';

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

var DEFAULT_CONFIG = {
    maxVisible: 3,
    hideNativeMore: false,
    items: [
        { id: 'settings', title: '设置', symbol: 'gearshape', kind: 'settings', target: 'root' },
        { id: 'terminal', title: '终端', symbol: 'terminal', kind: 'moreMenu', target: 'terminal' }
    ]
};

var state = {
    granted: false,
    hookID: null,
    nativeMoreHandle: null,
    injectedHandles: [],
    subscriptionIDs: [],
    overflowBackdropHandle: null,
    overflowSubIDs: [],
    applying: false,
    reapplyQueued: false
};

function clone(obj) {
    return JSON.parse(JSON.stringify(obj));
}

function loadConfig() {
    try {
        var raw = ctx.storage.get(STORAGE_KEY);
        if (!raw || typeof raw !== 'object') return clone(DEFAULT_CONFIG);
        var maxVisible = Number(raw.maxVisible);
        if (!isFinite(maxVisible) || maxVisible < 0) maxVisible = 3;
        if (maxVisible > 6) maxVisible = 6;
        var items = Array.isArray(raw.items) ? raw.items.filter(function(it) {
            return it && typeof it === 'object' && it.kind;
        }) : clone(DEFAULT_CONFIG.items);
        return {
            maxVisible: Math.floor(maxVisible),
            hideNativeMore: Boolean(raw.hideNativeMore),
            items: items
        };
    } catch (e) {
        return clone(DEFAULT_CONFIG);
    }
}

function saveConfig(cfg) {
    var clean = {
        maxVisible: Math.max(0, Math.min(6, Math.floor(Number(cfg.maxVisible || 0)))),
        hideNativeMore: Boolean(cfg.hideNativeMore),
        items: Array.isArray(cfg.items) ? cfg.items.map(function(it, idx) {
            return {
                id: String(it.id || ('item-' + idx + '-' + Date.now())),
                title: String(it.title || '快捷入口'),
                symbol: String(it.symbol || 'sparkles'),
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

async function cleanupInjectedBarItems() {
    await dismissOverflowMenu();
    var subs = state.subscriptionIDs.slice();
    state.subscriptionIDs = [];
    for (var i = 0; i < subs.length; i++) {
        try { await ctx.native.unsubscribe(subs[i]); } catch (e) {}
    }
    var handles = state.injectedHandles.slice();
    state.injectedHandles = [];
    for (var j = 0; j < handles.length; j++) {
        try { await ctx.native.release(handles[j]); } catch (e) {}
    }
}

async function makeBarButton(symbolName, title, onTap) {
    var btn = await ctx.native.create({ class: 'UIButton' });
    state.injectedHandles.push(btn.handle);

    var img = await ctx.native.invoke({
        class: 'UIImage',
        selector: 'systemImageNamed:',
        args: [symbolName || 'sparkles']
    });
    if (img && img.handle) {
        await ctx.native.invoke({
            handle: btn.handle,
            selector: 'setImage:forState:',
            args: [{ $handle: img.handle }, 0]
        });
    }
    await ctx.native.set(btn.handle, 'accessibilityLabel', title || symbolName || 'Action');
    await ctx.native.set(btn.handle, 'tintColor', 'label', 'color');
    await ctx.native.set(btn.handle, 'frame', { x: 0, y: 0, w: 32, h: 32 }, 'rect');

    var subID = await ctx.native.subscribe({ handle: btn.handle, event: 'tap' }, function() {
        onTap().catch(function(err) {
            ctx.log.error('chat-toolbar action failed: ' + (err && err.message ? err.message : String(err)));
            ctx.ui.present.toast('标题栏动作失败', err && err.message ? String(err.message) : String(err));
        });
    });
    state.subscriptionIDs.push(subID);

    var allocItem = await ctx.native.invoke({ class: 'UIBarButtonItem', selector: 'alloc' });
    var barItem = await ctx.native.invoke({
        handle: allocItem.handle,
        selector: 'initWithCustomView:',
        args: [{ $handle: btn.handle }]
    });
    state.injectedHandles.push(barItem.handle);
    return barItem.handle;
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
    await ctx.native.set(card.handle, 'layer.shadowOffset', { x: 0, y: 6 }, 'size');
    await ctx.native.add(backdrop.handle, card.handle);

    for (var i = 0; i < overflowItems.length; i++) {
        (function(item, index) {
            var y = 6 + index * rowHeight;
            ctx.native.create({ class: 'UIButton', interactive: true }).then(async function(rowBtn) {
                await ctx.native.set(rowBtn.handle, 'frame', { x: 8, y: y, w: cardWidth - 16, h: rowHeight }, 'rect');
                await ctx.native.invoke({
                    handle: rowBtn.handle,
                    selector: 'setTitle:forState:',
                    args: ['  ' + (item.title || item.target || '入口'), 0]
                });
                await ctx.native.invoke({
                    handle: rowBtn.handle,
                    selector: 'setTitleColor:forState:',
                    args: ['label', 0],
                    argHints: ['color', null]
                });
                await ctx.native.set(rowBtn.handle, 'contentHorizontalAlignment', 1);
                var img = await ctx.native.invoke({
                    class: 'UIImage',
                    selector: 'systemImageNamed:',
                    args: [item.symbol || 'sparkles']
                });
                if (img && img.handle) {
                    await ctx.native.invoke({
                        handle: rowBtn.handle,
                        selector: 'setImage:forState:',
                        args: [{ $handle: img.handle }, 0]
                    });
                }
                await ctx.native.set(rowBtn.handle, 'tintColor', 'label', 'color');
                await ctx.native.add(card.handle, rowBtn.handle);
                var sub = await ctx.native.subscribe({ handle: rowBtn.handle, event: 'tap' }, function() {
                    dismissOverflowMenu().then(function() {
                        return executeItem(item);
                    }).catch(function(err) {
                        ctx.log.error('overflow action error: ' + String(err));
                    });
                });
                state.overflowSubIDs.push(sub);
            });
        })(overflowItems[i], i);
    }
}

async function applyToolbar() {
    if (!state.granted) return;
    if (state.applying) {
        state.reapplyQueued = true;
        return;
    }
    state.applying = true;
    try {
        var chat = await findController('ChatController');
        if (!chat || !chat.navigationItemHandle) return;
        var navItemHandle = chat.navigationItemHandle;

        // Capture native `…` button handle once before we modify rightBarButtonItems.
        if (!state.nativeMoreHandle) {
            var currentRight = await ctx.native.invoke({
                handle: navItemHandle,
                selector: 'rightBarButtonItems'
            });
            if (currentRight && Array.isArray(currentRight.handles) && currentRight.handles.length > 0) {
                state.nativeMoreHandle = currentRight.handles[0];
            } else {
                var single = await ctx.native.invoke({
                    handle: navItemHandle,
                    selector: 'rightBarButtonItem'
                });
                if (single && single.handle) {
                    state.nativeMoreHandle = single.handle;
                }
            }
        }

        await cleanupInjectedBarItems();

        var cfg = loadConfig();
        var visible = cfg.items.slice(0, cfg.maxVisible);
        var overflow = cfg.items.slice(cfg.maxVisible);

        var barHandles = [];
        if (!cfg.hideNativeMore && state.nativeMoreHandle) {
            barHandles.push({ $handle: state.nativeMoreHandle });
        }

        if (overflow.length > 0) {
            var overflowBtn = await makeBarButton('ellipsis.circle', '更多快捷入口', function() {
                return showOverflowMenu(overflow);
            });
            barHandles.push({ $handle: overflowBtn });
        }

        // UIKit places rightBarButtonItems[0] at the far right, so iterate in reverse
        // to keep visual left-to-right order matching the user's configured list.
        for (var k = visible.length - 1; k >= 0; k--) {
            var item = visible[k];
            var h = await makeBarButton(item.symbol, item.title, (function(targetItem) {
                return function() { return executeItem(targetItem); };
            })(item));
            barHandles.push({ $handle: h });
        }

        await ctx.native.invoke({
            handle: navItemHandle,
            selector: 'setRightBarButtonItems:animated:',
            args: [barHandles, false]
        });
    } catch (err) {
        ctx.log.error('chat-toolbar apply failed: ' + (err && err.message ? err.message : String(err)));
    } finally {
        state.applying = false;
        if (state.reapplyQueued) {
            state.reapplyQueued = false;
            setTimeout(function() { applyToolbar(); }, 80);
        }
    }
}

async function executeItem(item) {
    if (!item || !item.kind) return;

    if (item.kind === 'settings') {
        var clsName = SETTINGS_CLASS_MAP[item.target] || item.className || 'SettingsViewController';
        var chat = await findController('ChatController');
        if (!chat || !chat.navigationControllerHandle) {
            throw new Error('未找到聊天导航控制器');
        }
        var vc = await ctx.native.create({ class: clsName });
        await ctx.native.invoke({
            handle: chat.navigationControllerHandle,
            selector: 'pushViewController:animated:',
            args: [{ $handle: vc.handle }, true]
        });
        return;
    }

    if (item.kind === 'moreMenu') {
        if (!state.nativeMoreHandle) {
            await applyToolbar();
        }
        if (!state.nativeMoreHandle) {
            throw new Error('未找到原生更多菜单按钮');
        }
        var menuRes = await ctx.native.menuItems(state.nativeMoreHandle);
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
        if (item.target === 'openToolbarConfig') {
            ctx.ui.present.panel();
            return;
        }
        if (item.target === 'sendPrompt') {
            var prompt = String(item.prompt || '').trim();
            if (!prompt) throw new Error('未填写 Prompt 内容');
            ctx.service.triggerAgent({ prompt: prompt });
            return;
        }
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
            await ctx.native.invoke({
                handle: hostChat.navigationControllerHandle,
                selector: 'pushViewController:animated:',
                args: [{ $handle: page.handle }, true]
            });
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

async function initNative() {
    state.granted = await ctx.native.requestGrant();
    if (!state.granted) {
        ctx.log.warn('chat-toolbar: native capability not granted');
        return;
    }
    try {
        state.hookID = await ctx.native.hook(
            { class: 'ChatController', selector: 'viewDidAppear:', mode: 'after', signature: 'vB' },
            function() {
                setTimeout(function() { applyToolbar(); }, 50);
            }
        );
    } catch (err) {
        ctx.log.warn('chat-toolbar hook fallback: ' + String(err));
    }
    await applyToolbar();
}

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
        if (!state.granted) {
            await initNative();
        } else {
            await applyToolbar();
        }
        return { ok: true, config: saved };
    }
    if (method === 'resetDefault') {
        var reset = saveConfig(DEFAULT_CONFIG);
        await applyToolbar();
        return { ok: true, config: reset };
    }
    if (method === 'runItem') {
        await executeItem(payload);
        return { ok: true };
    }
    if (method === 'listMoreMenu') {
        if (!state.nativeMoreHandle) await applyToolbar();
        if (!state.nativeMoreHandle) return { items: [] };
        return await ctx.native.menuItems(state.nativeMoreHandle);
    }
    return { error: 'Unknown method: ' + method };
});

initNative().catch(function(err) {
    ctx.log.error('chat-toolbar init failed: ' + (err && err.message ? err.message : String(err)));
});

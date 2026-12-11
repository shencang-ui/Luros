// SPDX-License-Identifier: MIT
#import "LPSession.h"
#import "LurosControlDirectory.h"
#import <crt_externs.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <notify.h>
#import <poll.h>
#import <spawn.h>
#import <stddef.h>
#import <string.h>
#import <sys/file.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <unistd.h>

static NSString *const LPAppPrefsDomain = @"com.fluoxetine.luros";
static NSString *const LPAvatarKey = @"petHUD.avatarID";
static NSString *const LPAppearanceNotification = @"com.fluoxetine.luros/pet-appearance-changed";

LPSettings LPDefaultSettings(void) {
    return (LPSettings){
        .size = 80,
        .x = 0.82,
        .y = 0.68,
        .fps = 9,
        .action = 0,
        .edge = 0,
        .bubbleMode = LPBubbleSmartTap,
        .idleOpacity = 1.0,
        .edgeDocking = 1.0,
        .lockPosition = 0.0,
        .tapAction = LPTapToggleBubble,
        .suppressed = 0.0
    };
}

static double ClampValue(double n, double low, double high, double fallback) {
    return isfinite(n) ? fmin(high, fmax(low, n)) : fallback;
}

LPSettings LPSanitizeSettings(LPSettings s) {
    LPSettings d = LPDefaultSettings();
    return (LPSettings){
        .size = round(ClampValue(s.size, 32, 144, d.size)),
        .x = ClampValue(s.x, 0, 1, d.x),
        .y = ClampValue(s.y, 0, 1, d.y),
        .fps = round(ClampValue(s.fps, 4, 16, d.fps)),
        .action = round(ClampValue(s.action, LPMoodIdle, LPMoodCount - 1, d.action)),
        .edge = round(ClampValue(s.edge, 0, 2, d.edge)),
        .bubbleMode = round(ClampValue(s.bubbleMode, LPBubbleSmartTap, LPBubbleAlwaysWorking, d.bubbleMode)),
        .idleOpacity = round(ClampValue(s.idleOpacity, 0.3, 1.0, d.idleOpacity) * 20.0) / 20.0,
        .edgeDocking = ClampValue(s.edgeDocking, 0, 1, d.edgeDocking) >= 0.5 ? 1.0 : 0.0,
        .lockPosition = ClampValue(s.lockPosition, 0, 1, d.lockPosition) >= 0.5 ? 1.0 : 0.0,
        .tapAction = round(ClampValue(s.tapAction, LPTapToggleBubble, LPTapToggleDock, d.tapAction)),
        .suppressed = ClampValue(s.suppressed, 0, 1, d.suppressed) >= 0.5 ? 1.0 : 0.0
    };
}

LPFieldMask LPChangedFields(LPSettings old, LPSettings updated) {
    LPFieldMask fields = 0;
    if (old.size != updated.size) fields |= LPFieldSize;
    if (old.x != updated.x) fields |= LPFieldHorizontal;
    if (old.y != updated.y) fields |= LPFieldVertical;
    if (old.fps != updated.fps) fields |= LPFieldRate;
    if (old.action != updated.action) fields |= LPFieldAction;
    if (old.edge != updated.edge) fields |= LPFieldEdge;
    if (old.bubbleMode != updated.bubbleMode) fields |= LPFieldBubbleMode;
    if (old.idleOpacity != updated.idleOpacity) fields |= LPFieldIdleOpacity;
    if (old.edgeDocking != updated.edgeDocking) fields |= LPFieldEdgeDocking;
    if (old.lockPosition != updated.lockPosition) fields |= LPFieldLockPosition;
    if (old.tapAction != updated.tapAction) fields |= LPFieldTapAction;
    if (old.suppressed != updated.suppressed) fields |= LPFieldSuppressed;
    return fields;
}

LPSettings LPMergeFields(LPSettings base, LPSettings updated, LPFieldMask fields) {
    if (fields & LPFieldSize) base.size = updated.size;
    if (fields & LPFieldHorizontal) base.x = updated.x;
    if (fields & LPFieldVertical) base.y = updated.y;
    if (fields & LPFieldRate) base.fps = updated.fps;
    if (fields & LPFieldAction) base.action = updated.action;
    if (fields & LPFieldEdge) base.edge = updated.edge;
    if (fields & LPFieldBubbleMode) base.bubbleMode = updated.bubbleMode;
    if (fields & LPFieldIdleOpacity) base.idleOpacity = updated.idleOpacity;
    if (fields & LPFieldEdgeDocking) base.edgeDocking = updated.edgeDocking;
    if (fields & LPFieldLockPosition) base.lockPosition = updated.lockPosition;
    if (fields & LPFieldTapAction) base.tapAction = updated.tapAction;
    if (fields & LPFieldSuppressed) base.suppressed = updated.suppressed;
    return LPSanitizeSettings(base);
}

static double PrefNumber(NSDictionary *dict, NSString *key, double fallback) {
    id val = dict[key];
    return [val isKindOfClass:NSNumber.class] ? [val doubleValue] : fallback;
}

LPSettings LPLoadSettings(void) {
    CFStringRef domain = (__bridge CFStringRef)LPAppPrefsDomain;
    CFPreferencesAppSynchronize(domain);
    CFDictionaryRef values = CFPreferencesCopyMultiple(NULL, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    NSDictionary *p = CFBridgingRelease(values);
    LPSettings d = LPDefaultSettings();
    return LPSanitizeSettings((LPSettings){
        .size = PrefNumber(p, @"petHUD.size", d.size),
        .x = PrefNumber(p, @"petHUD.x", d.x),
        .y = PrefNumber(p, @"petHUD.y", d.y),
        .fps = PrefNumber(p, @"petHUD.fps", d.fps),
        .action = PrefNumber(p, @"petHUD.action", d.action),
        .edge = PrefNumber(p, @"petHUD.edge", d.edge),
        .bubbleMode = PrefNumber(p, @"petHUD.bubbleMode", d.bubbleMode),
        .idleOpacity = PrefNumber(p, @"petHUD.idleOpacity", d.idleOpacity),
        .edgeDocking = PrefNumber(p, @"petHUD.edgeDocking", d.edgeDocking),
        .lockPosition = PrefNumber(p, @"petHUD.lockPosition", d.lockPosition),
        .tapAction = PrefNumber(p, @"petHUD.tapAction", d.tapAction),
        .suppressed = 0.0
    });
}

void LPSaveFields(LPSettings s, LPFieldMask fields) {
    NSMutableDictionary *changes = [NSMutableDictionary dictionaryWithCapacity:11];
    if (fields & LPFieldSize) changes[@"petHUD.size"] = @(s.size);
    if (fields & LPFieldHorizontal) changes[@"petHUD.x"] = @(s.x);
    if (fields & LPFieldVertical) changes[@"petHUD.y"] = @(s.y);
    if (fields & LPFieldRate) changes[@"petHUD.fps"] = @(s.fps);
    if (fields & LPFieldAction) changes[@"petHUD.action"] = @(s.action);
    if (fields & LPFieldEdge) changes[@"petHUD.edge"] = @(s.edge);
    if (fields & LPFieldBubbleMode) changes[@"petHUD.bubbleMode"] = @(s.bubbleMode);
    if (fields & LPFieldIdleOpacity) changes[@"petHUD.idleOpacity"] = @(s.idleOpacity);
    if (fields & LPFieldEdgeDocking) changes[@"petHUD.edgeDocking"] = @(s.edgeDocking);
    if (fields & LPFieldLockPosition) changes[@"petHUD.lockPosition"] = @(s.lockPosition);
    if (fields & LPFieldTapAction) changes[@"petHUD.tapAction"] = @(s.tapAction);
    if (!changes.count) return;
    CFStringRef domain = (__bridge CFStringRef)LPAppPrefsDomain;
    CFPreferencesSetMultiple((__bridge CFDictionaryRef)changes, NULL, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    CFPreferencesAppSynchronize(domain);
}

void LPSaveSettings(LPSettings settings) {
    LPSaveFields(LPSanitizeSettings(settings), LPFieldAll);
}

NSString *LPLoadAvatarID(void) {
    CFStringRef domain = (__bridge CFStringRef)LPAppPrefsDomain;
    CFPreferencesAppSynchronize(domain);
    id stored = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)LPAvatarKey, domain));
    if ([stored isKindOfClass:NSString.class] && [(NSString *)stored length]) {
        return stored;
    }
    return @"builtin.cat";
}

void LPSaveAvatarID(NSString *avatarID) {
    NSString *value = avatarID.length ? avatarID : @"builtin.cat";
    CFStringRef domain = (__bridge CFStringRef)LPAppPrefsDomain;
    CFPreferencesSetAppValue((__bridge CFStringRef)LPAvatarKey, (__bridge CFStringRef)value, domain);
    if (CFPreferencesAppSynchronize(domain)) {
        notify_post(LPAppearanceNotification.UTF8String);
    }
}

// Matches libroothide's `is_jbroot_name` and `Shared/RoothideRoot.swift`:
// `.jbroot-` followed by 16 hex digits whose low byte is the XOR of the upper 7.
static BOOL LPIsRoothideRootName(NSString *name) {
    if (![name hasPrefix:@".jbroot-"]) return NO;
    const char *utf8 = name.UTF8String;
    if (!utf8 || strlen(utf8) != 24) return NO;
    const char *hex = utf8 + 8;
    uint64_t value = 0;
    for (int i = 0; i < 16; i++) {
        char c = hex[i];
        uint64_t nibble = 0;
        if (c >= '0' && c <= '9') nibble = (uint64_t)(c - '0');
        else if (c >= 'a' && c <= 'f') nibble = (uint64_t)(c - 'a' + 10);
        else if (c >= 'A' && c <= 'F') nibble = (uint64_t)(c - 'A' + 10);
        else return NO;
        value = (value << 4) | nibble;
    }
    uint8_t check = 0;
    for (int byte = 1; byte <= 7; byte++) {
        check ^= (uint8_t)((value >> (byte * 8)) & 0xFF);
    }
    return check == (uint8_t)(value & 0xFF);
}

static NSString *LPRoothideMobileHomeFromPath(NSString *path) {
    if (!path.length) return nil;
    NSArray<NSString *> *parts = [path pathComponents];
    NSMutableArray<NSString *> *prefix = [NSMutableArray array];
    BOOL found = NO;
    for (NSString *part in parts) {
        if ([part isEqualToString:@"/"] || !part.length) continue;
        [prefix addObject:part];
        if (LPIsRoothideRootName(part)) {
            found = YES;
            break;
        }
    }
    if (!found) return nil;
    return [@"/" stringByAppendingString:[[prefix arrayByAddingObjectsFromArray:@[@"var", @"mobile"]]
                                         componentsJoinedByString:@"/"]];
}

static NSString *LPMobileHome(void) {
    NSString *home = LPRoothideMobileHomeFromPath(NSBundle.mainBundle.bundlePath);
    if (!home) {
        home = LPRoothideMobileHomeFromPath(NSBundle.mainBundle.executablePath);
    }
    if (!home) {
        home = LPRoothideMobileHomeFromPath(NSProcessInfo.processInfo.environment[@"HOME"]);
    }
    if (!home) {
        home = @"/var/mobile";
    }
    // Strip leading `/private` so roothide paths stay 8 bytes shorter for `sun_path`.
    if ([home hasPrefix:@"/private/var/"] || [home isEqualToString:@"/private/var"]) {
        home = [home substringFromIndex:8];
    }
    return home;
}

static NSString *ControlDirectory(void) {
    return [NSString stringWithFormat:@"%@/%s.%u",
                                      LPMobileHome(),
                                      LUROS_CONTROL_DIRECTORY_TOKEN,
                                      (unsigned)geteuid()];
}

static int SecureDirectory(BOOL create) {
    NSString *directory = ControlDirectory();
    const char *path = directory.fileSystemRepresentation;
    if (create && mkdir(path, 0700) && errno != EEXIST) return -1;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) || info.st_uid != geteuid() || (info.st_mode & 0077)) {
        close(fd);
        errno = EACCES;
        return -1;
    }
    return fd;
}

static BOOL BuildAddress(struct sockaddr_un *address) {
    memset(address, 0, sizeof(*address));
    address->sun_family = AF_UNIX;
    address->sun_len = sizeof(*address);
    NSString *path = [ControlDirectory() stringByAppendingPathComponent:@LUROS_CONTROL_PET_HUD_SOCKET];
    const char *fsPath = path.fileSystemRepresentation;
    if (!fsPath || strlen(fsPath) >= sizeof(address->sun_path)) {
        errno = ENAMETOOLONG;
        return NO;
    }
    strlcpy(address->sun_path, fsPath, sizeof(address->sun_path));
    return YES;
}

static const uint32_t wireVersion = 0x4C504831; // LPH1
struct LPMessage { uint32_t version, operation, fields, reserved; LPSettings settings; };
struct LPReply { uint32_t version, ok; LPReport report; };
static const uint32_t replyOK = 1;

static BOOL ValidMessage(const struct LPMessage *msg) {
    if (msg->version != wireVersion) return NO;
    switch (msg->operation) {
        case LPOpApply: return msg->fields != 0 && !(msg->fields & ~LPFieldAll);
        case LPOpQuery:
        case LPOpStop:
        case LPOpReloadAppearance:
            return msg->fields == 0;
        default:
            return NO;
    }
}

static BOOL SameUser(int fd) {
    uid_t uid; gid_t gid;
    if (getpeereid(fd, &uid, &gid) < 0) return NO;
    if (uid == geteuid()) return YES;
    errno = EACCES;
    return NO;
}

static void BoundIO(int fd) {
    const int one = 1;
    struct timeval timeout = {0, 400000};
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
}

static BOOL Transfer(int fd, void *bytes, size_t count, BOOL writing) {
    uint8_t *p = bytes;
    while (count) {
        ssize_t n = writing ? send(fd, p, count, 0) : recv(fd, p, count, 0);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { if (n == 0) errno = EPIPE; return NO; }
        p += n; count -= (size_t)n;
    }
    return YES;
}

static BOOL ConnectSocket(int fd) {
    struct sockaddr_un address;
    if (!BuildAddress(&address)) return NO;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) return NO;
    if (connect(fd, (const struct sockaddr *)&address, sizeof(address)) < 0) {
        if (errno != EINPROGRESS) return NO;
        struct pollfd waiter = {fd, POLLOUT, 0};
        int rc;
        do { rc = poll(&waiter, 1, 400); } while (rc < 0 && errno == EINTR);
        if (rc <= 0) { if (rc == 0) errno = ETIMEDOUT; return NO; }
        int error = 0; socklen_t len = sizeof(error);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) < 0) return NO;
        if (error) { errno = error; return NO; }
    }
    return fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0;
}

static BOOL SendOperation(LPOperation op, LPSettings settings, LPFieldMask fields, LPReport *result) {
    int directory = SecureDirectory(NO);
    if (directory < 0) return NO;
    close(directory);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    BoundIO(fd);
    struct LPMessage msg = {.version = wireVersion, .operation = op, .fields = fields, .reserved = 0, .settings = settings};
    struct LPReply reply = {0};
    BOOL ok = ConnectSocket(fd) && SameUser(fd) && Transfer(fd, &msg, sizeof(msg), YES)
              && Transfer(fd, &reply, sizeof(reply), NO);
    int error = errno;
    close(fd);
    if (!ok) { errno = error; return NO; }
    if (reply.version != wireVersion || !(reply.ok & replyOK) || reply.report.pid <= 0) {
        errno = EPROTO;
        return NO;
    }
    if (result) *result = reply.report;
    return YES;
}

BOOL LPSendQuery(LPReport *outReport) {
    return SendOperation(LPOpQuery, LPDefaultSettings(), 0, outReport);
}

BOOL LPSendApply(LPSettings settings, uint32_t fieldsMask, LPReport *outReport) {
    return SendOperation(LPOpApply, settings, (LPFieldMask)fieldsMask, outReport);
}

BOOL LPSendStop(void) {
    return SendOperation(LPOpStop, LPDefaultSettings(), 0, NULL);
}

BOOL LPSendReloadAppearance(void) {
    return SendOperation(LPOpReloadAppearance, LPDefaultSettings(), 0, NULL);
}

int LPSpawnHUDProcess(BOOL interactive, pid_t *outPID) {
    NSString *path = NSBundle.mainBundle.executablePath;
    if (!path.length) return ENOENT;
    posix_spawnattr_t attr;
    int error = posix_spawnattr_init(&attr);
    if (error) return error;
    posix_spawn_file_actions_t actions;
    error = posix_spawn_file_actions_init(&actions);
    if (!error) {
#ifdef POSIX_SPAWN_SETSID
        error = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);
#else
        error = posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT);
        if (!error) error = posix_spawnattr_setpgroup(&attr, 0);
#endif
        for (int fd = 0; !error && fd <= 2; fd++) {
            error = posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd ? O_WRONLY : O_RDONLY, 0);
        }
        if (!error) {
            char *args[] = {(char *)path.fileSystemRepresentation,
                            (char *)(interactive ? "--pet-hud-touch" : "--pet-hud"), NULL};
            pid_t child = -1;
            error = posix_spawn(&child, args[0], &actions, &attr, args, *_NSGetEnviron());
            if (!error && outPID) *outPID = child;
        }
        posix_spawn_file_actions_destroy(&actions);
    }
    posix_spawnattr_destroy(&attr);
    return error;
}

void LPOpenDeepLink(NSString *urlString) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    SEL defSel = NSSelectorFromString(@"defaultWorkspace");
    SEL openSel = NSSelectorFromString(@"openSensitiveURL:withOptions:");
    if ([wsClass respondsToSelector:defSel]) {
        id ws = ((id (*)(id, SEL))[wsClass methodForSelector:defSel])(wsClass, defSel);
        if (ws && [ws respondsToSelector:openSel]) {
            BOOL ok = ((BOOL (*)(id, SEL, id, id))[ws methodForSelector:openSel])(ws, openSel, url, nil);
            if (ok) return;
        }
        SEL openNormal = NSSelectorFromString(@"openURL:withOptions:");
        if (ws && [ws respondsToSelector:openNormal]) {
            ((BOOL (*)(id, SEL, id, id))[ws methodForSelector:openNormal])(ws, openNormal, url, nil);
            return;
        }
    }
}

static BOOL Fail(NSError **error) {
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
    return NO;
}

@implementation LPListener {
    int _directory, _lock, _fd;
    BOOL _ownsSocket;
    dispatch_source_t _source;
}

- (instancetype)initWithError:(NSError **)error {
    if (!(self = [super init])) return nil;
    _lock = _fd = -1;
    _directory = SecureDirectory(YES);
    if (_directory < 0) { Fail(error); return nil; }
    _lock = openat(_directory, LUROS_CONTROL_PET_HUD_LOCK, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (_lock < 0 || flock(_lock, LOCK_EX | LOCK_NB) != 0) { Fail(error); return nil; }
    return self;
}

- (BOOL)listenWithHandler:(LPRequestHandler)handler error:(NSError **)error {
    struct stat info;
    if (fstatat(_directory, LUROS_CONTROL_PET_HUD_SOCKET, &info, AT_SYMLINK_NOFOLLOW) == 0) {
        if (!S_ISSOCK(info.st_mode) || info.st_uid != geteuid()) { errno = EACCES; return Fail(error); }
        if (unlinkat(_directory, LUROS_CONTROL_PET_HUD_SOCKET, 0) < 0) return Fail(error);
    } else if (errno != ENOENT) return Fail(error);

    _fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (_fd < 0) return Fail(error);
    struct sockaddr_un addr;
    if (!BuildAddress(&addr)) return Fail(error);
    if (bind(_fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) return Fail(error);
    _ownsSocket = YES;
    if (listen(_fd, 8) < 0 || fcntl(_fd, F_SETFL, O_NONBLOCK) < 0) return Fail(error);

    dispatch_queue_t queue = dispatch_queue_create("com.fluoxetine.luros.pethud.listener", DISPATCH_QUEUE_SERIAL);
    int server = _fd;
    _source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, server, 0, queue);
    dispatch_source_set_event_handler(_source, ^{
        @autoreleasepool {
            int client = accept(server, NULL, NULL);
            if (client < 0) return;
            fcntl(client, F_SETFL, 0);
            BoundIO(client);
            struct LPMessage msg = {0};
            __block struct LPReply reply = {.version = wireVersion};
            if (SameUser(client) && Transfer(client, &msg, sizeof(msg), NO) && ValidMessage(&msg)) {
                dispatch_sync(dispatch_get_main_queue(), ^{
                    if (handler((LPOperation)msg.operation, msg.settings, (LPFieldMask)msg.fields, &reply.report)) {
                        reply.ok |= replyOK;
                    }
                });
            }
            Transfer(client, &reply, sizeof(reply), YES);
            close(client);
            if (msg.operation == LPOpStop && (reply.ok & replyOK)) {
                dispatch_async(dispatch_get_main_queue(), ^{ CFRunLoopStop(CFRunLoopGetMain()); });
            }
        }
    });
    dispatch_source_set_cancel_handler(_source, ^{ close(server); });
    dispatch_resume(_source);
    return YES;
}

- (void)dealloc {
    if (_source) dispatch_source_cancel(_source);
    else if (_fd >= 0) close(_fd);
    if (_ownsSocket) unlinkat(_directory, LUROS_CONTROL_PET_HUD_SOCKET, 0);
    if (_lock >= 0) close(_lock);
    if (_directory >= 0) close(_directory);
}
@end

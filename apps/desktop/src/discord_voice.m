#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Security/Security.h>

typedef BOOL (^ElementMatch)(AXUIElementRef element);

static id attribute(AXUIElementRef element, CFStringRef name) {
    if (!element) return nil;
    CFTypeRef value = NULL;
    if (AXUIElementCopyAttributeValue(element, name, &value) != kAXErrorSuccess) return nil;
    return CFBridgingRelease(value);
}

static BOOL roleIs(AXUIElementRef element, NSString *role) {
    return [attribute(element, kAXRoleAttribute) isEqual:role];
}

static BOOL labelIs(AXUIElementRef element, NSArray<NSString *> *labels) {
    for (id label in @[attribute(element, kAXTitleAttribute) ?: NSNull.null,
                       attribute(element, kAXDescriptionAttribute) ?: NSNull.null,
                       attribute(element, kAXValueAttribute) ?: NSNull.null]) {
        if ([label isKindOfClass:NSString.class] && [labels containsObject:label]) return YES;
    }
    return NO;
}

// Bound AX requests and stop at the first match in Discord's own controls.
static id find(AXUIElementRef root, NSUInteger limit, ElementMatch match) {
    if (!root) return nil;
    NSMutableArray *pending = [NSMutableArray arrayWithObject:(__bridge id)root];
    NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 0.4;
    while (pending.count && limit-- && NSProcessInfo.processInfo.systemUptime < deadline) {
        id item = pending.lastObject;
        [pending removeLastObject];
        if (CFGetTypeID((__bridge CFTypeRef)item) != AXUIElementGetTypeID()) continue;
        AXUIElementRef element = (__bridge AXUIElementRef)item;
        if (match(element)) return item;
        id children = attribute(element, kAXChildrenAttribute);
        if (![children isKindOfClass:NSArray.class]) continue;
        NSUInteger count = MIN([children count], limit);
        while (count > 0) [pending addObject:children[--count]];
    }
    return nil;
}

static NSString *channelPath(AXUIElementRef element) {
    id value = attribute(element, kAXURLAttribute);
    NSURL *url = [value isKindOfClass:NSURL.class] ? value
        : [value isKindOfClass:NSString.class] ? [NSURL URLWithString:value] : nil;
    if (!url || ![url.scheme isEqual:@"https"] || ![url.host isEqual:@"discord.com"] ||
        url.user || url.password || url.port || url.query || url.fragment) return nil;
    NSArray<NSString *> *parts = [url.path componentsSeparatedByString:@"/"];
    if (parts.count != 4 || ![parts[1] isEqual:@"channels"]) return nil;
    NSCharacterSet *nonDigit = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet];
    for (NSString *identifier in @[parts[2], parts[3]]) {
        if (!identifier.length || identifier.length > 20 ||
            [identifier rangeOfCharacterFromSet:nonDigit].location != NSNotFound) return nil;
    }
    return url.path;
}

static BOOL verifiedDiscord(pid_t pid) {
    SecCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kSecGuestAttributePid: @(pid)};
    OSStatus result = SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attributes,
                                                     kSecCSDefaultFlags, &code);
    if (result == errSecSuccess) {
        result = SecRequirementCreateWithString(
            CFSTR("anchor apple generic and identifier \"com.hnc.Discord\" and certificate leaf[subject.OU] = \"53Q6R32WPB\""),
            kSecCSDefaultFlags, &requirement);
    }
    if (result == errSecSuccess) result = SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement);
    if (requirement) CFRelease(requirement);
    if (code) CFRelease(code);
    return result == errSecSuccess;
}

static id discordApp(pid_t *pid) {
    if (!AXIsProcessTrusted()) return nil;
    NSArray<NSRunningApplication *> *apps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@"com.hnc.Discord"];
    if (apps.count != 1) return nil;
    *pid = apps.firstObject.processIdentifier;
    if (*pid <= 0 || !verifiedDiscord(*pid)) return nil;
    AXUIElementRef app = AXUIElementCreateApplication(*pid);
    AXUIElementSetMessagingTimeout(app, 0.15f);
    return CFBridgingRelease(app);
}

static id webArea(id app) {
    id window = attribute((__bridge AXUIElementRef)app, kAXMainWindowAttribute);
    if (!window) {
        id windows = attribute((__bridge AXUIElementRef)app, kAXWindowsAttribute);
        if (![windows isKindOfClass:NSArray.class] || [windows count] != 1) return nil;
        window = [windows firstObject];
    }
    return find((__bridge AXUIElementRef)window, 48, ^BOOL(AXUIElementRef element) {
        return roleIs(element, @"AXWebArea");
    });
}

static id voicePanel(id web) {
    return find((__bridge AXUIElementRef)web, 240, ^BOOL(AXUIElementRef element) {
        return roleIs(element, @"AXGroup") &&
            labelIs(element, @[@"User Status and Settings", @"Kullanıcı Durumu ve Ayarlar"]);
    });
}

static id channelLink(id panel) {
    return find((__bridge AXUIElementRef)panel, 64, ^BOOL(AXUIElementRef element) {
        return roleIs(element, @"AXLink") && channelPath(element) != nil;
    });
}

static id disconnectButton(id panel) {
    return find((__bridge AXUIElementRef)panel, 64, ^BOOL(AXUIElementRef element) {
        return roleIs(element, @"AXButton") && labelIs(element, @[@"Disconnect", @"Bağlantıyı Kes"]);
    });
}

enum VoiceState { VoiceUnknown = 0, VoiceNoRoute = 1, VoiceConnecting = 2, VoiceConnected = 3 };

static enum VoiceState voiceState(id panel) {
    if (!disconnectButton(panel)) return VoiceUnknown;
    id status = find((__bridge AXUIElementRef)panel, 64, ^BOOL(AXUIElementRef element) {
        return roleIs(element, @"AXStaticText") && labelIs(element, @[
            @"No Route", @"Hat Yok", @"RTC Connecting", @"RTC Bağlanıyor",
            @"Connecting", @"Bağlanıyor", @"Voice Connected", @"Ses Bağlantısı Kuruldu"]);
    });
    AXUIElementRef element = (__bridge AXUIElementRef)status;
    if (!element) return VoiceUnknown;
    if (labelIs(element, @[@"No Route", @"Hat Yok"])) return VoiceNoRoute;
    if (labelIs(element, @[@"Voice Connected", @"Ses Bağlantısı Kuruldu"])) return VoiceConnected;
    return VoiceConnecting;
}

static BOOL press(id element) {
    return element && AXUIElementPerformAction((__bridge AXUIElementRef)element,
                                              kAXPressAction) == kAXErrorSuccess;
}

bool drift_voice_permission(void) {
    return AXIsProcessTrusted();
}

void drift_voice_request_permission(void) {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
        (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
    });
}

int drift_voice_observe(char *path, size_t size) {
    @autoreleasepool {
        pid_t pid = 0;
        id panel = voicePanel(webArea(discordApp(&pid)));
        enum VoiceState state = voiceState(panel);
        id link = channelLink(panel);
        NSString *channel = channelPath((__bridge AXUIElementRef)link);
        return state && channel && [channel getCString:path maxLength:size encoding:NSUTF8StringEncoding]
            ? state : VoiceUnknown;
    }
}

bool drift_voice_retry(const char *path) {
    @autoreleasepool {
        NSString *expected = [NSString stringWithUTF8String:path];
        pid_t pid = 0;
        id app = discordApp(&pid);
        id web = webArea(app);
        id panel = voicePanel(web);
        id link = channelLink(panel);
        if (!expected || voiceState(panel) != VoiceNoRoute ||
            ![channelPath((__bridge AXUIElementRef)link) isEqual:expected]) return false;

        // Navigate to the already selected voice channel before disconnecting.
        // If the UI changed, leave Discord to handle its own recovery.
        if (![channelPath((__bridge AXUIElementRef)web) isEqual:expected] && !press(link)) return false;
        for (int attempt = 0; attempt < 8; ++attempt) {
            web = webArea(app);
            if ([channelPath((__bridge AXUIElementRef)web) isEqual:expected]) break;
            [NSThread sleepForTimeInterval:0.15];
        }
        if (![channelPath((__bridge AXUIElementRef)web) isEqual:expected]) return false;
        panel = voicePanel(web);
        link = channelLink(panel);
        if (voiceState(panel) != VoiceNoRoute ||
            ![channelPath((__bridge AXUIElementRef)link) isEqual:expected] ||
            !press(disconnectButton(panel))) return false;

        for (int attempt = 0; attempt < 12; ++attempt) {
            web = webArea(app);
            if (![channelPath((__bridge AXUIElementRef)web) isEqual:expected]) return false;
            panel = voicePanel(web);
            if (!panel) return false;
            id current = channelLink(panel);
            if (current) {
                if (![channelPath((__bridge AXUIElementRef)current) isEqual:expected]) return false;
            } else if (!disconnectButton(panel)) {
                id join = find((__bridge AXUIElementRef)web, 225, ^BOOL(AXUIElementRef element) {
                    return roleIs(element, @"AXButton") && labelIs(element, @[
                        @"Join Voice", @"Join Voice Channel", @"Sesli Uygulamaya Katıl"]);
                });
                if (join) return press(join);
            }
            [NSThread sleepForTimeInterval:0.15];
        }
        return false;
    }
}

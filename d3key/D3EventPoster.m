//
//  D3EventPoster.m
//  d3key
//
//  Created for Diablo Helper Evolution.
//

#import "D3EventPoster.h"
#import "D3EventTapService.h"
#import <AppKit/AppKit.h>
#import <stdatomic.h>
#import "const.h"

static pid_t sMyPid = 0;
static NSString *sMyBundleId = nil;
static _Atomic pid_t sFrontmostPid = 0;
static _Atomic bool sFrontmostIsSelf = false;
static _Atomic uint32_t sMouseInFlightMask = 0;

static dispatch_queue_t eventPostQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.dhelper.eventPostQueue", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static CGEventSourceRef sharedEventSource(void) {
    static CGEventSourceRef source = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    });
    return source;
}

static void updateFrontmostCache(NSRunningApplication *app) {
    if (!app) return;
    pid_t pid = app.processIdentifier;
    bool isSelf = (pid == sMyPid) || (sMyBundleId != nil && [app.bundleIdentifier isEqualToString:sMyBundleId]);
    atomic_store(&sFrontmostPid, pid);
    atomic_store(&sFrontmostIsSelf, isSelf);
}

static CGPoint currentCursorLocation(void) {
    CGEventRef temp = CGEventCreate(NULL);
    if (!temp) return CGPointZero;
    CGPoint loc = CGEventGetLocation(temp);
    CFRelease(temp);
    return loc;
}

@implementation D3EventPoster

+ (void)initialize {
    if (self == [D3EventPoster class]) {
        sMyPid = [NSRunningApplication currentApplication].processIdentifier;
        sMyBundleId = [[NSBundle mainBundle] bundleIdentifier];
        
        // 앱 전환 알림 1회 구독으로 전면 앱 PID 캐싱 (매 틱마다 frontmostApplication IPC 호출 제거)
        updateFrontmostCache([[NSWorkspace sharedWorkspace] frontmostApplication]);
        [[[NSWorkspace sharedWorkspace] notificationCenter] addObserverForName:NSWorkspaceDidActivateApplicationNotification
                                                                        object:nil
                                                                         queue:nil
                                                                    usingBlock:^(NSNotification *note) {
            NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
            updateFrontmostCache(app);
        }];
    }
}

+ (pid_t)frontmostPid {
    return atomic_load(&sFrontmostPid);
}

+ (BOOL)isSelfFrontmost {
    return atomic_load(&sFrontmostIsSelf) ? YES : NO;
}

+ (pid_t)findDiabloPid {
    for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications]) {
        NSString *name = app.localizedName;
        NSString *bundleId = app.bundleIdentifier;
        if (name && [name rangeOfString:@"AutoFill" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            continue;
        }
        if ((name && [name rangeOfString:@"diablo" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
            (bundleId && [bundleId rangeOfString:@"diablo" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
            return app.processIdentifier;
        }
    }
    return 0;
}

static void dispatchCGEvent(CGEventRef event, pid_t targetPid) {
    if (!event) return;
    // 1. HID 전역 탭에 게시 (macOS 전체화면 게임 표준 경로)
    CGEventPost(kCGHIDEventTap, event);
    
    // 2. 타깃 PID가 유효한 경우, 해당 프로세스(Diablo IV.exe 등)의 이벤트 포트에 직접 주입 (듀얼 전달)
    if (targetPid > 0) {
        CGEventPostToPid(targetPid, event);
    }
}

+ (void)postInputKey:(D3InputKey *)inputKey targetPid:(pid_t)targetPid {
    if (!inputKey || [inputKey isEmpty]) {
        return;
    }
    
    // 헬퍼 앱 자체(설정 창 등)가 활성 창일 때는 매크로 키를 전송하지 않아 텍스트 입력창 간섭 방지
    if ([self isSelfFrontmost]) {
        return;
    }
    
    pid_t actualTargetPid = targetPid;
    if (actualTargetPid == 0) {
        actualTargetPid = [self frontmostPid];
    }
    
    switch (inputKey.type) {
        case D3InputTypeKeyboard: {
            CGEventSourceRef source = sharedEventSource();
            CGEventRef keyDown = CGEventCreateKeyboardEvent(source, inputKey.keyCode, true);
            CGEventRef keyUp = CGEventCreateKeyboardEvent(source, inputKey.keyCode, false);
            
            if (keyDown && keyUp) {
                CGEventSetIntegerValueField(keyDown, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
                CGEventSetIntegerValueField(keyUp, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
                
                // 1. KeyDown 즉시 전송 (엔진 큐 블로킹 방지)
                dispatchCGEvent(keyDown, actualTargetPid);
                CFRelease(keyDown);
                
                // 2. DirectX/DirectInput 게임(디아블로4 등)을 위한 25ms 후 비동기 KeyUp 전송
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC), eventPostQueue(), ^{
                    dispatchCGEvent(keyUp, actualTargetPid);
                    CFRelease(keyUp);
                });
            } else {
                if (keyDown) CFRelease(keyDown);
                if (keyUp) CFRelease(keyUp);
            }
            break;
        }
            
        case D3InputTypeMouseButton:
            [self postMouseButtonClick:inputKey.mouseButton targetPid:actualTargetPid];
            break;
            
        case D3InputTypeMouseWheel:
            [self postWheelScroll:inputKey.wheelDirection targetPid:actualTargetPid];
            break;
            
        case D3InputTypeNone:
        default:
            break;
    }
}

+ (void)postKeyDown:(D3InputKey *)inputKey targetPid:(pid_t)targetPid {
    if (!inputKey || [inputKey isEmpty]) return;
    pid_t pid = (targetPid != 0) ? targetPid : [self frontmostPid];
    
    if (inputKey.type == D3InputTypeKeyboard && inputKey.keyCode != 0xFE) {
        CGEventRef keyDown = CGEventCreateKeyboardEvent(sharedEventSource(), inputKey.keyCode, true);
        if (keyDown) {
            CGEventSetIntegerValueField(keyDown, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
            dispatchCGEvent(keyDown, pid);
            CFRelease(keyDown);
        }
    } else if (inputKey.type == D3InputTypeMouseButton) {
        CGPoint loc = currentCursorLocation();
        CGEventType downType = (inputKey.mouseButton == kCGMouseButtonLeft) ? kCGEventLeftMouseDown :
                               ((inputKey.mouseButton == kCGMouseButtonRight) ? kCGEventRightMouseDown : kCGEventOtherMouseDown);
        CGEventRef down = CGEventCreateMouseEvent(sharedEventSource(), downType, loc, inputKey.mouseButton);
        if (down) {
            if (inputKey.mouseButton >= 2) {
                CGEventSetIntegerValueField(down, kCGMouseEventButtonNumber, inputKey.mouseButton);
            }
            CGEventSetIntegerValueField(down, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
            // 마우스 이벤트는 HID 탭만으로 활성 창에 전달 (CGEventPostToPid 이중 주입 시 상태 꼬임/과부하 방지)
            CGEventPost(kCGHIDEventTap, down);
            CFRelease(down);
        }
    }
}

+ (void)postKeyUp:(D3InputKey *)inputKey targetPid:(pid_t)targetPid {
    if (!inputKey || [inputKey isEmpty]) return;
    pid_t pid = (targetPid != 0) ? targetPid : [self frontmostPid];
    
    if (inputKey.type == D3InputTypeKeyboard && inputKey.keyCode != 0xFE) {
        CGEventRef keyUp = CGEventCreateKeyboardEvent(sharedEventSource(), inputKey.keyCode, false);
        if (keyUp) {
            CGEventSetIntegerValueField(keyUp, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
            dispatchCGEvent(keyUp, pid);
            CFRelease(keyUp);
        }
    } else if (inputKey.type == D3InputTypeMouseButton) {
        CGPoint loc = currentCursorLocation();
        CGEventType upType = (inputKey.mouseButton == kCGMouseButtonLeft) ? kCGEventLeftMouseUp :
                             ((inputKey.mouseButton == kCGMouseButtonRight) ? kCGEventRightMouseUp : kCGEventOtherMouseUp);
        CGEventRef up = CGEventCreateMouseEvent(sharedEventSource(), upType, loc, inputKey.mouseButton);
        if (up) {
            if (inputKey.mouseButton >= 2) {
                CGEventSetIntegerValueField(up, kCGMouseEventButtonNumber, inputKey.mouseButton);
            }
            CGEventSetIntegerValueField(up, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
            CGEventPost(kCGHIDEventTap, up);
            CFRelease(up);
        }
    }
}

+ (void)postKeyDown:(D3InputKey *)inputKey {
    [self postKeyDown:inputKey targetPid:0];
}

+ (void)postKeyUp:(D3InputKey *)inputKey {
    [self postKeyUp:inputKey targetPid:0];
}

+ (void)postMouseButtonClick:(CGMouseButton)button {
    [self postMouseButtonClick:button targetPid:0];
}

+ (void)postMouseButtonClick:(CGMouseButton)button targetPid:(pid_t)targetPid {
    (void)targetPid;
    
    // 동일 마우스 버튼 클릭이 이미 진행 중(Down~Up 25ms)이면 중첩 클릭 폭주를 건너뜀
    uint32_t bit = (button < 32) ? (1u << button) : 0u;
    if (bit && (atomic_fetch_or(&sMouseInFlightMask, bit) & bit)) {
        return;
    }
    
    CGPoint mouseLoc = currentCursorLocation();
    
    CGEventType downType;
    CGEventType upType;
    
    if (button == kCGMouseButtonLeft) {
        downType = kCGEventLeftMouseDown;
        upType = kCGEventLeftMouseUp;
    } else if (button == kCGMouseButtonRight) {
        downType = kCGEventRightMouseDown;
        upType = kCGEventRightMouseUp;
    } else {
        downType = kCGEventOtherMouseDown;
        upType = kCGEventOtherMouseUp;
    }
    
    CGEventSourceRef source = sharedEventSource();
    CGEventRef downEvent = CGEventCreateMouseEvent(source, downType, mouseLoc, button);
    CGEventRef upEvent = CGEventCreateMouseEvent(source, upType, mouseLoc, button);
    
    if (!downEvent || !upEvent) {
        if (downEvent) CFRelease(downEvent);
        if (upEvent) CFRelease(upEvent);
        if (bit) atomic_fetch_and(&sMouseInFlightMask, ~bit);
        return;
    }
    
    if (button >= 2) {
        CGEventSetIntegerValueField(downEvent, kCGMouseEventButtonNumber, button);
        CGEventSetIntegerValueField(upEvent, kCGMouseEventButtonNumber, button);
    }
    
    CGEventSetIntegerValueField(downEvent, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
    CGEventSetIntegerValueField(upEvent, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
    
    // 1. MouseDown을 HID 전역 탭에만 단일 전송 (CGEventPostToPid 중복 주입 및 엔진 큐 블로킹 제거)
    CGEventPost(kCGHIDEventTap, downEvent);
    CFRelease(downEvent);
    
    // 2. 25ms 후 최신 커서 좌표로 MouseUp 비동기 전송
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC), eventPostQueue(), ^{
        CGPoint upLoc = currentCursorLocation();
        CGEventSetLocation(upEvent, upLoc);
        CGEventPost(kCGHIDEventTap, upEvent);
        CFRelease(upEvent);
        
        // 사용자가 물리적으로 해당 마우스 버튼을 계속 누르고 있는 경우에만 최신 좌표로 누름 복원
        if ([[D3EventTapService sharedService] isKeyPressed:[D3InputKey keyWithMouseButton:button]]) {
            CGEventRef restoreDown = CGEventCreateMouseEvent(sharedEventSource(), downType, upLoc, button);
            if (restoreDown) {
                if (button >= 2) {
                    CGEventSetIntegerValueField(restoreDown, kCGMouseEventButtonNumber, button);
                }
                CGEventSetIntegerValueField(restoreDown, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
                CGEventPost(kCGHIDEventTap, restoreDown);
                CFRelease(restoreDown);
            }
        }
        
        if (bit) atomic_fetch_and(&sMouseInFlightMask, ~bit);
    });
}

+ (void)postLeftClick {
    [self postMouseButtonClick:kCGMouseButtonLeft];
}

+ (void)postRightClick {
    [self postMouseButtonClick:kCGMouseButtonRight];
}

+ (void)postMiddleClick {
    [self postMouseButtonClick:kCGMouseButtonCenter];
}

+ (void)postWheelScroll:(D3WheelDirection)direction {
    [self postWheelScroll:direction targetPid:0];
}

+ (void)postWheelScroll:(D3WheelDirection)direction targetPid:(pid_t)targetPid {
    pid_t actualTargetPid = (targetPid != 0) ? targetPid : [self frontmostPid];
    
    int32_t delta = (direction == D3WheelDirectionUp) ? 3 : -3;
    CGEventRef wheelEvent = CGEventCreateScrollWheelEvent(sharedEventSource(), kCGScrollEventUnitLine, 1, delta);
    
    if (wheelEvent) {
        CGEventSetIntegerValueField(wheelEvent, kCGEventSourceUserData, kD3SyntheticEventMagicTag);
        dispatchCGEvent(wheelEvent, actualTargetPid);
        CFRelease(wheelEvent);
    }
}

@end


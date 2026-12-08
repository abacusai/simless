// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 Abacus.AI, Inc.

// Touch injection for UI tests. Mouse events don't reach a hidden window, so
// touches are built the way UIKit's own HID path builds them: a UITouch and a
// UITouchesEvent carrying a digitizer IOHIDEvent, handed to
// -[UIApplication sendEvent:]. UIKit views, controls, scroll views and UIKit
// gesture recognizers react to them, and so do SwiftUI's gestures once the
// touch carries the recognizers of SwiftUI's gesture containers (see below).
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <mach/mach_time.h>

typedef struct __IOHIDEvent *IOHIDEventRef;
extern IOHIDEventRef IOHIDEventCreateDigitizerEvent(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t,
                                                    CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, Boolean, Boolean, uint32_t);
extern IOHIDEventRef IOHIDEventCreateDigitizerFingerEventWithQuality(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                                                                     CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat,
                                                                     CGFloat, CGFloat, CGFloat, Boolean, Boolean, uint32_t);
extern void IOHIDEventAppendEvent(IOHIDEventRef, IOHIDEventRef, uint32_t);
extern void IOHIDEventSetIntegerValue(IOHIDEventRef, uint32_t, int64_t);

@interface UITouch (SimlessPrivate)
- (void)setWindow:(UIWindow *)window;
- (void)setView:(UIView *)view;
- (void)setTapCount:(NSUInteger)count;
- (void)setIsTap:(BOOL)isTap;
- (void)setTimestamp:(NSTimeInterval)timestamp;
- (void)setPhase:(UITouchPhase)phase;
- (void)setGestureView:(UIView *)view;
- (void)_setLocationInWindow:(CGPoint)location resetPrevious:(BOOL)reset;
- (void)_setIsFirstTouchForView:(BOOL)first;
- (void)_setHidEvent:(IOHIDEventRef)event;
@end

@interface UIEvent (SimlessPrivate)
- (void)_clearTouches;
- (void)_addTouch:(UITouch *)touch forDelayedDelivery:(BOOL)delayed;
- (void)_setHIDEvent:(IOHIDEventRef)event;
- (void)_setTimestamp:(NSTimeInterval)timestamp;
@end

@interface UIApplication (SimlessPrivate)
- (UIEvent *)_touchesEvent;
@end

@interface UIView (SimlessPrivate)
- (id)_hitTestWithContext:(id)context;
@end

@interface NSObject (SimlessHitTestContext)
- (instancetype)initWithPoint:(CGPoint)point radius:(CGFloat)radius event:(UIEvent *)event;
- (instancetype)initWithPoint:(CGPoint)point radius:(CGFloat)radius;
+ (instancetype)contextWithPoint:(CGPoint)point radius:(CGFloat)radius;
- (void)setEvent:(UIEvent *)event;
@end

/// A hit test context for `point`, made the way this UIKit makes them
/// (macOS 26 takes the event in the initializer, macOS 15 doesn't), or nil.
static id simless_hit_test_context(CGPoint point, UIEvent *event) {
    Class cls = NSClassFromString(@"_UIHitTestContext");
    if (cls == nil) return nil;
    if ([cls instancesRespondToSelector:@selector(initWithPoint:radius:event:)])
        return [[cls alloc] initWithPoint:point radius:0 event:event];
    id context = nil;
    if ([cls instancesRespondToSelector:@selector(initWithPoint:radius:)]) context = [[cls alloc] initWithPoint:point radius:0];
    else if ([cls respondsToSelector:@selector(contextWithPoint:radius:)]) context = [cls contextWithPoint:point radius:0];
    if ([context respondsToSelector:@selector(setEvent:)]) [context setEvent:event];
    return context;
}

/// SIMLESS_TOUCH_DEBUG=1: what this UIKit offers for gesture containers, once,
/// and what each touch's hit test found, on stderr (the host's log).
static BOOL touchDebug(void) {
    static BOOL on;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        on = getenv("SIMLESS_TOUCH_DEBUG") != NULL;
        if (!on) return;
        Class cls = NSClassFromString(@"_UIHitTestContext");
        NSMutableArray *names = [NSMutableArray array];
        for (Class c in @[cls ?: NSNull.class, object_getClass(cls) ?: NSNull.class]) {
            unsigned int n = 0;
            Method *methods = class_copyMethodList(c, &n);
            for (unsigned int i = 0; i < n; i++) [names addObject:NSStringFromSelector(method_getName(methods[i]))];
            free(methods);
        }
        fprintf(stderr, "simless-touch: _UIHitTestContext %s, UIView _hitTestWithContext: %d, UIEvent _addGestureRecognizersFromContainer:toTouch: %d, methods: %s\n",
                cls ? "present" : "missing",
                [UIView instancesRespondToSelector:@selector(_hitTestWithContext:)],
                [NSClassFromString(@"UITouchesEvent") instancesRespondToSelector:@selector(_addGestureRecognizersFromContainer:toTouch:)],
                [names componentsJoinedByString:@" "].UTF8String);
    });
    return on;
}

/// The direction of the swipe being sent, or zero (see simless_touch_set_swipe).
static CGVector swipe;

/// Set around a swipe. On macOS 15, and with the iOS 27 SDK, a touch given the
/// gesture container's recognizers goes to SwiftUI's responder gesture even
/// where a scroll view should take it (a scrollable chart then never scrolls),
/// so a swipe along a scroll view that can scroll that way gets only the views'
/// own recognizers, the scroll view's pan among them. Any other swipe keeps the
/// container's, which a SwiftUI DragGesture needs.
void simless_touch_set_swipe(double dx, double dy) { swipe = CGVectorMake(dx, dy); }

/// Whether a scroll view at or above `view` can scroll along `direction`.
static BOOL simless_scrolls_along(UIView *view, CGVector direction) {
    for (UIView *v = view; v != nil; v = v.superview) {
        if (![v isKindOfClass:UIScrollView.class]) continue;
        UIScrollView *sv = (UIScrollView *)v;
        if (!sv.scrollEnabled) continue;
        UIEdgeInsets inset = sv.adjustedContentInset;
        BOOL across = sv.contentSize.width + inset.left + inset.right > sv.bounds.size.width + 0.5;
        BOOL down = sv.contentSize.height + inset.top + inset.bottom > sv.bounds.size.height + 0.5;
        if ((direction.dx != 0 && across) || (direction.dy != 0 && down)) return YES;
    }
    return NO;
}

/// Why the last touch failed (an exception UIKit threw), or NULL.
static char *lastError;
const char *simless_touch_error(void) { return lastError; }

@interface UIEvent (SimlessGestures)
- (void)_addGestureRecognizersFromContainer:(id)container toTouch:(UITouch *)touch;
@end

static UITouch *current;

static IOHIDEventRef simless_hid_event(CGPoint p, UITouchPhase phase) {
    uint64_t t = mach_absolute_time();
    BOOL touching = phase != UITouchPhaseEnded && phase != UITouchPhaseCancelled;
    uint32_t mask = (phase == UITouchPhaseMoved) ? 4 /* position */ : (1 | 2) /* range | touch */;
    IOHIDEventRef hand = IOHIDEventCreateDigitizerEvent(kCFAllocatorDefault, t, 3 /* hand */, 0, 0, mask, 0,
                                                        0, 0, 0, 0, 0, 0, touching, 0);
    IOHIDEventSetIntegerValue(hand, (11 << 16) | 25 /* digitizer: is display integrated */, 1);
    IOHIDEventRef finger = IOHIDEventCreateDigitizerFingerEventWithQuality(kCFAllocatorDefault, t, 1, 2, mask,
                                                                           p.x, p.y, 0, 0, 0, 5, 5, 1, 1, 1,
                                                                           touching, touching, 0);
    IOHIDEventAppendEvent(hand, finger, 0);
    CFRelease(finger);
    return hand;
}

static NSTimeInterval lastTimestamp;

/// One phase of a one-finger touch at `point` in `window` coordinates.
/// phase: 0 began, 1 moved, 2 stationary, 3 ended, 4 cancelled.
/// Returns NO if UIKit lacks a method this needs.
static BOOL simless_touch_unguarded(UIWindow *window, CGPoint point, int phase);

/// An exception from UIKit fails the touch instead of unwinding into AppKit's
/// event loop, which swallows it and leaves the request unanswered.
BOOL simless_touch(UIWindow *window, CGPoint point, int phase) {
    free(lastError);
    lastError = NULL;
    @try {
        return simless_touch_unguarded(window, point, phase);
    } @catch (NSException *e) {
        lastError = strdup([NSString stringWithFormat:@"%@: %@", e.name, e.reason].UTF8String ?: "exception");
        current = nil;
        return NO;
    }
}

static BOOL simless_touch_unguarded(UIWindow *window, CGPoint point, int phase) {
    UIApplication *app = UIApplication.sharedApplication;
    if (![app respondsToSelector:@selector(_touchesEvent)]) return NO;
    UITouchPhase p = (UITouchPhase)phase;
    if (p == UITouchPhaseBegan || current == nil) {
        current = [[UITouch alloc] init];
        UIView *view = [window hitTest:point withEvent:nil] ?: window;
        [current setWindow:window];
        [current setView:view];
        if ([current respondsToSelector:@selector(setGestureView:)]) [current setGestureView:view];
        [current setTapCount:1];
        [current _setLocationInWindow:point resetPrevious:YES];
        if ([current respondsToSelector:@selector(_setIsFirstTouchForView:)]) [current _setIsFirstTouchForView:YES];
        if ([current respondsToSelector:@selector(setIsTap:)]) [current setIsTap:YES];
    } else {
        [current _setLocationInWindow:point resetPrevious:NO];
        if (p == UITouchPhaseMoved && [current respondsToSelector:@selector(setIsTap:)]) [current setIsTap:NO];
    }
    [current setPhase:p];
    // Event times only go forward, even for two events in the same instant.
    NSTimeInterval now = MAX(NSProcessInfo.processInfo.systemUptime, lastTimestamp + 0.0005);
    lastTimestamp = now;
    [current setTimestamp:now];
    IOHIDEventRef hid = simless_hid_event(point, p);
    if ([current respondsToSelector:@selector(_setHidEvent:)]) [current _setHidEvent:hid];
    UIEvent *event = [app _touchesEvent];
    [event _clearTouches];
    if ([event respondsToSelector:@selector(_setTimestamp:)]) [event _setTimestamp:now];
    if ([event respondsToSelector:@selector(_setHIDEvent:)]) [event _setHIDEvent:hid];
    [event _addTouch:current forDelayedDelivery:NO];
    // SwiftUI's gestures live in gesture recognizer containers that aren't
    // views; UIKit finds the deepest one under the finger with its own hit
    // test, and the touch carries the recognizers from there up.
    if (p == UITouchPhaseBegan) {
        NSString *found = @"no hit test";
        if ((swipe.dx != 0 || swipe.dy != 0) && simless_scrolls_along(current.view, swipe))
            found = @"a swipe along a scroll view: the views' recognizers";
        else if ([window respondsToSelector:@selector(_hitTestWithContext:)]
            && [event respondsToSelector:@selector(_addGestureRecognizersFromContainer:toTouch:)]) {
            // Asked of the view under the finger (and up), in its own coordinates.
            for (UIView *v = current.view; v != nil; v = v.superview) {
                if (![v respondsToSelector:@selector(_hitTestWithContext:)]) continue;
                id context = simless_hit_test_context([v convertPoint:point fromView:window], event);
                if (context == nil) { found = @"no context"; break; }
                id target = [v _hitTestWithContext:context];
                if (target == nil) { found = @"nothing"; if (v == window) break; continue; }
                found = NSStringFromClass([target class]);
                // A view (a UIKit control, say) gets its recognizers the usual way.
                if (![target isKindOfClass:UIView.class]) [event _addGestureRecognizersFromContainer:target toTouch:current];
                break;
            }
        }
        if (touchDebug())
            fprintf(stderr, "simless-touch: began at %.0f,%.0f on %s, hit test found %s, %lu recognizers\n", point.x, point.y,
                    NSStringFromClass(current.view.class).UTF8String, found.UTF8String, (unsigned long)current.gestureRecognizers.count);
    }
    if (p == UITouchPhaseEnded && touchDebug()) {
        NSMutableArray *states = [NSMutableArray array];
        for (UIGestureRecognizer *g in current.gestureRecognizers)
            [states addObject:[NSString stringWithFormat:@"%@ on %@ state %ld", NSStringFromClass(g.class), NSStringFromClass(g.view.class), (long)g.state]];
        NSMutableArray *scrolls = [NSMutableArray array];
        for (UIView *v = current.view; v != nil; v = v.superview)
            if ([v isKindOfClass:UIScrollView.class]) [scrolls addObject:[NSString stringWithFormat:@"%@ %lu recognizers", NSStringFromClass(v.class), (unsigned long)v.gestureRecognizers.count]];
        fprintf(stderr, "simless-touch: ending with %s; scroll views above: %s\n",
                [states componentsJoinedByString:@", "].UTF8String, [scrolls componentsJoinedByString:@", "].UTF8String);
    }
    [app sendEvent:event];
    CFRelease(hid);
    if (p == UITouchPhaseEnded || p == UITouchPhaseCancelled) current = nil;
    return YES;
}

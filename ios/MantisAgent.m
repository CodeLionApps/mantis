// Mantis native agent, iOS. Same contract as the Android agent (android/src/mantis/.../MantisAgent.kt); the runner is
// src/runner.
//
// Compiled in only with MANTIS_E2E=1 in the build environment (mantis.podspec defines MANTIS_E2E_$(MANTIS_E2E), so only
// that build gets MANTIS_E2E_1). Every other build compiles this file to nothing. Private UIKit/IOKit API (touch
// synthesis) must never reach the App Store, and App Store binaries are device builds: a device build with MANTIS_E2E=1
// fails to compile unless its configuration allows one (MANTIS_DEVICE=YES, which the podspec pins to NO so that the
// environment can't set it: only a build setting of the mantis pod target, e.g. from the Podfile, per configuration).
//
// Simulator: passive until a runner listens: dials ws://localhost:<port> (simulators share the Mac's localhost; port:
// launch argument -mantisPort N, default 9123), retries every 2 s.
// Physical iPhone: its localhost is the phone, and dialing the Mac needs the user's Local Network consent. So the agent
// listens on the phone's loopback instead, only when launched with -mantisToken, and the runner dials it over USB
// (usbmuxd, src/runner/usbmux.js). The JS agent still dials ws://localhost:<port>, now this listener, which relays it to
// the runner's JS leg.
// Own socket, independent of the JS thread and of the main thread: sockets live on their own serial queue (netQ), so
// Agent.alive is answered while main is stuck (a hang, a deadlock), and a cabled iPhone still relays the JS agent then.
// All view work on the main thread. Coordinates are points (= JS units).
#import <TargetConditionals.h>
// mantis.podspec always defines exactly one MANTIS_E2E_<value> and one MANTIS_DEVICE_<value>: unset gives MANTIS_E2E_,
// so any other value (true, yes, "1 ") is a typo that would silently build without the agent
#if !defined(MANTIS_E2E_) && !defined(MANTIS_E2E_0) && !defined(MANTIS_E2E_1)
#error "MANTIS_E2E must be 1 (agent) or 0/unset (no agent)"
#endif
#if !defined(MANTIS_DEVICE_NO) && !defined(MANTIS_DEVICE_YES)
#error "MANTIS_DEVICE must be YES or NO"
#endif
#if defined(MANTIS_E2E_1) && !TARGET_OS_SIMULATOR && !defined(MANTIS_DEVICE_YES)
#error "MANTIS_E2E=1 in a device build of a configuration that doesn't allow it: the Mantis agent must never ship. For a device E2E configuration set MANTIS_DEVICE=YES on the mantis pod target (README, Physical iPhone)"
#endif
#if defined(MANTIS_E2E_1)
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <Network/Network.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <pthread.h>
#import <stdatomic.h>

// Draw clock for Agent.ping (Android: an OnDrawListener per window). iOS has no draw callback, so two hooks on CALayer,
// installed at load. A property set to a new value on the main thread: a mount, a native-driver / Reanimated frame, a
// scroll or fling, an image landing. And addAnimation:forKey:, as UIKit transitions, UIView animations,
// react-native-screens and spinners move in the render server, where no setter fires: the screen counts as changing
// until the animation's end, and a loop (a spinner) until it stops; the ping checks both are still on their layer.
static CFTimeInterval mantisChangedAt; // CACurrentMediaTime of the last change
static NSUInteger mantisChanges;
static Class mantisChangedClass; // what the last change was: its view's class and tag, the setter
static NSInteger mantisChangedTag;
static const char *mantisChangedHow;
static CFTimeInterval mantisAnimEnd; // when the last-ending animation that a ping saw finish stopped
// weak layer -> animation key (@"": none) -> when it stops (INFINITY: a loop). A ping drops what ended, was removed or
// replaced, or left the window. ponytail: setHidden, backgroundColor and drawRect aren't hooked; RN sets them with a
// mount, which moves a layer too, but a native view that only recolours or redraws isn't seen.
static NSMapTable<CALayer *, NSMutableDictionary<NSString *, NSNumber *> *> *mantisAnims;

static void mantisChanged(CALayer *l, const char *how) {
  mantisChanges++;
  mantisChangedAt = CACurrentMediaTime();
  id d = l.delegate;
  mantisChangedClass = object_getClass(d ?: l);
  mantisChangedTag = [d isKindOfClass:UIView.class] ? ((UIView *)d).tag : 0;
  mantisChangedHow = how;
}

#define MANTIS_HOOK(setter, T, same) do { \
  Method m = class_getInstanceMethod(CALayer.class, @selector(setter:)); \
  void (*orig)(CALayer *, SEL, T) = (void *)method_getImplementation(m); \
  method_setImplementation(m, imp_implementationWithBlock(^(CALayer *l, T v) { \
    if (pthread_main_np() && !(same)) mantisChanged(l, #setter); \
    orig(l, @selector(setter:), v); \
  })); \
} while (0)

// Seconds an animation on l moves: 0 for one that never progresses (infinite duration: iOS 26's keyboard glass layers
// that follow another layer; speed 0), more than a minute for a loop (a spinner, a text cursor). Called while it's
// added: an implicit animation (duration 0) takes its transaction's duration, 0.25 s unless set.
static double mantisActive(CAAnimation *a, CALayer *l) {
  float speed = fabsf(a.speed * l.speed);
  if (isinf(a.duration) || speed == 0) return 0;
  if (a.repeatDuration > 0) return a.repeatDuration / speed;
  return (a.duration ?: CATransaction.animationDuration) * MAX(a.repeatCount, 1) * (a.autoreverses ? 2 : 1) / speed;
}

// The keyboard's windows don't count: its bar's labels morph for a second after each field, and the keyboard is
// another process's, as on Android (snapshot already reports its end frame)
static BOOL mantisKeyboardLayer(CALayer *l) {
  for (; l; l = l.superlayer)
    if ([l.delegate isKindOfClass:UIWindow.class]) {
      NSString *w = NSStringFromClass([l.delegate class]);
      return [w containsString:@"Keyboard"] || [w containsString:@"TextEffects"];
    }
  return NO;
}

static void mantisHookLayers(void) {
  mantisChangedAt = CACurrentMediaTime();
  mantisAnims = [NSMapTable weakToStrongObjectsMapTable];
  MANTIS_HOOK(setPosition, CGPoint, CGPointEqualToPoint(l.position, v));
  MANTIS_HOOK(setBounds, CGRect, CGRectEqualToRect(l.bounds, v));
  MANTIS_HOOK(setTransform, CATransform3D, CATransform3DEqualToTransform(l.transform, v));
  MANTIS_HOOK(setOpacity, float, l.opacity == v);
  MANTIS_HOOK(setContents, id, l.contents == v);
  Method m = class_getInstanceMethod(CALayer.class, @selector(addAnimation:forKey:));
  void (*orig)(CALayer *, SEL, CAAnimation *, NSString *) = (void *)method_getImplementation(m);
  method_setImplementation(m, imp_implementationWithBlock(^(CALayer *l, CAAnimation *a, NSString *k) {
    if (pthread_main_np() && !mantisKeyboardLayer(l)) {
      mantisChanged(l, "addAnimation");
      CFTimeInterval now = mantisChangedAt;
      double active = mantisActive(a, l);
      // beginTime: 0 = now, else in the layer's time (UIKit's delay)
      CFTimeInterval end = (a.beginTime > 0 ? now + a.beginTime - [l convertTime:now fromLayer:nil] : now) + active;
      NSMutableDictionary<NSString *, NSNumber *> *ends = [mantisAnims objectForKey:l];
      if (!ends) [mantisAnims setObject:(ends = [NSMutableDictionary new]) forKey:l];
      ends[k ?: @""] = @(active > 60 ? INFINITY : end);
    }
    orig(l, @selector(addAnimation:forKey:), a, k);
  }));
}

// An animation on screen: its layer is in a window. A loop must also be seen: not hidden or transparent, itself or an
// ancestor (a loading overlay faded out but mounted), its rect inside the window, and not a text cursor (a focused
// input's caret blinks forever). Model values: a fade or slide still running is an animation of its own.
static BOOL mantisShown(CALayer *l, BOOL loop) {
  for (CALayer *s = l; s; s = s.superlayer) {
    if (loop && (s.hidden || s.opacity < 0.01 || [s.delegate conformsToProtocol:@protocol(UITextInput)])) return NO;
    if ([s.delegate isKindOfClass:UIWindow.class])
      return !loop || CGRectIntersectsRect([l convertRect:l.bounds toLayer:s], s.bounds);
  }
  return NO;
}

// Image loads in flight for Agent.ping (Android: Fresco's pipeline). RN's <Image> and Image.prefetch load through
// RCTImageLoader (cache, network via RCTNetworking, decode); every one of its load methods ends in the one hooked here
// (Image.getSize doesn't). A load ends when its completion block ran (it hands the image to the view, an error too)
// or when it's cancelled (the view went away): Fabric calls the returned request's cancellationBlock, Paper its
// -cancel, so the hook returns a request whose block ends it too. A loader that's gone (a JS reload) never calls back:
// its loads end with it. No RN headers (the pod doesn't depend on React): by name, at load, once the app is up, else
// from a ping; only if the methods have the shape this expects (another RN version: not hooked, no loads).
// ponytail: image libraries with a pipeline of their own (SDWebImage: expo-image, FastImage) aren't seen.
@interface MantisImageLoad : NSObject
@property (nonatomic, copy) NSString *url; // without query
@property (nonatomic) CFTimeInterval at; // CACurrentMediaTime at its start
@property (nonatomic, weak) id loader;
@end
@implementation MantisImageLoad
@end

static NSMutableDictionary<NSNumber *, MantisImageLoad *> *mantisImages;

static void mantisHookImages(void) {
  static BOOL hooked;
  if (hooked) return;
  Class loader = NSClassFromString(@"RCTImageLoader"), req = NSClassFromString(@"RCTImageURLLoaderRequest");
  SEL sel = NSSelectorFromString(@"loadImageWithURLRequest:size:scale:clipped:resizeMode:priority:attribution:"
                                 "progressBlock:partialLoadBlock:completionBlock:");
  SEL init = NSSelectorFromString(@"initWithRequestId:imageURL:cancellationBlock:");
  Method m = loader && req ? class_getInstanceMethod(loader, sel) : NULL;
  if (!m || method_getNumberOfArguments(m) != 12 || ![req instancesRespondToSelector:init]) return;
  for (NSString *key in @[@"requestId", @"imageURL", @"cancellationBlock"])
    if (![req instancesRespondToSelector:NSSelectorFromString(key)]) return;
  hooked = YES;
  mantisImages = [NSMutableDictionary new];
  typedef void (^Done)(NSError *, UIImage *, id);
  // resizeMode, priority: NSInteger enums; attribution: a C++ const reference, i.e. a pointer, passed through
  id (*orig)(id, SEL, NSURLRequest *, CGSize, CGFloat, BOOL, NSInteger, NSInteger, const void *, id, id, Done) =
      (void *)method_getImplementation(m);
  id (*make)(id, SEL, NSString *, NSURL *, dispatch_block_t) = (void *)objc_msgSend;
  method_setImplementation(m, imp_implementationWithBlock(^id(id self, NSURLRequest *r, CGSize size, CGFloat scale,
      BOOL clipped, NSInteger mode, NSInteger priority, const void *attribution, id progress, id partial, Done done) {
    static NSUInteger next;
    NSString *url = [r.URL.absoluteString componentsSeparatedByString:@"?"].firstObject ?: @"";
    MantisImageLoad *load = [MantisImageLoad new];
    load.url = [url substringToIndex:MIN(url.length, 200)];
    load.at = CACurrentMediaTime();
    load.loader = self;
    NSNumber *key;
    @synchronized (mantisImages) {
      key = @(++next);
      mantisImages[key] = load;
    }
    dispatch_block_t end = ^{ @synchronized (mantisImages) { [mantisImages removeObjectForKey:key]; } };
    // ended after done: the view gets the image on the main queue, so a ping that sees the load gone comes after it
    id request = orig(self, sel, r, size, scale, clipped, mode, priority, attribution, progress, partial,
                      ^(NSError *e, UIImage *image, id meta) { if (done) done(e, image, meta); end(); });
    if (!request) { end(); return nil; }
    dispatch_block_t cancel = [request valueForKey:@"cancellationBlock"];
    return make([req alloc], init, [request valueForKey:@"requestId"], [request valueForKey:@"imageURL"], ^{
      end();
      if (cancel) cancel();
    });
  }));
}

static UITouch *_touch; // synthesized finger between Began and Ended/Cancelled; nil = no gesture in progress
static NSUInteger _gestureId; // bumped by every gesture, so callbacks of an earlier one can tell they're stale

// Every callback that answers an RPC runs through this: an exception (private API changed, view gone, ...) becomes the
// RPC's error instead of killing the app and with it the whole E2E session.
static void MantisGuard(void (^done)(id), void (^body)(void)) {
  @try { body(); } @catch (NSException *e) { done(e); }
}

// RN component views (Fabric, all RCTViewComponentView subclasses): their tag is the React tag. Any other view may set
// tag too (plain UIKit API), so only these count. nil protocol (renamed in some RN version): every view counts.
static BOOL isRN(UIView *v) {
  static Protocol *proto;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ proto = NSProtocolFromString(@"RCTComponentViewProtocol"); });
  return !proto || [v conformsToProtocol:proto];
}

// CADisplayLink target that runs a block (the link retains it; invalidating the link frees both)
@interface MantisBlockTarget : NSObject
@property (nonatomic, copy) void (^block)(void);
@end
@implementation MantisBlockTarget
+ (instancetype)withBlock:(void (^)(void))b { MantisBlockTarget *t = [self new]; t.block = b; return t; }
- (void)fire { _block(); }
@end

// first responder, found the usual way: an action sent to nil goes down the responder chain
static __weak UIResponder *mantisFR;
@implementation UIResponder (MantisFirstResponder)
- (void)mantis_captureFirstResponder:(id)sender { mantisFR = self; }
@end
// The deepest shown navigation controller with more than one screen (tab → selected, navigation → top, containers →
// their shown children, last first), or nil: what a back button would pop.
static UINavigationController *backStack(UIViewController *vc) {
  NSArray<UIViewController *> *next = [vc isKindOfClass:UITabBarController.class] ? @[((UITabBarController *)vc).selectedViewController ?: vc]
    : [vc isKindOfClass:UINavigationController.class] ? @[((UINavigationController *)vc).topViewController ?: vc]
    : vc.childViewControllers.reverseObjectEnumerator.allObjects;
  for (UIViewController *c in next) {
    if (c == vc || !c.isViewLoaded || !c.view.window || c.view.isHidden) continue;
    UINavigationController *deeper = backStack(c);
    if (deeper) return deeper;
  }
  return [vc isKindOfClass:UINavigationController.class] && ((UINavigationController *)vc).viewControllers.count > 1 ? (UINavigationController *)vc : nil;
}

static UIResponder *MantisFirstResponder(void) {
  mantisFR = nil;
  [UIApplication.sharedApplication sendAction:@selector(mantis_captureFirstResponder:) to:nil from:nil forEvent:nil];
  return mantisFR;
}

@interface MantisAgent : NSObject
- (void)synth:(UITouchPhase)phase at:(CGPoint)p;
@end

static NSException *MantisError(NSString *reason) {
  return [NSException exceptionWithName:@"MantisAgent" reason:reason userInfo:nil];
}

@implementation MantisAgent {
  NSURLSessionWebSocketTask *_ws; // simulator: the socket to the runner
  nw_listener_t _listener; // physical iPhone: the runner's legs and the JS agent connect here
  BOOL _bindFailed; // the port is taken (another app): logged once, retried
  nw_connection_t _native, _runnerJs, _js; // the runner's native leg, its JS leg, the JS agent
  CGRect _keyboard; // last keyboard end frame (UIKeyboardWillChangeFrame), screen points; off screen = none
}

static MantisAgent *shared;
static dispatch_queue_t netQ; // the sockets: _ws, the listener and its connections; never the main queue

// Main thread heartbeat for Agent.alive: when main last ran it. Started by the first RPC (a runner drives this process),
// not by connecting, so a build no runner talks to never beats; once started it beats for the process's life. A timer on
// a background queue, not dispatch_after on main (DetoxSync counts main-queue dispatch_after up to 1.5 s as busy), nor
// CADisplayLink (no frames in the background). One beat queued on main at a time: a deadlocked main doesn't pile them up.
static volatile CFTimeInterval mantisBeat;
static atomic_bool mantisBeatQueued;
static void mantisBeatStart(void) {
  static dispatch_once_t once;
  static dispatch_source_t timer;
  dispatch_once(&once, ^{
    mantisBeat = CACurrentMediaTime();
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
      if (atomic_exchange(&mantisBeatQueued, true)) return;
      dispatch_async(dispatch_get_main_queue(), ^{
        mantisBeat = CACurrentMediaTime();
        atomic_store(&mantisBeatQueued, false);
      });
    });
    dispatch_resume(timer);
  });
}

// launch arguments only (-mantisPort N -mantisToken T), not values the app may have persisted under the same keys
static NSDictionary *launchArgs(void) {
  return [NSUserDefaults.standardUserDefaults volatileDomainForName:NSArgumentDomain];
}
static NSInteger mantisPort(void) { return [launchArgs()[@"mantisPort"] integerValue] ?: 9123; }
static id mantisToken(void) {
  id t = launchArgs()[@"mantisToken"];
  return [t isKindOfClass:NSString.class] ? t : NSNull.null;
}

+ (void)load {
  // app extensions and logic test bundles load this binary too (use_frameworks!): no UIApplication there
  if (![NSBundle.mainBundle.bundlePath hasSuffix:@".app"]) return;
  mantisHookLayers();
  mantisHookImages();
  netQ = dispatch_queue_create("mantis.net", DISPATCH_QUEUE_SERIAL);
  dispatch_async(dispatch_get_main_queue(), ^{
    mantisHookImages(); // React in a framework loaded after this one
    shared = [MantisAgent new];
    [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) {
      shared->_keyboard = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIKeyboardWillHideNotification object:nil queue:nil
                                                usingBlock:^(NSNotification *n) { shared->_keyboard = CGRectNull; }];
#if TARGET_OS_SIMULATOR
    dispatch_async(netQ, ^{ [shared connect]; });
#else
    [shared listen];
    // in the background the port is free for another Mantis app (iOS keeps a suspended app's socket bound, and its
    // listener can't answer); the runner redials until the app is back
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *n) { [shared unlisten]; }];
    // not WillEnterForeground: the state is still background there
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                                     queue:nil usingBlock:^(NSNotification *n) { [shared listen]; }];
#endif
  });
}

- (NSDictionary *)hello {
  // v: src/runner PROTOCOL; token: proves to the runner that it launched this app (simulators share localhost)
  return @{@"method": @"Agent.hello",
           @"params": @{@"role": @"native", @"platform": @"ios", @"v": @2, @"token": mantisToken(), @"features": @[@"alive", @"position"]}};
}

// netQ
- (void)connect {
  NSString *url = [NSString stringWithFormat:@"ws://localhost:%ld/?role=native", (long)mantisPort()];
  _ws = [NSURLSession.sharedSession webSocketTaskWithURL:[NSURL URLWithString:url]];
  [_ws resume];
  [self send:self.hello];
  [self receive:_ws];
}

// any thread
- (void)send:(NSDictionary *)msg {
  NSData *d = [NSJSONSerialization dataWithJSONObject:msg options:0 error:nil];
  dispatch_async(netQ, ^{
    if (self->_native) return [self write:d to:self->_native];
    [self->_ws sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]]
         completionHandler:^(NSError *e) {}];
  });
}

// completions on the session's queue: _ws is netQ's, so the socket comes as ws
- (void)receive:(NSURLSessionWebSocketTask *)ws {
  [ws receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *err) {
    if (err) {
      // 2 s like the Android and JS agents (the JS agent's must not be shorter: Detox counts JS timers under 1.5 s)
      [ws cancel];
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), netQ, ^{
        if (ws == self->_ws) [self connect];
      });
      return;
    }
    if (m.type == NSURLSessionWebSocketMessageTypeString) [self request:[m.string dataUsingEncoding:NSUTF8StringEncoding]];
    else NSLog(@"[Mantis] ignoring a frame that is not an RPC request");
    [self receive:ws];
  }];
}

// Physical iPhone: a WebSocket server on 127.0.0.1 only. usbmuxd delivers the runner's connections there; nothing off
// the phone reaches it, and loopback needs no Local Network consent. Off without the token: an app launched by hand
// (or by anything but a runner) never listens.
// main (applicationState); the listener itself on netQ
- (void)listen {
  if (mantisToken() == NSNull.null) return NSLog(@"[Mantis] no -mantisToken launch argument: agent off");
  if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
  dispatch_async(netQ, ^{ [self listenNow]; });
}

- (void)listenNow {
  if (_listener) return;
  nw_parameters_t params = nw_parameters_create_secure_tcp(NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);
  nw_protocol_stack_prepend_application_protocol(nw_parameters_copy_default_protocol_stack(params), nw_ws_create_options(nw_ws_version_13));
  NSString *port = [NSString stringWithFormat:@"%ld", (long)mantisPort()];
  nw_parameters_set_local_endpoint(params, nw_endpoint_create_host("127.0.0.1", port.UTF8String));
  nw_parameters_set_required_interface_type(params, nw_interface_type_loopback);
  nw_parameters_set_reuse_local_address(params, true); // a relaunch rebinds while the last process's sockets linger
  nw_listener_t l = _listener = nw_listener_create(params);
  nw_listener_set_queue(l, netQ);
  nw_listener_set_new_connection_handler(l, ^(nw_connection_t c) {
    nw_connection_set_queue(c, netQ);
    nw_connection_set_state_changed_handler(c, ^(nw_connection_state_t s, nw_error_t e) {
      if (s == nw_connection_state_failed || s == nw_connection_state_cancelled) [self dropped:c];
    });
    nw_connection_start(c);
    [self read:c];
    // a connection that doesn't say what it is (frame:) within 5 s is not ours
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), netQ, ^{
      if (c != self->_native && c != self->_runnerJs && c != self->_js) nw_connection_cancel(c);
    });
  });
  nw_listener_set_state_changed_handler(l, ^(nw_listener_state_t s, nw_error_t e) {
    if (s == nw_listener_state_ready) self->_bindFailed = NO;
    if (s != nw_listener_state_failed) return;
    if (!self->_bindFailed) NSLog(@"[Mantis] listener on port %@ failed: %@ (another Mantis app holding it? retrying)", port, e);
    self->_bindFailed = YES;
    nw_listener_cancel(l);
    if (self->_listener != l) return;
    // taken: e.g. by an app that is going to the background right now (it frees the port then)
    self->_listener = nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self listen]; });
  });
  nw_listener_start(l);
}

- (void)unlisten {
  dispatch_async(netQ, ^{
    if (self->_listener) nw_listener_cancel(self->_listener);
    self->_listener = nil;
    nw_connection_t all[] = {self->_native, self->_runnerJs, self->_js}; // each one's dropped: clears it
    for (int i = 0; i < 3; i++) if (all[i]) nw_connection_cancel(all[i]);
  });
}

- (void)read:(nw_connection_t)c {
  nw_connection_receive_message(c, ^(dispatch_data_t content, nw_content_context_t ctx, bool complete, nw_error_t err) {
    nw_protocol_metadata_t md = ctx ? nw_content_context_copy_protocol_metadata(ctx, nw_protocol_copy_ws_definition()) : nil;
    if (err || !content || (md && nw_ws_metadata_get_opcode(md) == nw_ws_opcode_close)) return nw_connection_cancel(c);
    [self frame:(NSData *)content from:c];
    [self read:c];
  });
}

- (void)write:(NSData *)d to:(nw_connection_t)c {
  nw_content_context_t ctx = nw_content_context_create("mantis");
  nw_content_context_set_metadata_for_protocol(ctx, nw_ws_create_metadata(nw_ws_opcode_text));
  dispatch_data_t data = dispatch_data_create(d.bytes, d.length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
  nw_connection_send(c, data, ctx, true, ^(nw_error_t e) {});
}

// constant time: a wrong guess doesn't learn how many leading characters matched
static BOOL sameToken(id t) {
  NSData *a = [t isKindOfClass:NSString.class] ? [t dataUsingEncoding:NSUTF8StringEncoding] : nil;
  NSData *b = [mantisToken() dataUsingEncoding:NSUTF8StringEncoding]; // listen: never without a token
  return a && b && a.length == b.length && timingsafe_bcmp(a.bytes, b.bytes, a.length) == 0;
}

// A connection says what it is in its first frame: the runner's Runner.attach {role, token} or the JS agent's hello.
// Both carry the token of this launch, so another app on the phone (it can reach loopback too) can't take a leg.
- (void)frame:(NSData *)d from:(nw_connection_t)c {
  if (c == _native) return [self request:d];
  if (c == _runnerJs || c == _js) {
    nw_connection_t to = c == _js ? _runnerJs : _js; // the JS agent's events before the runner attached: dropped
    if (to) [self write:d to:to];
    return;
  }
  id msg = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
  NSDictionary *p = [msg isKindOfClass:NSDictionary.class] && [msg[@"params"] isKindOfClass:NSDictionary.class] ? msg[@"params"] : nil;
  if (!sameToken(p[@"token"])) return nw_connection_cancel(c);
  BOOL attach = [msg[@"method"] isEqual:@"Runner.attach"], hello = [msg[@"method"] isEqual:@"Agent.hello"];
  // a connection replaced by a newer one of the same kind is cancelled after the swap, so dropped: ignores it
  nw_connection_t old = nil;
  if (attach && [p[@"role"] isEqual:@"native"]) {
    old = _native;
    _native = c;
    [self send:self.hello];
  } else if (attach && [p[@"role"] isEqual:@"js"]) {
    old = _runnerJs;
    _runnerJs = c;
    // the JS agent redials at once and says hello on this leg: a fresh hello, so the runner and the agent count
    // touches from 0 together (after a cable drop the JS agent is still connected here)
    if (_js) {
      nw_connection_t js = _js;
      _js = nil;
      nw_connection_cancel(js);
    }
  } else if (hello && [p[@"role"] isEqual:@"js"]) {
    old = _js;
    _js = c;
    if (_runnerJs) [self write:d to:_runnerJs];
  } else {
    return nw_connection_cancel(c);
  }
  if (old) nw_connection_cancel(old);
}

- (void)dropped:(nw_connection_t)c {
  if (c == _native) _native = nil;
  if (c == _runnerJs) _runnerJs = nil;
  if (c == _js) {
    // the JS context is gone (reload): drop the runner's JS leg too, so the runner sees the disconnect and redials
    _js = nil;
    nw_connection_t leg = _runnerJs;
    _runnerJs = nil;
    if (leg) nw_connection_cancel(leg);
  }
}

// One RPC request from the runner (either transport, off the main queue); exactly one reply.
- (void)request:(NSData *)d {
  // validate before use: a non-JSON / id-less frame has nothing to answer
  id msg = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
  id mid = [msg isKindOfClass:NSDictionary.class] ? msg[@"id"] : nil;
  if (![mid isKindOfClass:NSNumber.class]) return NSLog(@"[Mantis] ignoring a frame that is not an RPC request");
  id method = msg[@"method"], params = msg[@"params"];
  mantisBeatStart();
  // answered here, not on main: how long the main thread hasn't run (stuck: it never runs a request)
  if ([method isEqual:@"Agent.alive"])
    return [self send:@{@"id": mid, @"result": @{@"mainMs": @((CACurrentMediaTime() - mantisBeat) * 1000)}}];
  dispatch_async(dispatch_get_main_queue(), ^{
    // exactly one reply per request, whatever path (sync, async callback, exception) gets there first
    __block BOOL replied = NO;
    void (^done)(id) = ^(id result) {
      if (replied) return;
      replied = YES;
      NSDictionary *out = [result isKindOfClass:NSException.class]
        ? @{@"id": mid, @"error": @{@"message": [NSString stringWithFormat:@"%@: %@", [result name], [result reason]]}}
        : @{@"id": mid, @"result": result ?: NSNull.null};
      if (![NSJSONSerialization isValidJSONObject:out]) // NaN / inf would make NSJSONSerialization throw
        out = @{@"id": mid, @"error": @{@"message": [NSString stringWithFormat:@"%@: result not JSON-serializable", method]}};
      [self send:out];
    };
    MantisGuard(done, ^{
      if (![method isKindOfClass:NSString.class]) [NSException raise:@"MantisAgent" format:@"no method"];
      [self handle:method params:[params isKindOfClass:NSDictionary.class] ? params : @{} done:done];
    });
  });
}

// All visible windows of this process, topmost first. RN Modal = a presented view controller in the same window;
// alerts / keyboard host / text effects are own windows. Coordinates: window == screen (full-screen windows).
- (NSArray<UIWindow *> *)windows {
  NSMutableArray<UIWindow *> *all = [NSMutableArray array];
  for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
    if ([s isKindOfClass:UIWindowScene.class])
      for (UIWindow *w in ((UIWindowScene *)s).windows.reverseObjectEnumerator) if (!w.isHidden) [all addObject:w];
  [all sortWithOptions:NSSortStable usingComparator:^(UIWindow *a, UIWindow *b) { return [@(b.windowLevel) compare:@(a.windowLevel)]; }];
  return all;
}

static UIView *findTagged(UIView *v, NSInteger tag) {
  if (v.tag == tag && isRN(v)) return v;
  for (UIView *c in v.subviews) { UIView *f = findTagged(c, tag); if (f) return f; }
  return nil;
}

- (UIView *)viewForTag:(NSInteger)tag {
  if (tag <= 0) return nil;
  for (UIWindow *w in self.windows) { UIView *v = findTagged(w, tag); if (v) return v; }
  return nil;
}

// like Android View.isShown: attached to a window and no hidden ancestor (alpha doesn't count, as on Android)
static BOOL shown(UIView *v) {
  if (!v.window) return NO;
  for (; v; v = v.superview) if (v.isHidden) return NO;
  return YES;
}

// UIKit hit-testing skips views with alpha < 0.01 (Android doesn't), e.g. the hidden TextInput of an OTP field
static BOOL transparent(UIView *v) {
  for (; v; v = v.superview) if (v.alpha < 0.01) return YES;
  return NO;
}

static UIView *textInputIn(UIView *v) {
  if ([v conformsToProtocol:@protocol(UITextInput)]) return v;
  for (UIView *c in v.subviews) { UIView *t = textInputIn(c); if (t) return t; }
  return nil;
}

static NSDictionary *R(CGRect r) {
  return @{@"x": @(r.origin.x), @"y": @(r.origin.y), @"width": @(r.size.width), @"height": @(r.size.height)};
}

// presentation layer = what is on screen right now, incl. native-driver / Core Animation in flight
static CGRect presentedRect(UIView *v) {
  CALayer *p = v.layer.presentationLayer ?: v.layer;
  CALayer *wl = v.window.layer;
  CGRect r = [p convertRect:p.bounds toLayer:(wl.presentationLayer ?: wl)];
  return CGRectOffset(r, v.window.frame.origin.x, v.window.frame.origin.y);
}

// Part of the screen where v can be seen: its window clipped by every scroll view ancestor (Android: viewport()).
static CGRect viewport(UIView *v) {
  CGRect clip = v.window.frame;
  for (UIView *a = v.superview; a; a = a.superview)
    if ([a isKindOfClass:UIScrollView.class]) clip = CGRectIntersection(clip, presentedRect(a));
  return clip;
}

// Visible share of the view: its rect clipped by the screen and every clipping ancestor (clipsToBounds, scroll
// views). ponytail: Detox iOS also renders the window to find views covered by siblings; this doesn't.
static double visibleRatio(UIView *v) {
  if (!v || !shown(v) || transparent(v)) return 0;
  CGRect r = presentedRect(v);
  double area = r.size.width * r.size.height;
  if (area <= 0) return 0;
  CGRect vis = CGRectIntersection(r, UIScreen.mainScreen.bounds);
  for (UIView *a = v.superview; a && !CGRectIsNull(vis); a = a.superview)
    if (a.clipsToBounds || [a isKindOfClass:UIScrollView.class]) vis = CGRectIntersection(vis, presentedRect(a));
  return CGRectIsNull(vis) ? 0 : vis.size.width * vis.size.height / area;
}

static UIScrollView *nearestScroller(UIView *v) {
  for (UIView *a = v.superview; a; a = a.superview) if ([a isKindOfClass:UIScrollView.class]) return (UIScrollView *)a;
  return nil;
}

// o clamped to the scroll view's range: a drag at the end bounces past it, which moves nothing
static CGPoint clampedOffset(UIScrollView *sv, CGPoint o) {
  UIEdgeInsets in = sv.adjustedContentInset;
  CGFloat maxX = MAX(-in.left, sv.contentSize.width + in.right - sv.bounds.size.width);
  CGFloat maxY = MAX(-in.top, sv.contentSize.height + in.bottom - sv.bounds.size.height);
  return CGPointMake(MIN(MAX(o.x, -in.left), maxX), MIN(MAX(o.y, -in.top), maxY));
}

// RN's tagged RCTScrollViewComponentView wraps the actual UIScrollView
static UIScrollView *scrollViewIn(UIView *v) {
  if ([v isKindOfClass:UIScrollView.class]) return (UIScrollView *)v;
  for (UIView *c in v.subviews) if ([c isKindOfClass:UIScrollView.class]) return (UIScrollView *)c;
  return nil;
}

static BOOL sameRect(CGRect a, CGRect b) { // any sub-point change = still moving
  return fabs(a.origin.x - b.origin.x) < 0.01 && fabs(a.origin.y - b.origin.y) < 0.01 &&
         fabs(a.size.width - b.size.width) < 0.01 && fabs(a.size.height - b.size.height) < 0.01;
}

static NSArray *tagChain(UIView *v) {
  NSMutableArray *a = [NSMutableArray array];
  for (; v; v = v.superview) if (v.tag > 0 && isRN(v)) [a addObject:@(v.tag)];
  return a;
}

// Where a real finger would land: UIKit hit-test (what RN's touch handler and UIControls use) in the topmost
// window that takes the point; the keyboard host window counts as an overlay like any other.
- (UIView *)hitView:(CGPoint)p {
  for (UIWindow *w in self.windows) {
    UIView *hit = [w hitTest:CGPointMake(p.x - w.frame.origin.x, p.y - w.frame.origin.y) withEvent:nil];
    if (hit) return hit;
  }
  return nil;
}

- (NSDictionary *)hitTest:(CGPoint)p {
  UIView *hit = [self hitView:p];
  NSString *window = NSStringFromClass(hit.window.class) ?: @"";
  NSMutableDictionary *out = [@{@"tag": @(hit.tag), @"class": NSStringFromClass(hit.class) ?: @"", @"window": window,
                                @"chain": tagChain(hit)} mutableCopy];
  if ([window containsString:@"Keyboard"] || [window containsString:@"TextEffects"]) out[@"covered"] = @"keyboard";
  return out;
}

// Android reaches(): a touch at the centre of v's visible part lands in v, in a view inside v, or in an ancestor of v (a
// text in a pressable), or in a view of the same window that, with every superview below the common ancestor, doesn't
// cover all of v (a sibling over a corner; not a QR code in a sheet over v, nor a text in a Modal: the sheet or the
// Modal's root takes the rest). ponytail: a pointerEvents box-none wrapper on that path still counts as covering.
- (BOOL)reaches:(UIView *)v at:(id *)at {
  *at = NSNull.null;
  if (!v) return NO;
  CGRect vis = CGRectIntersection(presentedRect(v), UIScreen.mainScreen.bounds);
  for (UIView *a = v.superview; a && !CGRectIsNull(vis); a = a.superview)
    if (a.clipsToBounds || [a isKindOfClass:UIScrollView.class]) vis = CGRectIntersection(vis, presentedRect(a));
  if (CGRectIsNull(vis)) return NO;
  UIView *hit = [self hitView:CGPointMake(CGRectGetMidX(vis), CGRectGetMidY(vis))];
  NSArray *chain = tagChain(hit);
  if (chain.count) *at = chain.firstObject;
  if ([chain containsObject:@(v.tag)]) return YES;
  if (chain.count && [tagChain(v) containsObject:chain.firstObject]) return YES;
  if (!hit || hit.window != v.window) return NO;
  for (UIView *a = hit; a && ![v isDescendantOfView:a]; a = a.superview)
    if (CGRectContainsRect(presentedRect(a), vis)) return NO;
  return YES;
}

// iOS counterpart of Android's "window has focus": UIKit drops touches while a view controller is being
// presented / dismissed (RN Modal), and the presented view may still move.
static NSString *transitionReason(UIWindow *w) {
  for (UIViewController *vc = w.rootViewController; vc; vc = vc.presentedViewController)
    if (vc.isBeingPresented || vc.isBeingDismissed) return @"view controller transition";
  return nil;
}

// The topmost view controller of the key window (an alert of the app's own: its UIAlertController).
- (UIViewController *)topController {
  UIViewController *top = self.windows.firstObject.rootViewController;
  for (UIWindow *w in self.windows) if (w.isKeyWindow) top = w.rootViewController;
  while (top.presentedViewController) top = top.presentedViewController;
  return top;
}

// focused: the app is active and no alert of its own is on top (a system alert makes the app inactive). state:
// UIApplicationState as Android's (active; inactive = a system alert, Control Center, Notification Center, the app
// switcher or the lock screen over it; background). keyboard: its end frame, screen points, or null.
- (NSDictionary *)focus {
  UIApplicationState st = UIApplication.sharedApplication.applicationState;
  CGRect kb = CGRectIntersection(_keyboard, UIScreen.mainScreen.bounds);
  return @{@"focused": @((BOOL)(st == UIApplicationStateActive && ![self.topController isKindOfClass:UIAlertController.class])),
           @"state": st == UIApplicationStateActive ? @"active" : st == UIApplicationStateInactive ? @"inactive" : @"background",
           @"keyboard": CGRectIsNull(kb) || kb.size.height < 1 ? NSNull.null : R(kb)};
}

static BOOL hasRN(UIView *v) {
  if (v.tag > 0 && isRN(v)) return YES;
  for (UIView *c in v.subviews) if (hasRN(c)) return YES;
  return NO;
}

// The app's own view controllers presented over its windows' roots, topmost first, as Android's overlays: type (alert =
// a UIAlertController, which RN's Alert and ActionSheetIOS are; modal = any other, RN's Modal too), react (React content
// in it: in the nodes) and rect (screen points). ponytail: a window of the app's own without a presented controller
// (a native SDK's overlay window) isn't listed.
- (NSArray *)overlays {
  NSMutableArray *out = [NSMutableArray array];
  for (UIWindow *w in self.windows) {
    NSString *cls = NSStringFromClass(w.class);
    if ([cls containsString:@"Keyboard"] || [cls containsString:@"TextEffects"]) continue;
    NSMutableArray *chain = [NSMutableArray array];
    for (UIViewController *vc = w.rootViewController.presentedViewController; vc; vc = vc.presentedViewController)
      if (vc.isViewLoaded && !vc.isBeingDismissed) [chain insertObject:vc atIndex:0];
    for (UIViewController *vc in chain)
      [out addObject:@{@"type": [vc isKindOfClass:UIAlertController.class] ? @"alert" : @"modal", @"react": @(hasRN(vc.view)),
                       @"rect": R(presentedRect(vc.view))}];
  }
  return out;
}

// Layers whose content a window drawn by layer.renderInContext lacks (Metal, OpenGL, video), screen points; w = the
// index in the screenshot's windows.
static void uncaptured(CALayer *l, NSUInteger w, NSMutableArray *out) {
  if (l.hidden || l.opacity < 0.01) return;
  static NSArray<Class> *kinds;
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    NSMutableArray *k = [NSMutableArray array];
    for (NSString *n in @[@"CAMetalLayer", @"CAEAGLLayer", @"AVPlayerLayer", @"AVSampleBufferDisplayLayer"]) if (NSClassFromString(n)) [k addObject:NSClassFromString(n)];
    kinds = k;
  });
  for (Class c in kinds)
    if ([l isKindOfClass:c]) {
      UIView *v = nil;
      for (CALayer *a = l; a && !v; a = a.superlayer) if ([a.delegate isKindOfClass:UIView.class]) v = (UIView *)a.delegate;
      CGRect r = CGRectIntersection([l convertRect:l.bounds toLayer:nil], UIScreen.mainScreen.bounds);
      while (v && !(v.tag > 0 && isRN(v))) v = v.superview;
      if (!CGRectIsNull(r)) [out addObject:@{@"rect": R(r), @"tag": v ? @(v.tag) : NSNull.null, @"window": @(w)}];
      return;
    }
  for (CALayer *c in l.sublayers) uncaptured(c, w, out);
}

// Run block after n display frames (vsync-aligned, unlike a timer); an exception in it answers the RPC (done).
- (void)afterFrames:(int)n done:(void (^)(id))done do:(void (^)(void))block {
  __block int left = n;
  __block CADisplayLink *link = [CADisplayLink displayLinkWithTarget:[MantisBlockTarget withBlock:^{
    if (--left > 0) return;
    [link invalidate];
    link = nil;
    MantisGuard(done, block);
  }] selector:@selector(fire)];
  [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  // the display link stops while the app is in the background: answer instead of never. 2 s: DetoxSync counts
  // main-queue dispatch_after up to 1.5 s as "app busy"
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    if (!link) return;
    [link invalidate];
    link = nil;
    done(MantisError(@"no display frame for 2 s (app in the background?)"));
  });
}

// Finger down at p (screen points). One gesture at a time. The returned done ends the RPC: on an error, or when the
// gesture is still down after 10 s (display link stopped: app in the background), it cancels the touch first, so UIKit
// never keeps a stale finger that turns the next tap into a two-finger gesture. 10 s: a scroll is ~10 frames, seconds
// on a starved CI machine, and it must fire before the runner's 15 s RPC timeout.
- (void (^)(id))fingerDown:(CGPoint)p done:(void (^)(id))done {
  if (_touch) [NSException raise:@"MantisAgent" format:@"another gesture is in progress (actions on one app run one at a time)"];
  NSUInteger gid = ++_gestureId;
  void (^end)(id) = ^(id r) {
    if (gid == _gestureId && _touch) [self cancelTouch];
    done(r);
  };
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    end(MantisError(@"gesture still down after 10 s, cancelled"));
  });
  @try { [self synth:UITouchPhaseBegan at:p]; } @catch (NSException *e) { end(e); @throw; }
  return end;
}

// Lifts the finger with Cancelled instead of Ended: UIKit and RN drop the gesture. Never throws.
- (void)cancelTouch {
  @try {
    CGPoint p = [_touch locationInView:nil];
    CGPoint o = _touch.window.frame.origin;
    [self synth:UITouchPhaseCancelled at:CGPointMake(p.x + o.x, p.y + o.y)];
  } @catch (NSException *ignored) {}
  _touch = nil;
}

- (void)handle:(NSString *)method params:(NSDictionary *)p done:(void (^)(id))done {
  if ([method isEqualToString:@"Layout.visibility"]) {
    // visible share per tag, for toBeInViewport and filter({ visible }); shown = in a window and not hidden
    NSMutableArray *ratios = [NSMutableArray array], *shownOut = [NSMutableArray array];
    for (id t in p[@"tags"]) {
      UIView *v = [t isKindOfClass:NSNumber.class] ? [self viewForTag:[t integerValue]] : nil;
      [ratios addObject:@(visibleRatio(v))];
      [shownOut addObject:@(v && shown(v))];
    }
    // inputs (tags): texts, each one's text as it is natively (an uncontrolled input's too), masked for the tags in secret
    // (passwords never leave the device); null = no text field there
    NSMutableDictionary *res = [@{@"ratios": ratios, @"shown": shownOut} mutableCopy];
    if ([p[@"inputs"] isKindOfClass:NSArray.class]) {
      NSSet *secret = [NSSet setWithArray:[p[@"secret"] isKindOfClass:NSArray.class] ? p[@"secret"] : @[]];
      NSMutableArray *texts = [NSMutableArray array];
      for (id t in p[@"inputs"]) {
        UIView *ti = [t isKindOfClass:NSNumber.class] ? textInputIn([self viewForTag:[t integerValue]]) : nil;
        NSString *s = [ti respondsToSelector:@selector(text)] ? [(id)ti text] : nil;
        [texts addObject:!s ? NSNull.null : [secret containsObject:t] ? (s.length ? @"••••••••" : @"") : s];
      }
      res[@"texts"] = texts;
    }
    if (![p[@"hit"] boolValue]) return done(res);
    // hit: true (App.snapshot), as on Android: per tag whether a touch at the centre of its visible part reaches it, and
    // once focused (app active, no UIAlertController on top: a system alert makes the app inactive), keyboard (frame
    // from UIKeyboardWillChangeFrame, screen points, or null) and screen size. Points = dp, density = scale. rects: each
    // tag's screen rect as drawn now (null = not shown).
    NSMutableArray *hits = [NSMutableArray array], *ats = [NSMutableArray array]; // at: tag the centre touch landed on
    NSMutableArray *rects = [NSMutableArray array];
    NSArray *tags = p[@"tags"];
    for (NSUInteger i = 0; i < tags.count; i++) {
      UIView *v = [tags[i] isKindOfClass:NSNumber.class] ? [self viewForTag:[tags[i] integerValue]] : nil;
      id at = NSNull.null;
      BOOL seen = [ratios[i] doubleValue] > 0;
      [hits addObject:seen && [self reaches:v at:&at] ? @YES : @NO];
      [ats addObject:at];
      [rects addObject:seen ? R(presentedRect(v)) : NSNull.null];
    }
    CGRect screen = UIScreen.mainScreen.bounds;
    [res addEntriesFromDictionary:self.focus];
    // appState (UIApplicationState: 0 active, 1 inactive = a system alert / Control Center / the lock screen over it, 2 background),
    // why focused is false: an alert of the app's own or the system's, or a screen that is off.
    [res addEntriesFromDictionary:@{@"hit": hits, @"at": ats, @"rects": rects, @"overlays": self.overlays,
           @"appState": @(UIApplication.sharedApplication.applicationState), @"top": NSStringFromClass(self.topController.class) ?: NSNull.null,
           @"screen": @{@"width": @(screen.size.width), @"height": @(screen.size.height), @"density": @(UIScreen.mainScreen.scale)}}];
    done(res);
  } else if ([method isEqualToString:@"Action.check"]) {
    // Actionability, native half: mounted, stable over 2 frames, in viewport (not clipped by a scroll view; delta
    // tells the runner where to scroll), no VC transition, hit-test reaches it.
    UIView *v = [self viewForTag:[p[@"tag"] integerValue]];
    NSSet *tags = [NSSet setWithArray:p[@"tags"]];
    if (!v || !shown(v)) return done(@{@"ok": @NO, @"reason": @"not mounted natively"});
    CGRect r1 = presentedRect(v);
    // 2 vsyncs: RN's native-driver display link has stepped at least once in between, whatever the callback order
    [self afterFrames:2 done:done do:^{
      if (!shown(v)) return done(@{@"ok": @NO, @"reason": @"not mounted natively"});
      CGRect r2 = presentedRect(v);
      if (!sameRect(r1, r2)) return done(@{@"ok": @NO, @"reason": @"not stable", @"r1": R(r1), @"r2": R(r2)});
      CGPoint c = CGPointMake(CGRectGetMidX(r2), CGRectGetMidY(r2));
      // at (Detox tap(point), Playwright position): that point from the view's top-left instead of its centre
      NSDictionary *at = [p[@"at"] isKindOfClass:NSDictionary.class] ? p[@"at"] : nil;
      if (at) {
        c = CGPointMake(r2.origin.x + [at[@"x"] doubleValue], r2.origin.y + [at[@"y"] doubleValue]);
        if (!CGRectContainsPoint(r2, c))
          return done(@{@"ok": @NO, @"reason": [NSString stringWithFormat:@"point (%@, %@) outside the element (%.1f x %.1f)",
                                                at[@"x"], at[@"y"], r2.size.width, r2.size.height]});
      }
      if (!CGRectContainsPoint(viewport(v), c)) {
        UIScrollView *sv = nearestScroller(v);
        CGRect svVisible = sv ? CGRectIntersection(viewport(sv), presentedRect(sv)) : CGRectNull;
        // the scroller itself off screen (nested in another one): no delta to give (CGRectNull's mid is inf)
        BOOL none = CGRectIsNull(svVisible);
        return done(@{@"ok": @NO, @"reason": @"not in viewport", @"rect": R(r2), @"delta": @(none ? 0 : c.y - CGRectGetMidY(svVisible)),
                      @"dx": @(none ? 0 : c.x - CGRectGetMidX(svVisible))});
      }
      NSString *busy = transitionReason(v.window);
      if (busy) return done(@{@"ok": @NO, @"reason": busy});
      // no finger can reach it; the runner may focus a text input directly instead (fill)
      if (transparent(v)) return done(@{@"ok": @NO, @"reason": @"transparent", @"focusable": @(textInputIn(v) != nil)});
      NSDictionary *hit = [self hitTest:c];
      BOOL receives = NO;
      for (NSNumber *t in hit[@"chain"]) if ([tags containsObject:t]) receives = YES;
      done(@{@"ok": @(receives), @"point": @{@"x": @(c.x), @"y": @(c.y)}, @"rect": R(r2), @"hit": hit,
             @"reason": receives ? [NSNull null] : [NSString stringWithFormat:@"covered by %@ (tag %@) in %@ at (%.1f, %.1f)",
                                                    hit[@"class"], hit[@"tag"], hit[@"window"], c.x, c.y]});
    }];
  } else if ([method isEqualToString:@"Input.tap"]) {
    // finger down, held 30 ms, then up. 1 frame is 8 ms at 120 Hz and iOS 26 UISwitch then misses the tap (spike:
    // 1 frame 2/6 toggles, >= 16 ms 12/12), so hold for time, not frames.
    // took: the innermost React view under the point (hit-test before the touch), null = none
    CGPoint pt = CGPointMake([p[@"x"] doubleValue], [p[@"y"] doubleValue]);
    id took = [[self hitTest:pt][@"chain"] firstObject] ?: NSNull.null;
    void (^end)(id) = [self fingerDown:pt done:done];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      MantisGuard(end, ^{
        [self synth:UITouchPhaseEnded at:pt];
        end(@{@"ok": @YES, @"took": took});
      });
    });
  } else if ([method isEqualToString:@"Input.scroll"]) {
    // Scroll = a real drag on the scroll view, same recipe as Android: down, eased moves (one per frame), finger held
    // still (moves at the end point) for > 100 ms so the release velocity is 0 (no deceleration), up.
    // dy (pt) = how far content should move up (positive = reveal content below); dx instead: left (positive = reveal
    // content on the right), for a horizontal scroll view.
    UIView *host = [self viewForTag:[p[@"tag"] integerValue]];
    UIScrollView *sv = scrollViewIn(host);
    // JS commit can be ~1 frame ahead of the native mount: not ready yet, the runner retries next frame
    if (!sv || !shown(sv)) return done(@{@"ok": @NO, @"reason": @"scroll view not mounted natively"});
    CGRect vp = CGRectIntersection(viewport(sv), presentedRect(sv));
    if (CGRectIsEmpty(vp)) return done(@{@"ok": @NO, @"reason": @"scroll view not on screen"});
    const CGFloat slop = 10; // UIPanGestureRecognizer hysteresis
    BOOL horizontal = p[@"dx"] != nil;
    double want = [p[horizontal ? @"dx" : @"dy"] doubleValue];
    // 0 would put down and up on one point: a tap on whatever is under it
    if (want == 0) return done(@{@"ok": @NO, @"reason": @"dx/dy is 0, nothing to scroll"});
    CGPoint startOffset = clampedOffset(sv, sv.contentOffset);
    double amount = MIN(fabs(want) + slop, (horizontal ? vp.size.width : vp.size.height) * 0.8) * (want < 0 ? -1 : 1);
    // the drag: a -> b through the visible centre, along the axis
    CGVector half = horizontal ? CGVectorMake(amount / 2, 0) : CGVectorMake(0, amount / 2);
    CGPoint a = CGPointMake(CGRectGetMidX(vp) + half.dx, CGRectGetMidY(vp) + half.dy);
    CGPoint b = CGPointMake(CGRectGetMidX(vp) - half.dx, CGRectGetMidY(vp) - half.dy);
    if (![tagChain([self hitView:a]) containsObject:@(host.tag)])
      return done(@{@"ok": @NO, @"reason": @"scroll view covered at start point"});
    void (^end)(id) = [self fingerDown:a done:done];
    NSUInteger gid = _gestureId;
    int moves = MAX([p[@"moves"] intValue], 0) ?: 6;
    __block int frame = 0;
    __block CFTimeInterval lastMove = CACurrentMediaTime();
    __block CADisplayLink *link = [CADisplayLink displayLinkWithTarget:[MantisBlockTarget withBlock:^{
      // cancelled (error, watchdog): stop
      if (gid != _gestureId || !_touch) {
        [link invalidate];
        link = nil;
        return;
      }
      MantisGuard(end, ^{
        frame++;
        CFTimeInterval now = CACurrentMediaTime();
        if (frame <= moves) {
          double k = 1 - (1 - (double)frame / moves) * (1 - (double)frame / moves); // ease-out
          [self synth:UITouchPhaseMoved at:CGPointMake(a.x + (b.x - a.x) * k, a.y + (b.y - a.y) * k)];
          lastMove = now;
        } else if (now - lastMove < 0.11) {
          [self synth:UITouchPhaseMoved at:b];
        } else {
          [link invalidate];
          link = nil;
          [self synth:UITouchPhaseEnded at:b];
          // 2 frames: lets the scroll events of the release reach the JS queue before the runner queries again
          // moved: NO = the drag happened but the content didn't move (at its end), the runner stops scrolling
          [self afterFrames:2 done:end do:^{
            CGPoint now = clampedOffset(sv, sv.contentOffset);
            BOOL moved = fabs(now.x - startOffset.x) >= 0.5 || fabs(now.y - startOffset.y) >= 0.5;
            // from / to: the drag's start and end point, for the runner's touch event. by: how far the content moved
            // along the axis (pt, the sign of dx / dy)
            end(@{@"ok": @YES, @"pt": @(amount), @"moved": @(moved), @"by": @(horizontal ? now.x - startOffset.x : now.y - startOffset.y),
                  @"from": @{@"x": @(a.x), @"y": @(a.y)},
                  @"to": @{@"x": @(b.x), @"y": @(b.y)}});
          }];
        }
      });
    }] selector:@selector(fire)];
    [link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
  } else if ([method isEqualToString:@"Input.scrollToEdge"]) {
    // Detox scrollTo(edge): jump the scroll view to its start/end (programmatic, like Detox's edge scroll)
    UIScrollView *sv = scrollViewIn([self viewForTag:[p[@"tag"] integerValue]]);
    if (!sv) return done(@{@"ok": @NO, @"reason": @"not a scroll view"});
    UIEdgeInsets in = sv.adjustedContentInset;
    NSString *edge = p[@"edge"];
    CGPoint o = CGPointMake(-in.left, -in.top);
    if ([edge isEqualToString:@"bottom"]) o.y = MAX(o.y, sv.contentSize.height + in.bottom - sv.bounds.size.height);
    if ([edge isEqualToString:@"right"]) o.x = MAX(o.x, sv.contentSize.width + in.right - sv.bounds.size.width);
    [sv setContentOffset:o animated:NO];
    // 2 frames, like Input.scroll: the scroll events reach the JS queue before the runner queries again
    [self afterFrames:2 done:done do:^{ done(@{@"ok": @YES}); }];
  } else if ([method isEqualToString:@"Input.typeText"]) {
    // Text through UITextInput on the first responder (the keyboard's own path: insertText:), not by setting props.
    // replace = select all first (Playwright fill).
    UIResponder *fr = MantisFirstResponder();
    if (![fr conformsToProtocol:@protocol(UITextInput)] || ![fr isKindOfClass:UIView.class])
      return done(@{@"ok": @NO, @"reason": [@"focused: " stringByAppendingString:fr ? NSStringFromClass(fr.class) : @"nothing"]});
    NSNumber *ftag = tagChain((UIView *)fr).firstObject ?: @0; // RCTUITextField sits inside the tagged component view
    NSArray *want = p[@"tags"];
    if (want && ![want containsObject:ftag])
      return done(@{@"ok": @NO, @"reason": [NSString stringWithFormat:@"focus still on tag %@", ftag]});
    id<UITextInput> ti = (id<UITextInput>)fr;
    if ([p[@"replace"] boolValue]) ti.selectedTextRange = [ti textRangeFromPosition:ti.beginningOfDocument toPosition:ti.endOfDocument];
    // key: as the keyboard types, the field's delegate first (RN: onKeyPress, maxLength; it may insert a cut version
    // itself and say NO), the text only if it agrees. insertText: alone skips the delegate.
    BOOL go = YES;
    if ([p[@"key"] boolValue]) {
      UITextRange *sel = ti.selectedTextRange;
      NSRange range = NSMakeRange([ti offsetFromPosition:ti.beginningOfDocument toPosition:sel.start], [ti offsetFromPosition:sel.start toPosition:sel.end]);
      if ([fr isKindOfClass:UITextField.class]) {
        UITextField *tf = (UITextField *)fr;
        if ([tf.delegate respondsToSelector:@selector(textField:shouldChangeCharactersInRange:replacementString:)])
          go = [tf.delegate textField:tf shouldChangeCharactersInRange:range replacementString:p[@"text"]];
      } else if ([fr isKindOfClass:UITextView.class]) {
        UITextView *tv = (UITextView *)fr;
        if ([tv.delegate respondsToSelector:@selector(textView:shouldChangeTextInRange:replacementText:)])
          go = [tv.delegate textView:tv shouldChangeTextInRange:range replacementText:p[@"text"]];
      }
    }
    if (go) [ti insertText:p[@"text"]];
    done(@{@"ok": @YES, @"focusedTag": ftag});
  } else if ([method isEqualToString:@"Input.focus"]) {
    // fill on a text input no tap can reach (see transparent): focus it the way a tap would
    UIView *t = textInputIn([self viewForTag:[p[@"tag"] integerValue]]);
    done(@{@"ok": @([t becomeFirstResponder])});
  } else if ([method isEqualToString:@"Page.screenshot"]) {
    // The app's own windows, bottom-up, as PNG base64: a screenshot without XCTest. No system UI: status bar, alerts,
    // the Control Center are not the app's. scale: px per point (default 1).
    // A window drawViewHierarchy cannot draw (it returns NO; seen as black frames on a physical iPhone) is drawn by
    // layer.renderInContext instead: works off screen, but misdraws transformed text (tab bar labels) and has no
    // blur/video/Metal content. render: renderInContext only. `fallbacks`: windows drawn that way; `surfaces`: their Metal,
    // OpenGL and video layers (not in the picture). focused, state, keyboard (not in the picture): as of the start.
    CGRect screen = UIScreen.mainScreen.bounds;
    UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
    f.scale = [p[@"scale"] doubleValue] > 0 ? [p[@"scale"] doubleValue] : 1;
    f.opaque = YES;
    BOOL render = [p[@"render"] boolValue], after = [p[@"afterUpdates"] boolValue];
    __block int fallbacks = 0;
    NSMutableArray *drawn = [NSMutableArray array], *surfaces = [NSMutableArray array];
    NSDictionary *focus = self.focus;
    UIImage *img = [[[UIGraphicsImageRenderer alloc] initWithSize:screen.size format:f] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
      [UIColor.blackColor setFill];
      [ctx fillRect:screen];
      for (UIWindow *w in self.windows.reverseObjectEnumerator) {
        // The keyboard's windows (UIRemoteKeyboardWindow, UITextEffectsWindow) stay after the first text entry and draw
        // as an opaque black screen: the keyboard is another process. ponytail: no keyboard on the picture.
        NSString *cls = NSStringFromClass(w.class);
        if ([cls containsString:@"Keyboard"] || [cls containsString:@"TextEffects"]) continue;
        [drawn addObject:cls];
        if (!render && [w drawViewHierarchyInRect:w.frame afterScreenUpdates:after]) continue;
        if (!render) fallbacks++;
        uncaptured(w.layer, drawn.count - 1, surfaces);
        CGContextSaveGState(ctx.CGContext);
        CGContextTranslateCTM(ctx.CGContext, w.frame.origin.x, w.frame.origin.y);
        [w.layer renderInContext:ctx.CGContext];
        CGContextRestoreGState(ctx.CGContext);
      }
    }];
    NSMutableDictionary *res = [focus mutableCopy];
    [res addEntriesFromDictionary:@{@"ok": @YES, @"fallbacks": @(fallbacks), @"windows": drawn, @"surfaces": surfaces,
                                    @"png": [UIImagePNGRepresentation(img) base64EncodedStringWithOptions:0]}];
    done(res);
  } else if ([method isEqualToString:@"Input.back"]) {
    // The back button, in-process, as Input.back on Android: pops the topmost navigation controller that can go back (a
    // native stack: the pop its back button or edge swipe does). iOS has no system back: a JS stack (@react-navigation/stack)
    // or a presented RN Modal has no such controller (ok: false). An alert of the app's own on top: its cancel action.
    // ok: false also when the app is not active (a system alert over it) or the keyboard is up; the caller does it
    // another way then. alert: true = the alert only (ok: false "no alert" when there is none; no pop).
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive)
      return done(@{@"ok": @NO, @"reason": @"app not active (a system alert or another app in front)"});
    CGRect kb = CGRectIntersection(_keyboard, UIScreen.mainScreen.bounds);
    if (!CGRectIsNull(kb) && kb.size.height >= 1) return done(@{@"ok": @NO, @"reason": @"keyboard on screen"});
    UIViewController *top = self.topController;
    if ([p[@"alert"] boolValue] && ![top isKindOfClass:UIAlertController.class]) return done(@{@"ok": @NO, @"reason": @"no alert"});
    if ([top isKindOfClass:UIAlertController.class]) {
      // An alert of the app's own (RN's Alert: a UIAlertController presented in a window of its own, made key; a system
      // alert makes the app inactive, above). Back runs its cancel-style action, as back cancels a cancelable AlertDialog
      // on Android; without one it does nothing, as on a dialog that is not cancelable. As a tap on it would: dismissed,
      // then the action's handler (private, KVC; RN's sends the button to JS and hides the window). Answers after the
      // handler ran, so the runner's settle sees what it sent to JS.
      UIAlertController *alert = (UIAlertController *)top;
      UIAlertAction *cancel = nil;
      for (UIAlertAction *a in alert.actions) if (a.style == UIAlertActionStyleCancel) cancel = a;
      if (!cancel) return done(@{@"ok": @NO, @"reason": @"an alert of the app without a cancel button"});
      if (alert.isBeingDismissed) return done(@{@"ok": @NO, @"reason": @"the alert is being dismissed"});
      if (![cancel respondsToSelector:NSSelectorFromString(@"handler")])
        return done(@{@"ok": @NO, @"reason": @"UIAlertAction has no handler (UIKit changed)"});
      void (^handler)(UIAlertAction *) = [cancel valueForKey:@"handler"];
      void (^back)(void) = ^{
        // a second back queued during the same presentation: its dismiss would be dropped and never answer
        if (alert.isBeingDismissed || !alert.presentingViewController)
          return done(@{@"ok": @NO, @"reason": @"the alert is being dismissed"});
        [alert dismissViewControllerAnimated:YES completion:^{
          if (handler) handler(cancel);
          done(@{@"ok": @YES, @"via": @"alert", @"action": cancel.title ?: NSNull.null});
        }];
      };
      // still coming in (focused turns false as it starts): once it is in, a dismiss during the presentation is dropped.
      // Not queued (NO: the completion may never run): now.
      id<UIViewControllerTransitionCoordinator> tc = alert.transitionCoordinator;
      if (!tc || ![tc animateAlongsideTransition:nil completion:^(id c) { back(); }]) back();
      return;
    }
    UINavigationController *nav = backStack(top);
    if (!nav) return done(@{@"ok": @NO, @"reason": @"no native navigation stack to pop"});
    // a pop during a push or pop leaves the stack and its bar out of step; ok: false, back again once it is over
    if (nav.transitionCoordinator) return done(@{@"ok": @NO, @"reason": @"a navigation transition is in progress"});
    [nav popViewControllerAnimated:YES];
    done(@{@"ok": @YES, @"via": @"navigation", @"controller": NSStringFromClass(nav.class)});
  } else if ([method isEqualToString:@"Agent.ping"]) {
    // Draw clock for the runner's idle wait, as on Android: idleMs = ms since something in the app's windows last
    // changed on screen, draws = how many changes so far. busy, for the runner's error: the animation still running,
    // else the last change (its view's class and React tag, the setter). net: image loads in flight (mantisImages), as
    // the JS agent's requests: ms, url, image: true.
    CFTimeInterval now = CACurrentMediaTime();
    mantisHookImages(); // not yet: React loaded later still
    NSMutableArray *net = [NSMutableArray new];
    @synchronized (mantisImages) {
      for (NSNumber *k in mantisImages.allKeys)
        if (!mantisImages[k].loader) [mantisImages removeObjectForKey:k];
      NSArray *loads = [mantisImages.allValues sortedArrayUsingComparator:^(MantisImageLoad *a, MantisImageLoad *b) {
        return a.at < b.at ? NSOrderedAscending : a.at > b.at ? NSOrderedDescending : NSOrderedSame;
      }];
      for (MantisImageLoad *i in loads) {
        if (net.count == 100) break;
        [net addObject:@{@"ms": @(round((now - i.at) * 1000)), @"url": i.url, @"image": @YES}];
      }
    }
    NSString *busy;
    for (CALayer *l in mantisAnims.keyEnumerator.allObjects) {
      NSMutableDictionary<NSString *, NSNumber *> *ends = [mantisAnims objectForKey:l];
      for (NSString *k in ends.allKeys) {
        CFTimeInterval end = ends[k].doubleValue;
        // still on the layer; one added without a key can't be looked up (a loop's dropped, a finite one trusted)
        BOOL there = k.length ? [l animationForKey:k] != nil : !isinf(end);
        if (end <= now) mantisAnimEnd = MAX(mantisAnimEnd, end);
        else if (there && mantisShown(l, isinf(end))) {
          busy = busy ?: [NSString stringWithFormat:@"%@ animating %@%s", NSStringFromClass([((id)l.delegate ?: l) class]), k,
                          isinf(end) ? " in a loop" : ""];
          continue;
        } else if (there && isinf(end)) continue; // a loop out of sight may come back
        [ends removeObjectForKey:k];
      }
      if (!ends.count) [mantisAnims removeObjectForKey:l];
    }
    CFTimeInterval last = busy ? now : MAX(mantisChangedAt, mantisAnimEnd);
    busy = busy ?: [NSString stringWithFormat:@"%@ tag %ld %s", mantisChangedClass, (long)mantisChangedTag, mantisChangedHow];
    done(@{@"draws": @(mantisChanges), @"idleMs": @((now - last) * 1000), @"busy": busy, @"net": net});
  } else if ([method isEqualToString:@"Input.hideKeyboard"]) {
    // what a user does when the keyboard covers the next target (Detox's replaceText never opens it)
    done(@{@"ok": @([UIApplication.sharedApplication sendAction:@selector(resignFirstResponder) to:nil from:nil forEvent:nil])});
  } else {
    [NSException raise:@"MantisAgent" format:@"unknown method %@", method];
  }
}

@end

// In-process touch synthesis, KIF/EarlGrey style: UITouch + IOHIDEvent built by hand, pushed through
// -[UIApplication sendEvent:] so UIKit gesture recognizers (RN touch handler, RNGH) see a normal touch.
typedef struct __IOHIDEvent *IOHIDEventRef;
static IOHIDEventRef (*CreateHand)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, Boolean, Boolean, uint32_t);
static IOHIDEventRef (*CreateFinger)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t, double, double, double, double, double, double, double, double, double, double, Boolean, Boolean, uint32_t);
static void (*AppendEvent)(IOHIDEventRef, IOHIDEventRef, uint32_t);
static void (*SetInt)(IOHIDEventRef, uint32_t, long, uint32_t);

@interface UITouch (MantisPrivate)
- (void)setWindow:(UIWindow *)w;
- (void)setView:(UIView *)v;
- (void)setPhase:(UITouchPhase)p;
- (void)setTapCount:(NSUInteger)n;
- (void)setTimestamp:(NSTimeInterval)t;
- (void)_setLocationInWindow:(CGPoint)p resetPrevious:(BOOL)r;
- (void)_setIsFirstTouchForView:(BOOL)b;
- (void)_setHidEvent:(IOHIDEventRef)e;
- (void)_setPathIndex:(NSInteger)i;
- (void)_setPathIdentity:(NSInteger)i;
@end
@interface UIApplication (MantisPrivate)
- (UIEvent *)_touchesEvent;
@end
@interface UIEvent (MantisPrivate)
- (void)_clearTouches;
- (void)_addTouch:(UITouch *)t forDelayedDelivery:(BOOL)d;
- (void)_setHIDEvent:(IOHIDEventRef)e;
@end

enum { kDigitizerHand = 3, kEvRange = 1, kEvTouch = 2, kEvPosition = 4, kFieldDisplayIntegrated = (11 << 16) | 25 };

static IOHIDEventRef mantisHIDEvent(CGPoint p, UITouchPhase phase) {
  if (!CreateHand) {
    CreateHand = dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerEvent");
    CreateFinger = dlsym(RTLD_DEFAULT, "IOHIDEventCreateDigitizerFingerEventWithQuality");
    AppendEvent = dlsym(RTLD_DEFAULT, "IOHIDEventAppendEvent");
    SetInt = dlsym(RTLD_DEFAULT, "IOHIDEventSetIntegerValueWithOptions");
  }
  if (!CreateHand || !CreateFinger || !AppendEvent || !SetInt)
    [NSException raise:@"MantisAgent" format:@"touch synthesis unavailable: IOHIDEvent symbols missing on this iOS version"];
  uint64_t now = mach_absolute_time();
  Boolean touching = phase != UITouchPhaseEnded && phase != UITouchPhaseCancelled;
  IOHIDEventRef hand = CreateHand(kCFAllocatorDefault, now, kDigitizerHand, 0, 0, kEvTouch, 0, 0, 0, 0, 0, 0, 0, true, 0);
  SetInt(hand, kFieldDisplayIntegrated, 1, 0xF0000000);
  IOHIDEventRef finger = CreateFinger(kCFAllocatorDefault, now, 1, 2, phase == UITouchPhaseMoved ? kEvPosition : (kEvRange | kEvTouch),
                                      p.x, p.y, 0, 0, 0, 5, 5, 1, 1, 1, touching, touching, 0);
  SetInt(finger, kFieldDisplayIntegrated, 1, 0xF0000000);
  AppendEvent(hand, finger, 0);
  CFRelease(finger);
  return hand;
}

@implementation MantisAgent (Synth)
// p in screen points; the touch belongs to the topmost window that takes it at began (Modal, alert, ...).
// One finger: Began starts a gesture, Ended / Cancelled finishes it; anything out of order is an error, not a touch
// sent to a stale view or window. On an exception _touch stays set, so fingerDown's done cancels it (UIKit may have
// the touch already).
- (void)synth:(UITouchPhase)phase at:(CGPoint)sp {
  BOOL began = phase == UITouchPhaseBegan;
  if (began && _touch) [NSException raise:@"MantisAgent" format:@"another gesture is in progress"];
  if (!began && !_touch) [NSException raise:@"MantisAgent" format:@"no gesture in progress"];
  if (began) {
    UIView *hit = [self hitView:sp];
    if (!hit) [NSException raise:@"MantisAgent" format:@"no window takes a touch at (%.1f, %.1f)", sp.x, sp.y];
    UIWindow *w = hit.window;
    CGPoint p = CGPointMake(sp.x - w.frame.origin.x, sp.y - w.frame.origin.y);
    _touch = [UITouch new];
    [_touch setTapCount:1];
    [_touch setWindow:w];
    [_touch _setLocationInWindow:p resetPrevious:YES];
    [_touch setView:hit];
    [_touch _setIsFirstTouchForView:YES];
    [_touch _setPathIndex:1];
    [_touch _setPathIdentity:2];
  } else {
    [_touch _setLocationInWindow:CGPointMake(sp.x - _touch.window.frame.origin.x, sp.y - _touch.window.frame.origin.y) resetPrevious:NO];
  }
  CGPoint p = [_touch locationInView:nil];
  [_touch setPhase:phase];
  [_touch setTimestamp:NSProcessInfo.processInfo.systemUptime];
  IOHIDEventRef hid = mantisHIDEvent(p, phase);
  [_touch _setHidEvent:hid];
  UIEvent *e = [UIApplication.sharedApplication _touchesEvent];
  [e _clearTouches];
  [e _setHIDEvent:hid];
  [e _addTouch:_touch forDelayedDelivery:NO];
  CFRelease(hid);
  [UIApplication.sharedApplication sendEvent:e];
  if (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled) _touch = nil; // don't keep the view / window alive
}
@end
#endif

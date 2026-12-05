// Mantis JS agent. Must run before the React renderer loads, so the renderer finds our __REACT_DEVTOOLS_GLOBAL_HOOK__:
// withMantis() (metro.js) adds it to E2E bundles, or import "@codelionapps/mantis/agent" as the first line of index.js.
// Passive until the runner (src/runner) listens.
"use strict";

const roots = new Set();
let commitId = 0;
let commitAt = Date.now(); // of the last commit (agent start before the first), for Agent.ping's idleMs

const prev = global.__REACT_DEVTOOLS_GLOBAL_HOOK__;
if (prev) {
  // dev: another hook exists already, chain into it
  const onCommit = prev.onCommitFiberRoot && prev.onCommitFiberRoot.bind(prev);
  prev.onCommitFiberRoot = (id, root, ...rest) => {
    handleCommit(root);
    return onCommit && onCommit(id, root, ...rest);
  };
} else {
  global.__REACT_DEVTOOLS_GLOBAL_HOOK__ = {
    supportsFiber: true,
    renderers: new Map(),
    inject(internals) {
      const id = this.renderers.size + 1;
      this.renderers.set(id, internals);
      return id;
    },
    onCommitFiberRoot(_id, root) {
      handleCommit(root);
    },
    onCommitFiberUnmount() {},
    onPostCommitFiberRoot() {},
    checkDCE() {},
  };
}

function handleCommit(root) {
  if (
    root.current &&
    root.current.memoizedState &&
    root.current.memoizedState.element == null
  )
    roots.delete(root);
  else roots.add(root);
  commitId++;
  commitAt = Date.now();
  send({ method: "Tree.committed", params: { commitId } });
}

// ---------- tree / query ----------
const HostComponent = 5;
const HostText = 6;

const isInput = (f) => f.type.includes("TextInput");
// A password or one-time code: never sent to the runner (MANTIS_TRACE logs results). Also with secureTextEntry off
// (a "show password" toggle), by what the input is for.
const SECRET = /password|otp|one-?time/i;
const isSecret = (f) => {
  const p = f.memoizedProps || {};
  return isInput(f) && (!!p.secureTextEntry || SECRET.test(p.textContentType ?? "") || SECRET.test(p.autoComplete ?? ""));
};

// a secret input's children (RN wraps them in a Text) are skipped, here and in hostFibers
function hostChildrenText(fiber) {
  let out = "";
  for (let c = fiber.child; c; c = c.sibling) {
    if (c.tag === HostText) out += c.memoizedProps;
    else if (!(c.tag === HostComponent && isSecret(c))) out += hostChildrenText(c);
  }
  return out;
}

// nativeID -> host fibers, once per commit (labelledBy targets)
let idsOf = { commitId: -1, map: null };
function nativeIds() {
  if (idsOf.commitId === commitId) return idsOf.map;
  const map = new Map();
  for (const root of roots)
    for (const [f] of hostFibers(root.current.child, [])) {
      const id = (f.memoizedProps || {}).nativeID;
      if (id != null) map.set(id, [...(map.get(id) || []), f]);
    }
  idsOf = { commitId, map };
  return map;
}

// of several views with one nativeID (a screen pushed twice, list rows): the one sharing the deepest ancestor with fiber
function nearest(fiber, candidates) {
  if (candidates.length === 1) return candidates[0];
  const up = new Map();
  for (let a = fiber, d = 0; a; a = a.return, d++) up.set(a, d);
  let best = null;
  let bestD = Infinity;
  for (const c of candidates)
    for (let a = c; a; a = a.return)
      if (up.has(a)) {
        if (up.get(a) < bestD) (best = c), (bestD = up.get(a));
        break;
      }
  return best ?? candidates[0];
}

// aria-label / accessibilityLabel, else the text of the views aria-labelledby / accessibilityLabelledBy point to (their
// nativeID; RN takes a string or an array, aria-labelledby comma-separated)
function labelOf(fiber) {
  const p = fiber.memoizedProps || {};
  const own = p["aria-label"] ?? p.accessibilityLabel;
  const by = p["aria-labelledby"] ?? p.accessibilityLabelledBy;
  if (own != null || by == null) return own ?? null;
  const ids = Array.isArray(by) ? by : String(by).split(/\s*,\s*/);
  const texts = [];
  for (const id of ids) {
    const found = nativeIds().get(id);
    if (found) texts.push(hostChildrenText(nearest(fiber, found)));
  }
  return texts.length ? texts.join(" ") : null;
}

function accessibleName(fiber) {
  return labelOf(fiber) ?? hostChildrenText(fiber);
}

function roleOf(p) {
  return p.role ?? p.accessibilityRole;
}

function disabledOf(p) {
  const s = p.accessibilityState || {};
  return !!(
    s.disabled ||
    p["aria-disabled"] ||
    p.disabled ||
    p.editable === false
  );
}

function matchText(actual, expected) {
  if (expected == null) return true;
  if (typeof actual !== "string") return false;
  if (expected.regex)
    return new RegExp(expected.regex, expected.flags).test(actual);
  return actual.trim() === expected;
}

function matchesSelf(fiber, sel) {
  const p = fiber.memoizedProps || {};
  if (sel.tag != null) return nativeTagOf(fiber) === sel.tag;
  if (sel.testId != null) return p.testID === sel.testId;
  if (sel.role != null)
    return roleOf(p) === sel.role && matchText(accessibleName(fiber), sel.name);
  if (sel.label != null) return matchText(labelOf(fiber), sel.label);
  if (sel.placeholder != null) return isInput(fiber) && matchText(p.placeholder, sel.placeholder);
  if (sel.text != null) {
    if (fiber.type === "RCTText") return matchText(hostChildrenText(fiber), sel.text);
    if (!sel.labels || !labelAsText(fiber, sel.text)) return false;
    // an icon inside a labelled button, both labelled the same: the button only
    for (let a = fiber.return; a; a = a.return) if (a.tag === HostComponent && labelAsText(a, sel.text)) return false;
    return true;
  }
  return false;
}

// getByText (not Detox by.text): a view with its own label and no text inside (icon button, labelled image or SVG)
// matches by its label
function labelAsText(fiber, text) {
  const p = fiber.memoizedProps || {};
  const label = p["aria-label"] ?? p.accessibilityLabel;
  return label != null && !isInput(fiber) && !hostChildrenText(fiber) && matchText(label, text);
}

// `within` = some host ancestor matches that selector (Detox withAncestor, Playwright locator chaining); nests.
function matches(fiber, ancestors, sel) {
  if (!matchesSelf(fiber, sel)) return false;
  if (!sel.within) return true;
  for (let i = ancestors.length - 1; i >= 0; i--) {
    if (matches(ancestors[i], ancestors.slice(0, i), sel.within)) return true;
  }
  return false;
}

function* hostFibers(fiber, ancestors) {
  for (let f = fiber; f; f = f.sibling) {
    if (f.tag === HostComponent) {
      yield [f, ancestors];
      if (!isSecret(f)) yield* hostFibers(f.child, [...ancestors, f]);
    } else {
      yield* hostFibers(f.child, ancestors);
    }
  }
}

// RN's JS ScrollView captures the next touch while it is "animating" (momentum, or < 16 ms after momentum end),
// so a tap on its content would only stop the scroll. Part of "receives events", invisible to the native hit-test.
function scrollerAnimating(fiber) {
  for (let a = fiber.return; a; a = a.return) {
    const s = a.stateNode;
    if (s && typeof s._isAnimating === "function" && s._isAnimating())
      return true;
  }
  return false;
}

function nativeTagOf(fiber) {
  return fiber.stateNode && fiber.stateNode.canonical
    ? fiber.stateNode.canonical.nativeTag
    : null;
}

function descendantTags(fiber) {
  const tags = [];
  for (const [f] of hostFibers(fiber.child, [])) tags.push(nativeTagOf(f));
  return tags;
}

let ReactFabric;
function loadFabric() {
  if (!ReactFabric) {
    const m = require("react-native/Libraries/Renderer/shims/ReactFabric");
    ReactFabric = m.default || m;
  }
  return ReactFabric;
}
function rectOf(fiber) {
  const el = loadFabric().getPublicInstanceFromInternalInstanceHandle(fiber);
  // DOM Node APIs on refs (ReactNativeElement); older RN versions hand out an instance without them
  if (typeof el?.getBoundingClientRect !== "function")
    throw new Error(
      "this React Native version has no getBoundingClientRect on host instances (DOM Node APIs); Mantis is tested on RN 0.88",
    );
  const r = el.getBoundingClientRect();
  return { x: r.x, y: r.y, width: r.width, height: r.height };
}

// ScrollView's hosts: RCTScrollView (iOS: both axes, `horizontal` prop), Android's horizontal one has its own name.
// FlatList, SectionList and FlashList (v2: JS only) render a ScrollView, so they are these too.
const isScroller = (f) => f.type === "RCTScrollView" || f.type === "AndroidHorizontalScrollView";
const isHorizontal = (f) => f.type === "AndroidHorizontalScrollView" || (f.memoizedProps || {}).horizontal === true;

function query(sel) {
  const nodes = [];
  for (const root of roots) {
    for (const [f, ancestors] of hostFibers(root.current.child, [])) {
      if (!matches(f, ancestors, sel)) continue;
      const rect = rectOf(f);
      // Playwright semantics: non-empty box. Viewport/overlap is the native side's job
      // (JS rect lags native-driver transforms).
      const visible = rect.width > 0 && rect.height > 0;
      // RN: only the element's own state; a disabled parent (e.g. a non-pressable card) doesn't block children
      const enabled = !disabledOf(f.memoizedProps || {});
      // scroll containers, outermost first, so the runner can scroll the element into view along each one's axis
      const scrolls = ancestors.filter(isScroller).map((a) => ({
        tag: nativeTagOf(a),
        rect: rectOf(a),
        horizontal: isHorizontal(a),
      }));
      nodes.push({
        scrolls,
        busy: scrolls.length && scrollerAnimating(f) ? "scroll view animating" : null,
        tag: nativeTagOf(f),
        type: f.type,
        name: accessibleName(f),
        text: hostChildrenText(f),
        rect,
        visible,
        enabled,
        state: (f.memoizedProps || {}).accessibilityState,
        tags: [nativeTagOf(f), ...descendantTags(f)],
      });
    }
  }
  return { commitId, count: nodes.length, nodes };
}

// Whole-screen snapshot for an LLM driver: one pass over the fibers, host nodes worth showing (text,
// testID, label, role, text input, touch handler, scroll view, WebView: a page the tree doesn't show). parent = index
// of the nearest included host ancestor. rect = getBoundingClientRect: dp from the React root's origin (= screen dp
// for an edge-to-edge root). Empty boxes and boxes fully outside the screen are dropped; what's covered or on screens below is the native
// half's job (App.snapshot joins both). ponytail: a <Text> is one node, links nested in it aren't listed.
// <Modal>'s host: "ModalHostView" (its codegen name, Fabric), "RCTModalHostView" before RN dropped the Paper name
const isModal = (f) => f.type === "ModalHostView" || f.type === "RCTModalHostView";
const PRESS_PROPS = ["onPress", "onClick", "onLongPress", "onStartShouldSetResponder", "onResponderRelease"];
const PRESS_ROLES = ["button", "link", "tab", "switch", "checkbox", "menuitem"];
// react-native-gesture-handler's GestureDetector attaches its recognizers natively, by view tag: the view it wraps has
// no handler props. Its gesture prop says what it recognizes: v2 API (Gesture.Tap(), Gesture.Race(...)) toGestureArray()
// with handlerName, v3 hooks (useTapGesture) type, composed ones (useCompetingGestures...) gestures. Pans don't count.
const TAP_GESTURES = ["TapGestureHandler", "LongPressGestureHandler"];
const gestureNames = (g) =>
  typeof g?.toGestureArray === "function" ? g.toGestureArray().map((x) => x.handlerName)
  : Array.isArray(g?.gestures) ? g.gestures.flatMap(gestureNames)
  : [g?.type];
// someone else's gesture prop may throw (a getter, a Proxy): not a detector then, the snapshot goes on
const tapDetector = (p) => {
  try {
    return p.gesture != null && typeof p.gesture === "object" && gestureNames(p.gesture).some((n) => TAP_GESTURES.includes(n));
  } catch (e) {
    return false;
  }
};
// v3's detector is a host view of its own (box-none) around the wrapped one
const DETECTOR = "RNGestureHandlerDetector";
function snapshot() {
  const screen = require("react-native").Dimensions.get("screen");
  const nodes = [];
  // returns the subtree's host text, so accessibleName's fallback costs nothing extra.
  // tap: inside a tap GestureDetector, the next host view below is its target
  const walk = (fiber, parent, tap) => {
    let text = "";
    for (let f = fiber; f; f = f.sibling) {
      if (f.tag === HostText) {
        text += f.memoizedProps;
        continue;
      }
      if (f.tag !== HostComponent) {
        text += walk(f.child, parent, tap || tapDetector(f.memoizedProps || {}));
        continue;
      }
      const p = f.memoizedProps || {};
      const isText = f.type === "RCTText";
      const own = isText ? hostChildrenText(f) : null;
      const input = isInput(f);
      const label = labelOf(f);
      const role = roleOf(p);
      const detector = f.type === DETECTOR;
      // gesture-handler buttons keep their handlers in RNGH, not in the host's props; so do GestureDetector's views
      const pressable =
        f.type === "RNGestureHandlerButton" || (tap && !detector) || PRESS_PROPS.some((k) => typeof p[k] === "function") ||
        PRESS_ROLES.includes(role) || (p.accessible === true && typeof p.onAccessibilityTap === "function");
      // scrollEnabled false: no finger scrolls it
      const scroll = isScroller(f) && p.scrollEnabled !== false;
      const web = /webview/i.test(f.type);
      let i = -1;
      // a Modal's host sits where <Modal> is in the tree, not where its window is: only its content counts
      if (!isModal(f) && (own || p.testID != null || label != null || role != null || input || pressable || scroll || web)) {
        const rect = rectOf(f);
        const onScreen =
          rect.width > 0 && rect.height > 0 && rect.x < screen.width && rect.y < screen.height &&
          rect.x + rect.width > 0 && rect.y + rect.height > 0;
        if (onScreen) {
          const s = p.accessibilityState || {};
          i = nodes.push({
            tag: nativeTagOf(f),
            parent,
            type: f.type,
            testID: p.testID ?? null,
            label: label ?? null,
            name: null, // below, once the subtree's text is known
            text: own,
            role: role ?? null,
            // a controlled input's value (TextInput passes its props on); an uncontrolled one's text lives natively:
            // null, not its defaultValue. Never a password or code: a mask when there is one.
            // the runner takes the native text instead when the native agent reports it (uncontrolled ones too)
            value: !input || typeof p.value !== "string" ? null : isSecret(f) && p.value ? "••••••••" : p.value,
            secret: isSecret(f),
            placeholder: input ? (p.placeholder ?? null) : null,
            editable: input && p.editable !== false,
            pressable,
            enabled: !disabledOf(p),
            selected: s.selected ?? p["aria-selected"] ?? null,
            checked: s.checked ?? p["aria-checked"] ?? null,
            scroll,
            horizontal: scroll && isHorizontal(f),
            rect,
          }) - 1;
        }
      }
      const sub = isText ? own : isSecret(f) ? "" : walk(f.child, i < 0 ? parent : i, tap && detector);
      if (i >= 0) nodes[i].name = label ?? sub;
      text += sub;
    }
    return text;
  };
  for (const root of roots) walk(root.current.child, -1);
  return { commitId, nodes };
}

// ---------- touches ----------
// RN drops a touch whose target view React already replaced by the time the (busy) JS thread gets to it, e.g. a
// re-render with late session data right as the tap lands. Report each touch start and whether its target was
// still mounted, so the runner taps again only then. RawEventEmitter sees events before React handles them.
let touchSeq = 0;
function isMounted(tag) {
  for (const root of roots)
    for (const [f] of hostFibers(root.current.child, []))
      if (nativeTagOf(f) === tag) return true;
  return false;
}
let unsupported = null; // why this RN version can't be driven, reported in hello
try {
  require("react-native/Libraries/Core/RawEventEmitter").default.addListener(
    "topTouchStart",
    (e) =>
      send({
        method: "Input.touchStart",
        params: { seq: ++touchSeq, mounted: isMounted(e.nativeEvent.target) },
      }),
  );
} catch (e) {
  unsupported = "RawEventEmitter: " + e.message;
}

// RN internals the agent relies on (no public API exists for them). One missing = a React Native version Mantis
// doesn't support: the runner fails with this instead of finding 0 nodes forever. Checked after the entry module
// ran (the renderer is loaded by then).
function checkInternals() {
  if (unsupported) return unsupported;
  try {
    if (typeof loadFabric().getPublicInstanceFromInternalInstanceHandle !== "function")
      return "ReactFabric.getPublicInstanceFromInternalInstanceHandle missing";
  } catch (e) {
    return "ReactFabric: " + e.message;
  }
  return null;
}

// ---------- network ----------
// Requests in flight, for the runner's idle wait: a screen whose data is still on the way is not done. XMLHttpRequest
// (RN's fetch is built on it) and WebSockets (below); native SDKs (images, Firestore, analytics) aren't counted. RN
// dispatches loadend after load, error, timeout and abort alike.
const inFlight = new Map(); // xhr -> { at, url }
try {
  const XHR = global.XMLHttpRequest.prototype;
  const { open, send: xhrSend } = XHR;
  XHR.open = function (method, url, ...rest) {
    this.__mantisUrl = String(url).split("?")[0]; // no query: tokens live there
    return open.call(this, method, url, ...rest);
  };
  XHR.send = function (...args) {
    inFlight.set(this, { at: Date.now(), url: this.__mantisUrl });
    this.addEventListener("loadend", () => inFlight.delete(this));
    try {
      return xhrSend.apply(this, args);
    } catch (e) {
      inFlight.delete(this);
      throw e;
    }
  };
} catch (e) {}

// The app's WebSockets: one still connecting, and one that sent a message and got nothing back since (a request whose
// reply comes as a message), are in flight. A send within 16 ms of a message on that socket answers the server (a pong
// from the ping's handler) and isn't counted. An open socket that waits for nothing isn't either. The agent's own
// socket is of the original class (BaseWebSocket).
const BaseWebSocket = global.WebSocket;
const sockets = new Map(); // socket -> { at, url, got, sent }
try {
  global.WebSocket = class WebSocket extends BaseWebSocket {
    constructor(url, ...rest) {
      super(url, ...rest);
      const s = { at: Date.now(), url: String(url).split("?")[0], got: 0, sent: 0 };
      sockets.set(this, s);
      this.addEventListener("message", () => {
        s.got = Date.now();
        s.sent = 0;
      });
      this.addEventListener("close", () => sockets.delete(this));
    }
    send(data) {
      const r = super.send(data);
      const s = sockets.get(this);
      if (s && !s.sent && Date.now() - s.got > 16) s.sent = Date.now();
      return r;
    }
  };
} catch (e) {}

// ---------- timers ----------
// Pending JS timers, for the runner's idle wait: a setTimeout the tap set (navigate in 800 ms) is work about to land.
// kind: timeout, interval or frame (requestAnimationFrame); ms: the delay. Timers are grouped by kind and delay bucket
// (half octaves: 990 and 1000 ms are one, 300 and 600 ms aren't); fires: how often the bucket fired in a row, each
// within a few periods of the previous one; sinceLastFire: ms since it last fired (null: never). recurring: an
// interval, or a timer whose bucket fired at least twice in a row: a poll, a countdown, a re-armed or await-sleep
// loop, a requestAnimationFrame loop. It never ends, so it doesn't hold the wait.
// ponytail: by kind and delay, not by call site (a stack per timer costs too much). So the first two rounds of a loop
// count as one-off, and unrelated timers of one bucket firing in a row (every 0 ms timer, every frame) count as
// recurring.
const timers = new Map(); // id -> { kind, ms, at, bucket }
const buckets = new Map(); // kind + delay bucket -> { fires, last, held } (bounded: ~40 buckets a kind)
// held: when a timer of the bucket that did hold the wait last fired: what it started (a native animation after
// Animated's delay) may take a frame or two to show, so the runner counts it as activity, like a commit
const MAX_PINGED = 100; // ponytail: the ping lists at most this many (short ones first); an app with more drops the rest
const bucketOf = (kind, ms) => kind + Math.round(Math.log2(ms + 16) * 2);
const setTimeoutOrig = global.setTimeout;
function track(set, clear, kind) {
  const orig = global[set];
  const origClear = global[clear];
  if (typeof orig !== "function" || typeof origClear !== "function") return;
  global[set] = function (cb, ms, ...args) {
    if (typeof cb !== "function") return orig.call(this, cb, ms, ...args);
    const delay = kind === "frame" ? 0 : Math.max(0, Number(ms) || 0);
    const t = { kind, ms: delay, at: Date.now(), bucket: bucketOf(kind, delay) };
    t.once = kind !== "interval" && !recurring(t.bucket, t.at);
    function run(...a) {
      const now = Date.now();
      const b = buckets.get(t.bucket);
      // in a row: the previous fire of the bucket within 4 periods (and a second) of this one
      const next = b && now - b.last <= 4 * delay + 1000 ? b.fires + 1 : 1;
      buckets.set(t.bucket, { fires: next, last: now, held: t.once ? now : b?.held ?? 0, kind, ms: delay });
      if (kind !== "interval") timers.delete(id);
      return cb.apply(this, a);
    }
    const id = kind === "frame" ? orig.call(this, run) : orig.call(this, run, ms, ...args);
    timers.set(id, t);
    return id;
  };
  // RN's timer ids share one space and clear* are interchangeable (clearTimeout clears a frame too)
  global[clear] = function (id) {
    timers.delete(id);
    return origClear.call(this, id);
  };
}
function recurring(bucket, now) {
  const b = buckets.get(bucket);
  return !!b && b.fires >= 2 && now - b.last <= 4 * b.ms + 1000;
}
for (const t of [["setTimeout", "clearTimeout", "timeout"], ["setInterval", "clearInterval", "interval"],
  ["requestAnimationFrame", "cancelAnimationFrame", "frame"]])
  try {
    track(...t);
  } catch (e) {} // not writable: not tracked

// ---------- back (iOS) ----------
// iOS has no back button, and RN's BackHandler there drops every listener (BackHandler.ios.js is a no-op). Keep them
// as BackHandler.android.js does, so Input.back can run them: react-navigation's container registers one on iOS too
// (useBackButton.native: goBack when canGoBack), and so do apps and other libraries. Nothing calls them but Input.back.
const backListeners = [];
let HardwareBackPressEvent = null;
try {
  const platform = require("react-native/Libraries/Utilities/Platform");
  if ((platform.default || platform).OS === "ios") {
    const m = require("react-native/Libraries/Utilities/BackHandler");
    const bh = m.default || m;
    const remove = (handler) => {
      const i = backListeners.indexOf(handler);
      if (i !== -1) backListeners.splice(i, 1);
    };
    bh.addEventListener = (_eventName, handler) => {
      if (!backListeners.includes(handler)) backListeners.push(handler);
      return { remove: () => remove(handler) };
    };
    // RN 0.76 still has a no-op removeEventListener (removed later): a listener taken off that way must not stay here
    if (bh.removeEventListener) bh.removeEventListener = (_eventName, handler) => remove(handler);
    try {
      HardwareBackPressEvent = require("react-native/Libraries/Utilities/HardwareBackPressEvent").HardwareBackPressEvent;
    } catch (e) {} // older RN: listeners get no argument
  }
} catch (e) {}

// What Android's back does once it reaches the app's JS, in its order. A shown <Modal> first: on Android it is a Dialog,
// the window with focus, and takes the back whether or not it has an onRequestClose (without one nothing happens).
// ponytail: the topmost Modal = the last shown one in tree order (a nested Modal comes after its parent). Sibling
// visible Modals: the last in tree order, not necessarily the one presented last; track presentation order if it matters.
// Then the hardwareBackPress listeners, last registered first, until one returns true. None: Android leaves the app.
function back() {
  let modal = null;
  for (const root of roots)
    for (const [f] of hostFibers(root.current.child, []))
      if (isModal(f) && (f.memoizedProps || {}).visible !== false) modal = f;
  if (modal) {
    const close = modal.memoizedProps.onRequestClose;
    if (typeof close === "function") close({ nativeEvent: {} });
    return { ok: true, via: "modal", handler: typeof close === "function" };
  }
  const event = HardwareBackPressEvent ? new HardwareBackPressEvent() : undefined;
  // ponytail: a listener doing BackHandler.exitApp(); return true reports ok, though iOS's exitApp is a no-op
  for (let i = backListeners.length - 1; i >= 0; i--)
    if (backListeners[i]?.(event)) return { ok: true, via: "backHandler" };
  return { ok: false, reason: `no BackHandler listener took it (${backListeners.length} registered; Android would leave the app)` };
}

// ---------- RPC ----------
const handlers = {
  "Tree.query": (p) => query(p.selector),
  "Tree.snapshot": snapshot,
  "Input.back": back,
  // queued behind any touch events already on the JS thread: the reply means their handlers have run
  // idleMs: since the last commit; net: requests in flight (age in ms, URL without query; ws: a WebSocket connecting
  // or waiting for a reply); timers: pending ones (left: ms until due); fired: one-off timers that fired lately
  "Agent.ping": () => {
    const now = Date.now();
    const net = [];
    for (const r of inFlight.values()) net.push({ ms: now - r.at, url: r.url });
    for (const [ws, s] of sockets)
      if (ws.readyState === 0) net.push({ ms: now - s.at, url: s.url, ws: "connecting" });
      else if (ws.readyState === 1 && s.sent) net.push({ ms: now - s.sent, url: s.url, ws: "reply" });
    const pending = [];
    for (const t of timers.values()) {
      const b = buckets.get(t.bucket);
      pending.push({
        kind: t.kind,
        ms: t.ms,
        left: t.kind === "interval" ? null : t.at + t.ms - now,
        recurring: t.kind === "interval" || !t.once || recurring(t.bucket, now),
        fires: b ? b.fires : 0,
        sinceLastFire: b ? now - b.last : null,
      });
    }
    pending.sort((x, y) => (x.left ?? Infinity) - (y.left ?? Infinity));
    // fired: buckets whose one-off timer fired in the last 5 s (what it started may show a frame later)
    const fired = [];
    for (const b of buckets.values()) if (now - b.held < 5000) fired.push({ kind: b.kind, ms: b.ms, ago: now - b.held });
    return { commitId, idleMs: now - commitAt, net, timers: pending.slice(0, MAX_PINGED), fired };
  },
};

// Runner port: 9123; on iOS the launch argument `-mantisPort N` (NSUserDefaults argument domain, read through RN
// Settings) overrides it, since simulators share the Mac's localhost. Android always dials 9123 on the device; the
// runner maps it to its own port with adb reverse.
// The token (launch argument mantisToken) proves to the runner that this app was launched by it. Android: the native
// agent reads it from the first activity's intent, this agent through the Mantis native module (which also proves it,
// see connect); null = no activity yet (JS started early): try again later.
let launchArgs;
function getLaunchArgs() {
  if (launchArgs) return launchArgs;
  const a = { port: 9123, token: null, ios: false, error: null, native: null };
  try {
    const RN = require("react-native");
    if (RN.Platform.OS === "ios") {
      a.ios = true;
      const m = require("react-native/Libraries/Settings/Settings"); // Android: a fallback that only warns
      const settings = m.default || m;
      a.port = Number(settings.get("mantisPort")) || 9123;
      a.token = settings.get("mantisToken") || null;
    } else {
      const m = RN.NativeModules.Mantis;
      if (!m) a.error = "no Mantis native module (a MANTIS_E2E=1 build? TurboModule interop on?)";
      const t = m ? m.token() : "";
      if (t == null) return null;
      a.token = t || null;
      a.native = m;
    }
  } catch (e) {
    a.error = "Mantis launch args: " + e; // reported in hello, instead of a misleading "no token"
  }
  return (launchArgs = a);
}

const PROTOCOL = 2; // src/runner PROTOCOL
let ws = null;
let authed = false; // the listener is this app's runner: only then does the agent send or serve anything
let retries = 0;
const CTX = Math.random().toString(36).slice(2); // JS context identity
function send(msg) {
  if (ws && ws.readyState === 1 && authed) ws.send(JSON.stringify(msg));
}

function connect() {
  const args = getLaunchArgs();
  if (!args) return setTimeoutOrig(connect, 2000); // 2 s: see onclose
  const { port, token, ios, native } = args;
  // Only an app a runner launched (its token) dials. Launched by hand, nothing of ours listens on the port, and
  // whatever app binds it would get the agent.
  if (!token) return args.error && console.warn("[Mantis] " + args.error);
  // Android: any app on the device can listen on 9123, so the token never travels: the runner proves it first over our
  // nonce (Runner.auth), then we prove it over the runner's (Agent.auth). iOS: the hello carries the token (simulators
  // dial the Mac's localhost; a cabled iPhone's agent dials its own native agent).
  const nonce = ios ? undefined : native.nonce();
  authed = false;
  ws = new BaseWebSocket(`ws://localhost:${port}/?role=js`);
  ws.onopen = () => {
    touchSeq = 0; // the runner counts this connection's touches from 0 (App.js.onHello), also when it attaches late
    // react-native is loaded by now (connect runs after the entry module), not when this file is evaluated
    const platform = require("react-native").Platform.OS;
    ws.send(
      JSON.stringify({
        method: "Agent.hello",
        params: {
          role: "js",
          platform,
          v: PROTOCOL,
          token: ios ? token : undefined,
          nonce,
          error: checkInternals() || args.error,
          ctx: CTX,
          commitId,
          // the runner's getByTag / scroll need this agent: tag selector, snapshot horizontal / WebView / secret
          // auth: an Android agent that proves the token (older ones send none)
          features: ["driver", ios ? "token" : "auth"],
        },
      }),
    );
    authed = ios;
  };
  ws.onmessage = async (e) => {
    let msg;
    try {
      msg = JSON.parse(e.data);
    } catch (err) {
      return; // not a runner frame; nothing to answer
    }
    const { id, method, params } = msg || {};
    if (!authed) {
      // ponytail: a plain compare; the nonce is fresh per connection, so timing tells nothing about the next one
      if (method !== "Runner.auth" || !params || params.proof !== native.sign("runner", nonce))
        return ws.close(4001, "wrong token"); // src/runner WRONG_TOKEN
      authed = true;
      ws.send(JSON.stringify({ method: "Agent.auth", params: { proof: native.sign("agent", String(params.nonce)) } }));
      return;
    }
    if (id == null) return;
    // a call = the runner accepted our hello; not on open: a runner that refuses us (other platform / token) would
    // otherwise get an immediate reconnect after every refusal, a busy loop
    retries = 0;
    try {
      const h = handlers[method];
      if (!h) throw new Error("unknown method " + method);
      send({ id, result: await h(params || {}) });
    } catch (err) {
      send({ id, error: { message: String((err && err.stack) || err) } });
    }
  };
  // Passive until a runner shows up; retry quietly. 2000 ms, not less: Detox's timer idling resource treats JS
  // timers < 1500 ms as "app busy", so a faster retry loop would stall Detox runs of the same build.
  // The first retry is immediate (setImmediate, not a 0 ms timer, which Detox also counts as busy).
  ws.onclose = () =>
    retries++ ? setTimeoutOrig(connect, 2000) : setImmediate(connect);
  ws.onerror = () => {};
}
setImmediate(connect);

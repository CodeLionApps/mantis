// Detox API on top of Mantis: replaces the element/by/waitFor/expect globals so existing Detox test files run
// unchanged with Mantis doing the actions and assertions. Add to Jest's setupFilesAfterEnv:
// require.resolve("@codelionapps/mantis/detox"). Detox itself still installs and launches the app; device.launchApp and
// device.reloadReactNative are wrapped to wait for the Mantis agents of the new process / JS context.
// Covers: by.id/text/label, withAncestor, atIndex, tap (+ point), replaceText, typeText, clearText, scroll, scrollTo,
// getAttributes, toBeVisible/toExist/toHaveText (+ .not), waitFor(...).withTimeout(). See README.md for the limits.
// An argument or API Mantis can't honour throws; it is never silently ignored.
const { performance } = require("node:perf_hooks");
const { App, Locator, expect: mantisExpect } = require("../runner");
const mantisDevice = require("../device");

// Detox's expect checks once, after the app is idle; it doesn't wait. Mantis has no idle signal, so it polls for a
// short grace instead. Helpers like isVisible() (try/catch around expect) cost this much when the answer is "no".
const EXPECT_TIMEOUT = Number(process.env.MANTIS_EXPECT_TIMEOUT) || 1000;

// the worker, not the globals: works with exposeGlobals: false, and require("detox") reads element/expect/... off it
const { worker } = mantisDevice.requireDetox("detox/internals");
const device = mantisDevice.detoxDevice("the Detox device");
// iOS: a free host port, like Android's, unless MANTIS_PORT is set. Every launch here passes it (launch arg mantisPort),
// and simulators share the Mac's localhost, so a fixed 9123 collides with anything else on the host holding it.
const app = new App(device.getPlatform() === "ios" && !process.env.MANTIS_PORT ? 0 : undefined, device.getPlatform());
beforeAll(async () => {
  await app.start();
  mantisDevice.reversePort(app.port);
  // MANTIS_NO_IDLE: Mantis starts the app itself (src/device launchApp), nothing waits for Detox's "app idle"
  const launch = process.env.MANTIS_NO_IDLE ? mantisDevice.launchApp : device.launchApp.bind(device);
  // same signature as Detox (params, bundleId); relaunch keeps the connections when only the running app was
  // brought to the foreground (newInstance: false)
  device.launchApp = (params = {}, ...rest) =>
    app.relaunch(() =>
      // the agents echo this runner's token (iOS also needs its port: simulators share the Mac's localhost)
      launch({ ...params, launchArgs: { ...params.launchArgs, ...app.launchArgs } }, ...rest),
    );
  // a reload starts a new JS context: the next step waits for its agent instead of hitting the dying one
  const reload = device.reloadReactNative.bind(device);
  device.reloadReactNative = (...args) => app.reloadJs(() => reload(...args));
});
afterAll(() => app.close());

// matchers are plain selectors; methods are dropped when the selector is sent to the agent as JSON
const matcher = (selector) => ({
  ...selector,
  withAncestor: (ancestor) => matcher({ ...selector, within: ancestor }),
});
// Detox matches a RegExp against the whole string; Mantis's is a search
const anchored = (v) => (v instanceof RegExp ? new RegExp(`^(?:${v.source})$`, v.flags) : v);
const whole = (v) => (v instanceof RegExp ? { regex: anchored(v).source, flags: v.flags } : v);
const by = {
  id: (testId) => {
    if (testId instanceof RegExp) throw new Error(`Mantis: by.id(${testId}): a RegExp testID is not supported`);
    return matcher({ testId });
  },
  text: (text) => matcher({ text: whole(text) }),
  label: (label) => matcher({ label: whole(label) }),
};

const unsupported = (name) => async () => {
  throw new Error(`Mantis: ${name}() is not supported (README: Detox API on Mantis)`);
};

// Detox's startPositionX/Y (NaN: its own choice). Mantis always picks the start point itself.
const scrollArgs = (what, direction, directions, startX, startY) => {
  if (!directions.includes(direction))
    throw new Error(`Mantis: ${what}: direction must be one of ${directions.join(", ")}, got ${direction}`);
  if ([startX, startY].some((v) => v !== undefined && !Number.isNaN(v)))
    throw new Error(`Mantis: ${what}: startPositionX/Y are not supported (Mantis drags through the scroll view's visible centre); leave them out or pass NaN`);
};
const DIRECTIONS = ["up", "down", "left", "right"];

class Element {
  constructor(selector, index = null) {
    this.selector = selector;
    this.index = index;
    // shown: Detox only sees views shown natively, not the screens React keeps mounted below the top one
    this.locator = new Locator(app, selector, { index, shown: true });
  }

  atIndex(index) {
    return new Element(this.selector, index);
  }

  // Detox taps disabled views too (the tap just does nothing), so skip Mantis's enabled check.
  // point: from the element's top-left (dp); it must lie inside the element and reach it, as the centre must.
  tap(point) {
    return this.locator.tap({ force: true, ...(point != null && { position: point }) });
  }

  // Detox's deprecated tap(point)
  tapAtPoint(point) {
    return this.tap(point);
  }

  replaceText(text) {
    return this.locator.fill(text);
  }

  // ponytail: through the IME like replaceText, but appended at the cursor; no per-key events
  typeText(text) {
    return this.locator.fill(text, { append: true });
  }

  clearText() {
    return this.locator.fill("");
  }

  // waits for the scroll view like any action (Detox waits for idle): a screen just navigated to is committed in JS
  // before it is shown natively
  async scrollView() {
    await mantisExpect(this.locator).toBeAttached();
    const n = await this.locator.resolve();
    if (!n) throw new Error(`${this.locator}: not found`);
    return n;
  }

  async scroll(offset, direction = "down", startX, startY) {
    scrollArgs("scroll", direction, DIRECTIONS, startX, startY);
    const n = await this.scrollView();
    const sign = direction === "up" || direction === "left" ? -1 : 1;
    // one drag moves at most ~80% of the scroll view: drag again until the content moved offset (give or take a
    // touch slop, 8 dp), or can't move
    let left = offset;
    do {
      const r = await app.inject("Input.scroll", {
        tag: n.tag,
        ...(direction === "left" || direction === "right" ? { dx: sign * left } : { dy: sign * left }),
      });
      if (!r.ok) throw new Error(`${this.locator}: scroll failed: ${r.reason}`);
      await app.settle();
      // by: how far the content moved (absent from an older agent: one drag, as before)
      if (!r.moved || !(Math.abs(r.by) >= 1)) break;
      left -= Math.abs(r.by);
    } while (left >= 8);
  }

  // a programmatic jump, no drag: no start point to honour
  async scrollTo(edge, startX, startY) {
    scrollArgs("scrollTo", edge, ["top", "bottom", "left", "right"], startX, startY);
    const n = await this.scrollView();
    const r = await app.native.call("Input.scrollToEdge", { tag: n.tag, edge });
    if (!r.ok) throw new Error(`${this.locator}: scrollTo failed: ${r.reason}`);
    await app.settle();
  }

  // Detox: one match -> its attributes, several -> { elements: [...] }
  async getAttributes() {
    const nodes = await this.locator.all();
    if (!nodes.length) throw new Error(`${this.locator}: not found`);
    const attrs = nodes.map((n) => ({
      text: n.text,
      label: n.name,
      enabled: n.enabled,
      visible: n.visible,
    }));
    return attrs.length === 1 ? attrs[0] : { elements: attrs };
  }
}
for (const name of ["longPress", "longPressAndDrag", "multiTap", "swipe", "scrollToIndex", "tapBackspaceKey",
  "tapReturnKey", "adjustSliderToPosition", "setColumnToValue", "setDatePickerDate", "performAccessibilityAction",
  "pinch", "pinchWithAngle", "takeScreenshot"])
  Element.prototype[name] = unsupported(name);
const UNSUPPORTED_EXPECT = ["toHaveLabel", "toHaveId", "toHaveValue", "toHaveToggleValue", "toHaveSliderPosition",
  "toBeFocused", "toBeNotFocused", "toBeNotVisible", "toNotExist"];

const assertions = (el, negate, timeout) => {
  const e = () => {
    const x = mantisExpect(el.locator);
    return negate ? x.not : x;
  };
  return {
    get not() {
      return assertions(el, !negate, timeout);
    },
    toBeVisible: (pct = 75) =>
      e().toBeInViewport({ ratio: pct / 100, timeout }),
    toExist: () => e().toBeAttached({ timeout }),
    toHaveText: (text) => e().toHaveText(anchored(text), { timeout }),
    ...Object.fromEntries(UNSUPPORTED_EXPECT.map((name) => [name, unsupported(name)])),
  };
};

// whileElement(m).scroll(px, dir): check once, else scroll m by px, until the expectation holds (Detox's loop).
// ponytail: fixed 30 s budget; Detox fails as soon as m can't scroll further
const WHILE_TIMEOUT = 30000;

const waitFor = (el, negate = false) => {
  const later = (call) => ({
    withTimeout: (timeout) => call(assertions(el, negate, timeout)),
    whileElement: (m) => ({
      async scroll(px, direction = "down", startX, startY) {
        scrollArgs("whileElement(...).scroll", direction, DIRECTIONS, startX, startY);
        const deadline = performance.now() + WHILE_TIMEOUT;
        for (;;) {
          try {
            return await call(assertions(el, negate, 0));
          } catch (e) {
            if (performance.now() > deadline) throw e;
          }
          await new Element(m).scroll(px, direction);
        }
      },
    }),
  });
  return {
    get not() {
      return waitFor(el, !negate);
    },
    toBeVisible: (pct) => later((a) => a.toBeVisible(pct)),
    toExist: () => later((a) => a.toExist()),
    toHaveText: (text) => later((a) => a.toHaveText(text)),
    ...Object.fromEntries(UNSUPPORTED_EXPECT.map((name) => [name, () => later((a) => a[name]())])),
  };
};

const api = {
  by,
  element: (m) => new Element(m),
  expect: (el) => assertions(el, false, EXPECT_TIMEOUT),
  waitFor,
};
// require("detox") (its facade reads these off the worker on every call) and, when Detox exposes them, the globals.
// Not the globals otherwise: global expect would be Jest's.
Object.assign(worker, api);
if (global.device === device) Object.assign(global, api);

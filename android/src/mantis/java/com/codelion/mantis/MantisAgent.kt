package com.codelion.mantis

import android.app.Activity
import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Point
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.drawable.Animatable
import android.graphics.drawable.Drawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.util.Log
import android.util.TypedValue
import android.view.PixelCopy
import android.view.SurfaceView
import android.view.WindowManager
import android.view.Choreographer
import android.view.InputDevice
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.view.inspector.WindowInspector
import android.widget.EditText
import android.widget.HorizontalScrollView
import android.widget.ImageView
import android.widget.ProgressBar
import android.widget.ScrollView
import androidx.activity.findViewTreeOnBackPressedDispatcherOwner
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import com.facebook.imagepipeline.core.ImagePipelineFactory
import com.facebook.imagepipeline.listener.ForwardingRequestListener
import com.facebook.imagepipeline.listener.RequestListener
import com.facebook.imagepipeline.request.ImageRequest
import com.facebook.react.modules.websocket.WebSocketModule
import com.facebook.react.uimanager.RootView
import com.facebook.react.uimanager.TouchTargetHelper
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONObject
import java.net.InetAddress
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.TimeUnit
import kotlin.math.roundToInt
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import javax.net.SocketFactory

/**
 * Mantis native agent. Compiled in only with MANTIS_E2E=1 (src/mantis, see build.gradle) and started by
 * MantisInitProvider. The app must allow cleartext traffic to localhost (network security config) in that build.
 *
 * Passive until a runner listens on the host: dials ws://localhost:9123 (adb reverse) and retries every 2 s. Starts
 * dialing once the first activity is created, and only if its intent carries the runner's token (launch arg
 * mantisToken). The token never travels: any app on the device can listen on 9123, so the runner first proves it knows
 * it (Runner.auth), and only then does the agent prove it too (Agent.auth; every Mantis app on the device dials the same
 * port, the runner accepts only its own launch) and serve calls.
 * Off on a physical device unless built with MANTIS_DEVICE=1 (see build.gradle).
 * Own socket, independent of the JS thread, so measuring / hit-testing / input work while JS is busy.
 * All view work on the main thread. Agent.alive is answered on the socket's own thread: how long the main thread hasn't
 * run (a crash dialog, an ANR, a deadlock), which the runner can't learn from an RPC that main never runs. Coordinates exchanged with the runner are dp (= JS units).
 */
object MantisAgent {
  private const val URL = "ws://localhost:9123/?role=native"
  private val main = Handler(Looper.getMainLooper())
  private val client = OkHttpClient.Builder().readTimeout(0, TimeUnit.MILLISECONDS).socketFactory(NoDelay).build()

  /**
   * TCP_NODELAY. Without it a message over 8 KB (OkHttp writes 8 KB segments) waits ~45 ms for the ACK of the first
   * segment (Nagle vs adbd's delayed ACK; S22, adb reverse): every snapshot of a busy screen.
   */
  private object NoDelay : SocketFactory() {
    private val d = SocketFactory.getDefault()
    private fun Socket.nd() = apply { tcpNoDelay = true }
    override fun createSocket() = d.createSocket().nd()
    override fun createSocket(host: String, port: Int) = d.createSocket(host, port).nd()
    override fun createSocket(host: String, port: Int, local: InetAddress, localPort: Int) = d.createSocket(host, port, local, localPort).nd()
    override fun createSocket(host: InetAddress, port: Int) = d.createSocket(host, port).nd()
    override fun createSocket(host: InetAddress, port: Int, local: InetAddress, localPort: Int) = d.createSocket(host, port, local, localPort).nd()
  }
  private lateinit var app: Application
  private var activity: Activity? = null
  private var started = 0 // activities of the app started (visible), resumed or not
  private var ws: WebSocket? = null

  /** The runner's token (launch arg mantisToken): null until the first activity is created, "" if it had none or the agent is off. */
  @Volatile var token: String? = null
    private set

  // Detox puts launch args in a Bundle extra "launchArgs"; `am start --es` (src/device launchApp) as plain extras.
  // ponytail: read once per process, from its first activity; a later intent (onNewIntent) doesn't change it
  private fun tokenOf(a: Activity): String = try {
    a.intent?.getBundleExtra("launchArgs")?.getString("mantisToken") ?: a.intent?.getStringExtra("mantisToken") ?: ""
  } catch (e: Exception) { "" } // extras that don't unparcel (BadParcelableException)

  /** Hex HMAC-SHA256 of label:nonce keyed by the token: proves the token without sending it (src/runner sign). */
  fun sign(label: String, nonce: String): String {
    val mac = Mac.getInstance("HmacSHA256")
    mac.init(SecretKeySpec(token!!.toByteArray(), "HmacSHA256"))
    return hex(mac.doFinal("$label:$nonce".toByteArray()))
  }

  private val random = SecureRandom()
  fun nonce(): String = hex(ByteArray(16).also { random.nextBytes(it) })
  private fun hex(b: ByteArray) = b.joinToString("") { "%02x".format(it) }

  /**
   * The Android Emulator, by its virtual board (ro.hardware: ranchu; goldfish before emulator 2.0). A physical device
   * (or another emulator: Genymotion, Cuttlefish) needs MANTIS_DEVICE=1 at build time: an E2E build installed on a phone
   * by mistake stays inert.
   */
  private val allowed get() = BuildConfig.MANTIS_DEVICE || Build.HARDWARE == "ranchu" || Build.HARDWARE == "goldfish"

  @JvmStatic
  fun install(application: Application) {
    if (!allowed) {
      token = "" // the JS agent reads it (Mantis.token): no token, no dialing
      Log.w("Mantis", "agent off: ${Build.HARDWARE} is not the Android Emulator and the build has no MANTIS_DEVICE=1")
      return
    }
    app = application
    // the JS agent's socket is RN's WebSocket: same fix. Installed before Application.onCreate (MantisInitProvider), so
    // an app that sets its own custom builder replaces this one and only loses TCP_NODELAY. ponytail: RN has no getter
    // to chain the two
    WebSocketModule.setCustomClientBuilder { it.socketFactory(NoDelay) }
    hookImages()
    app.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
      override fun onActivityResumed(a: Activity) { activity = a }
      override fun onActivityPaused(a: Activity) { if (activity == a) activity = null }
      override fun onActivityCreated(a: Activity, b: Bundle?) {
        if (token == null) {
          token = tokenOf(a)
          // launched by hand or by anything but a runner: nothing to prove to a listener, so dial nothing
          if (token != "") connect() else Log.i("Mantis", "no mantisToken launch arg: agent off")
        }
      }
      override fun onActivityStarted(a: Activity) { started++ }
      override fun onActivityStopped(a: Activity) { started-- }
      override fun onActivitySaveInstanceState(a: Activity, b: Bundle) {}
      override fun onActivityDestroyed(a: Activity) {}
    })
  }

  private fun connect() {
    ws = client.newWebSocket(Request.Builder().url(URL).build(), object : WebSocketListener() {
      val nonce = nonce()
      var authed = false // the listener proved it knows the token: a runner that launched this app. Reader thread only
      override fun onOpen(webSocket: WebSocket, response: Response) {
        // v: src/runner PROTOCOL
        webSocket.send(JSONObject().put("method", "Agent.hello")
          .put("params", JSONObject().put("role", "native").put("platform", "android").put("v", 2).put("nonce", nonce)
            .put("features", JSONArray().put("auth").put("alive").put("position"))).toString())
      }
      // OkHttp's reader thread: an exception here would restart the socket and fail every RPC in flight, so validate
      // the frame first; a frame without a numeric id has nothing to answer
      override fun onMessage(webSocket: WebSocket, text: String) {
        val msg = try { JSONObject(text) } catch (e: Exception) { return }
        if (!authed) {
          // the first frame must be the runner's proof over our nonce; else it's not our runner: serve nothing
          val p = msg.optJSONObject("params")
          if (msg.optString("method") != "Runner.auth" || p == null ||
            !MessageDigest.isEqual(sign("runner", nonce).toByteArray(), p.optString("proof").toByteArray())) {
            webSocket.close(4001, "wrong token") // src/runner WRONG_TOKEN
            return
          }
          authed = true
          webSocket.send(JSONObject().put("method", "Agent.auth")
            .put("params", JSONObject().put("proof", sign("agent", p.optString("nonce")))).toString())
          return
        }
        val id = (msg.opt("id") as? Number)?.toInt() ?: return
        val method = msg.optString("method")
        val params = msg.optJSONObject("params") ?: JSONObject()
        beat()
        // exactly one reply per request, whatever path (sync, frame callback, exception) gets there first
        var replied = false
        val done: (Any?) -> Unit = { result ->
          if (!replied) {
            replied = true
            if (result is Throwable) reply(id, null, result.toString()) else reply(id, result, null)
          }
        }
        if (method == "Agent.alive") done(JSONObject().put("mainMs", SystemClock.uptimeMillis() - lastBeat))
        else main.post { guard(done) { handle(method, params, done) } }
      }
      // the runner closes gracefully (e.g. a refused hello); OkHttp calls onClosed only once both sides sent close
      override fun onClosing(webSocket: WebSocket, code: Int, reason: String) { webSocket.close(1000, null) }
      override fun onClosed(webSocket: WebSocket, code: Int, reason: String) = retry()
      override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = retry()
    })
  }

  /**
   * Image loads in flight for the runner's idle wait: request id -> URL (no query, as the JS agent's requests), start.
   * From Fresco's image pipeline, which RN's <Image> loads through (memory and disk cache, network, decode), so a load
   * ends when the decoded image is handed to the view, or on failure or cancellation (the view went away). A listener
   * added to the pipeline once Fresco is up (FrescoModule, at React's start; or the app, earlier), and again to a new
   * pipeline: an app that initializes Fresco itself gets it replaced when FrescoModule initializes it once more.
   * Checked every 16 ms for 30 s from launch, then on each ping. ponytail: image libraries with a pipeline of their own
   * (Glide: expo-image, FastImage) aren't seen.
   * Ready = ImagePipelineFactory initialized, not Fresco.hasBeenInitialized(): Fresco.initialize sets that first, then
   * loads native code and only then creates the factory, on FrescoModule's thread; a check between the two threw
   * "ImagePipelineFactory was not initialized!" on main and crashed the app. Anything else Fresco throws here is logged
   * and tried again on the next check: the agent must never crash the app it tests.
   */
  private val images = java.util.concurrent.ConcurrentHashMap<String, Pair<String, Long>>()
  private var hooked: RequestListener? = null // the pipeline's listener last seen (ImageLoads added, if it could be)
  private var hookError: String? = null // last one logged, so a retry every 16 ms doesn't flood logcat
  private fun hookImages(tries: Int = 30000 / 16) {
    if (tries > 0) main.postDelayed({ hookImages(tries - 1) }, 16)
    try {
      if (!ImagePipelineFactory.hasBeenInitialized()) return
      // the pipeline's own listener, forwarding to those of its config (getCombinedRequestListener(null) returns it)
      val pipeline = ImagePipelineFactory.getInstance().imagePipeline.getCombinedRequestListener(null)
      if (pipeline === hooked) return
      // not a ForwardingRequestListener (another Fresco): nothing to add to; a new pipeline is tried again
      hooked = pipeline
      (pipeline as? ForwardingRequestListener)?.addRequestListener(ImageLoads)
    } catch (e: Throwable) {
      if (e.toString() != hookError) Log.w("Mantis", "image loads not tracked yet: $e")
      hookError = e.toString()
    }
  }

  // The Java interface, not Kotlin's BaseRequestListener: its non-null callerContext would throw on RN's (null), and
  // the pipeline swallows a listener's exceptions
  private object ImageLoads : RequestListener {
    override fun onRequestStart(request: ImageRequest?, callerContext: Any?, requestId: String?, isPrefetch: Boolean) {
      val url = request?.sourceUri?.toString() ?: return
      images[requestId ?: return] = url.substringBefore('?').take(200) to SystemClock.uptimeMillis()
    }
    private fun end(requestId: String?) { if (requestId != null) images.remove(requestId) }
    override fun onRequestSuccess(request: ImageRequest?, requestId: String?, isPrefetch: Boolean) = end(requestId)
    override fun onRequestFailure(request: ImageRequest?, requestId: String?, t: Throwable?, prefetch: Boolean) =
      end(requestId)
    override fun onRequestCancellation(requestId: String?) = end(requestId)
    override fun onProducerStart(id: String?, producer: String?) {}
    override fun onProducerEvent(id: String?, producer: String?, event: String?) {}
    override fun onProducerFinishWithSuccess(id: String?, producer: String?, extra: Map<String, String>?) {}
    override fun onProducerFinishWithFailure(id: String?, producer: String?, t: Throwable?, x: Map<String, String>?) {}
    override fun onProducerFinishWithCancellation(id: String?, producer: String?, extra: Map<String, String>?) {}
    override fun onUltimateProducerReached(id: String?, producer: String?, successful: Boolean) {}
    override fun requiresExtraMap(id: String?) = false
  }

  // Main thread heartbeat for Agent.alive: lastBeat = when main last ran it. Started by the first RPC (a runner is
  // driving this process), not by connecting, so a build no runner talks to never beats; once started it beats for the
  // process's life. Re-posted by itself, so one at a time. Not Choreographer: no frames while nothing draws or the app is
  // in the background, where main still runs.
  @Volatile private var lastBeat = 0L
  private val beater = object : Runnable {
    override fun run() {
      lastBeat = SystemClock.uptimeMillis()
      main.postDelayed(this, 250)
    }
  }
  private fun beat() {
    if (lastBeat != 0L) return
    lastBeat = SystemClock.uptimeMillis() // socket reader thread: one per connection, never two at once
    main.post(beater)
  }

  // 2 s like the iOS and JS agents (README); the runner is either up already or a test file away
  private fun retry() { main.postDelayed({ connect() }, 2000) }

  private fun reply(id: Int, result: Any?, error: String?) {
    val out = JSONObject().put("id", id)
    if (error != null) out.put("error", JSONObject().put("message", error)) else out.put("result", result ?: JSONObject.NULL)
    ws?.send(out.toString())
  }

  /**
   * Every callback that answers an RPC runs through this (also the frame callbacks, which run long after handle
   * returned): an exception becomes the RPC's error instead of crashing the app and with it the whole E2E session.
   */
  private inline fun guard(noinline done: (Any?) -> Unit, body: () -> Unit) {
    try { body() } catch (e: Throwable) { done(e) }
  }

  private fun onFrame(done: (Any?) -> Unit, body: () -> Unit) =
    Choreographer.getInstance().postFrameCallback { guard(done, body) }

  /** The finger that is down (tap, scroll); x, y = its last position, screen px. */
  private class Finger(val win: View, val down: Long, var x: Float, var y: Float)
  private var finger: Finger? = null

  /**
   * Puts a finger down. One gesture at a time. The returned done ends the RPC: on an error, or when the gesture is
   * still down after 10 s (frame callbacks stalled), it sends ACTION_CANCEL first, so RN's JSTouchDispatcher never
   * keeps a half gesture that mixes into the next one. 10 s: a scroll is ~10 frames, seconds on a starved emulator
   * (measured: up to 5.4 s), and it must fire before the runner's 15 s RPC timeout.
   */
  private fun fingerDown(win: View, x: Float, y: Float, done: (Any?) -> Unit): Pair<Finger, (Any?) -> Unit> {
    check(finger == null) { "another gesture is in progress (actions on one app run one at a time)" }
    val f = Finger(win, SystemClock.uptimeMillis(), x, y)
    finger = f
    lateinit var watchdog: Runnable
    val end: (Any?) -> Unit = { r ->
      main.removeCallbacks(watchdog)
      if (finger === f) {
        runCatching { touch(win, f.down, SystemClock.uptimeMillis(), MotionEvent.ACTION_CANCEL, f.x, f.y) }
        finger = null
      }
      done(r)
    }
    watchdog = Runnable { end(IllegalStateException("gesture still down after 10 s, cancelled")) }
    main.postDelayed(watchdog, 10000)
    try { touch(win, f.down, f.down, MotionEvent.ACTION_DOWN, x, y) } catch (e: Throwable) { end(e); throw e }
    return f to end
  }

  /** MOVE / UP for [f]; fails if it was cancelled meanwhile (watchdog). UP lifts it: the next gesture may start. */
  private fun move(f: Finger, action: Int, x: Float, y: Float) {
    check(finger === f) { "gesture cancelled" }
    f.x = x
    f.y = y
    touch(f.win, f.down, SystemClock.uptimeMillis(), action, x, y)
    if (action == MotionEvent.ACTION_UP) finger = null
  }

  // null while no activity is resumed, e.g. a system dialog (permission prompt) is in front of the app
  private val decorOrNull: View? get() = activity?.window?.decorView
  private val decor: View get() = decorOrNull ?: error("no resumed activity")
  private val density: Float get() = app.resources.displayMetrics.density

  /**
   * All windows of this process (activity, Modal dialogs, popups) that are on screen, topmost first. Coordinates are
   * screen-based. windowVisibility: the windows of a stopped activity (another activity of the app over it, the app in
   * the background) stay attached, with their dialogs, but the window manager hides them.
   */
  private fun roots(): List<View> {
    // ponytail: API 29+ (WindowInspector); below that only the activity window, so no Modal support
    val all = if (Build.VERSION.SDK_INT >= 29) WindowInspector.getGlobalWindowViews() else listOfNotNull(decorOrNull)
    return all.filter { it.isShown && it.windowVisibility == View.VISIBLE }.reversed()
  }

  private fun findView(tag: Int): View? = roots().firstNotNullOfOrNull { it.findViewById<View>(tag) }

  // The view's bounds through its own and its ancestors' transforms, as drawn. getLocationOnScreen maps the origin
  // only: a mirrored view (an inverted FlatList, scale -1) came out shifted by its own size, off screen.
  private fun screenRect(v: View): Rect {
    val r = RectF(0f, 0f, v.width.toFloat(), v.height.toFloat())
    var cur = v
    while (true) {
      val p = cur.parent as? View ?: break
      cur.matrix.mapRect(r)
      r.offset((cur.left - p.scrollX).toFloat(), (cur.top - p.scrollY).toFloat())
      cur = p
    }
    val l = IntArray(2).also { cur.getLocationOnScreen(it) }
    r.offset(l[0].toFloat(), l[1].toFloat())
    return Rect(r.left.roundToInt(), r.top.roundToInt(), r.right.roundToInt(), r.bottom.roundToInt())
  }

  /**
   * Topmost window containing the point (px, screen), or a touch-modal one above it: where a real touch would land. A
   * focusable window without FLAG_NOT_TOUCH_MODAL (a Dialog: an AlertDialog, a Modal) takes every touch, outside its
   * rect too (the window manager gives it those; a cancelable dialog closes on them). ponytail: the whole screen; in
   * split screen the window manager limits that to the app's part, which only matters for points outside the app.
   */
  private fun windowAt(x: Float, y: Float): View? =
    roots().firstOrNull { touchable(it) && (screenRect(it).contains(x.toInt(), y.toInt()) || touchModal(it)) }

  private fun params(win: View) = win.layoutParams as? WindowManager.LayoutParams

  // FLAG_NOT_TOUCHABLE: touches go through it to the window below (an overlay SDK's banner, a debug overlay)
  private fun touchable(win: View) = (params(win)?.flags ?: 0) and WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE == 0

  private fun touchModal(win: View) = params(win)?.let {
    it.type != WindowManager.LayoutParams.TYPE_BASE_APPLICATION && it.flags and (WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
      WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE) == 0
  } == true

  /**
   * The app's lifecycle, as on iOS: active = an activity of the app is resumed; inactive = one is started (visible) but
   * none resumed: an activity of another app or of the system is in front without hiding it (a permission prompt, a
   * dialog-style activity), or the app is between two of its own activities; background = none is started.
   * ponytail: the last resumed activity only; with two resumed at once (multi-resume, split screen), pausing the later
   * one reads inactive while the other is still resumed.
   */
  private fun state() = if (activity != null) "active" else if (started > 0) "inactive" else "background"

  /** The soft keyboard (IME insets of the resumed activity's window), screen dp, or null. */
  private fun keyboard(): Any {
    val decor = decorOrNull ?: return JSONObject.NULL
    val ime = ViewCompat.getRootWindowInsets(decor)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom ?: 0
    if (ime <= 0) return JSONObject.NULL
    val r = screenRect(decor)
    return JSONObject().put("x", r.left / density).put("y", (r.bottom - ime) / density)
      .put("width", r.width() / density).put("height", ime / density)
  }

  /**
   * The app's own windows over its activity's, topmost first: type (modal = a Dialog, which RN's Modal and Alert are;
   * popup = a PopupWindow or another sub-window; window = any other), react (a React root in it: its content is in the
   * nodes) and rect (screen dp). null below API 29: only the activity window is known there (roots), not "none".
   */
  private fun overlays(): Any {
    if (Build.VERSION.SDK_INT < 29) return JSONObject.NULL
    val out = JSONArray()
    for (w in roots()) {
      val type = params(w)?.type ?: continue
      if (type == WindowManager.LayoutParams.TYPE_BASE_APPLICATION) continue
      out.put(JSONObject().put("type", when (type) {
        WindowManager.LayoutParams.TYPE_APPLICATION -> "modal"
        in WindowManager.LayoutParams.FIRST_SUB_WINDOW..WindowManager.LayoutParams.LAST_SUB_WINDOW -> "popup"
        else -> "window"
      }).put("react", reactRoot(w) != null).put("rect", rectOf(w)))
    }
    return out
  }

  /**
   * What PixelCopy can't read: each shown SurfaceView's visible part (its content is on a surface of its own, outside
   * the window: video, camera preview, a map, GL), screen dp, with the nearest React tag (null: none) and the index in
   * the screenshot's windows of the window it is in (one over it may hide it on screen too).
   */
  private fun surfaces(v: View, window: Int, out: JSONArray) {
    if (v.visibility != View.VISIBLE) return // the ancestors are: the recursion starts at a shown window
    if (v is SurfaceView) {
      val r = Rect()
      if (v.getGlobalVisibleRect(r)) {
        val o = IntArray(2).also { v.rootView.getLocationOnScreen(it) }
        r.offset(o[0], o[1])
        out.put(JSONObject().put("rect", JSONObject().put("x", r.left / density).put("y", r.top / density)
          .put("width", r.width() / density).put("height", r.height() / density))
          .put("tag", ancestorTags(v).opt(0) ?: JSONObject.NULL).put("window", window))
      }
      return
    }
    if (v is ViewGroup) for (i in 0 until v.childCount) surfaces(v.getChildAt(i), window, out)
  }

  private fun rectOf(v: View): JSONObject {
    val r = screenRect(v)
    return JSONObject().put("x", r.left / density).put("y", r.top / density)
      .put("width", r.width() / density).put("height", r.height() / density)
  }

  private fun isScroller(v: View) = v is ScrollView || v is HorizontalScrollView

  /** Part of the screen where [v] can be seen: its window clipped by every scrolling ancestor. */
  private fun viewport(v: View): Rect {
    val clip = screenRect(v.rootView)
    var cur = v.parent
    while (cur is View) { if (isScroller(cur) && !clip.intersect(screenRect(cur))) clip.setEmpty(); cur = cur.parent }
    return clip
  }

  private fun nearestScroller(v: View): View? {
    var cur = v.parent
    while (cur is View) { if (isScroller(cur)) return cur; cur = cur.parent }
    return null
  }

  /**
   * Visible share of the view the way Detox's toBeVisible measures it: min of Espresso isDisplayingAtLeast and
   * IsDisplayingAtLeastDetoxMatcher (visible rect ∩ every ancestor's, area capped at screen minus status + action
   * bar). Neither clips to the screen, so an edge-to-edge tab bar under the nav bar still counts. 0 = not shown.
   */
  private fun visibleRatio(v: View?): Double {
    if (v == null || !v.isShown || v.width == 0 || v.height == 0) return 0.0
    val r = Rect()
    if (!v.getGlobalVisibleRect(r)) return 0.0
    val dm = app.resources.displayMetrics
    val w = minOf(Math.abs(v.width * v.scaleX).toDouble(), dm.widthPixels.toDouble())
    val h = Math.abs(v.height * v.scaleY).toDouble()
    if (w == 0.0 || h == 0.0) return 0.0 // scaled to nothing; NaN would make JSONArray.put throw
    val espresso = r.width().toDouble() * r.height() / (w * minOf(h, dm.heightPixels.toDouble()))
    val pr = Rect()
    var p = v.parent as? View
    while (p != null) { p.getGlobalVisibleRect(pr); if (!r.intersect(pr)) return 0.0; p = p.parent as? View }
    val tv = TypedValue()
    val actionBar = if (v.context.theme.resolveAttribute(android.R.attr.actionBarSize, tv, true))
      TypedValue.complexToDimensionPixelSize(tv.data, dm) else 0
    val statusBarId = app.resources.getIdentifier("status_bar_height", "dimen", "android")
    val statusBar = if (statusBarId > 0) app.resources.getDimensionPixelSize(statusBarId) else 0
    val detox = r.width().toDouble() * r.height() / (w * minOf(h, (dm.heightPixels - statusBar - actionBar).toDouble()))
    return minOf(espresso, detox)
  }

  private fun sameRect(a: JSONObject, b: JSONObject) =
    listOf("x", "y", "width", "height").all { Math.abs(a.getDouble(it) - b.getDouble(it)) < 0.01 } // any px change: a list still
    // drifting at <0.5 dp/frame makes Android's ScrollView eat the next DOWN as "stop fling"

  /**
   * Fabric: View.id == React tag. Returns the React root of a window: ReactSurfaceView / ReactRootView, or a Modal's
   * DialogRootViewGroup. By interface, not class name: R8 renames the classes (RN ships no keep rule for them).
   */
  private fun reactRoot(v: View): ViewGroup? {
    if (v is ViewGroup && v is RootView) return v
    if (v is ViewGroup) for (i in 0 until v.childCount) reactRoot(v.getChildAt(i))?.let { return it }
    return null
  }

  private fun ancestorTags(v: View?): JSONArray {
    val out = JSONArray()
    var cur: Any? = v
    while (cur is View) { if (cur.id > 0) out.put(cur.id); cur = cur.parent }
    return out
  }

  /** Hit-test like RN's own touch dispatch, in the topmost window at the point; IME counts as an overlay. */
  private fun hitTest(xDp: Float, yDp: Float): JSONObject {
    val x = xDp * density
    val y = yDp * density
    val decor = decorOrNull ?: return JSONObject().put("covered", "no resumed activity")
    val ime = ViewCompat.getRootWindowInsets(decor)?.getInsets(WindowInsetsCompat.Type.ime())?.bottom ?: 0
    if (ime > 0 && y > screenRect(decor).bottom - ime) return JSONObject().put("covered", "keyboard")
    val win = windowAt(x, y) ?: return JSONObject().put("covered", "no window")
    val root = reactRoot(win) ?: return JSONObject().put("covered", "window ${win.javaClass.simpleName}")
    val rootLoc = IntArray(2).also { root.getLocationOnScreen(it) }
    // holder: the React view the target is in. A nested <Text> hit returns the virtual span's tag, which has no View:
    // chain = span + the text view holding it (not the topmost view under the point: that may be pointerEvents none)
    val holder = intArrayOf(root.id)
    val tag = TouchTargetHelper.findTargetTagForTouch(x - rootLoc[0], y - rootLoc[1], root, holder)
    val view = root.findViewById<View>(holder[0]) ?: root
    return JSONObject().put("tag", tag).put("class", view.javaClass.simpleName)
      .put("chain", ancestorTags(view).apply { if (view.id != tag) put(tag) })
  }

  /**
   * [v] is not covered: a touch at the centre of its visible part lands on it, a descendant, its own ancestor (v is
   * pointerEvents none), or a view of the same window that, with every parent below the common ancestor, doesn't
   * cover all of that part (a card's content drawn over the card).
   * Covered: by the keyboard, another window (Modal, dialog), or a view over all of it (sheet backdrop, a sheet whose
   * QR code took the touch). ponytail: a pointerEvents box-none wrapper on that path still counts as covering.
   */
  private fun reaches(v: View, at: JSONArray): Boolean {
    val r = Rect()
    if (!v.getGlobalVisibleRect(r)) return false
    val o = IntArray(2).also { v.rootView.getLocationOnScreen(it) }
    r.offset(o[0], o[1])
    val chain = hitTest(r.exactCenterX() / density, r.exactCenterY() / density).optJSONArray("chain") ?: return false
    val hit = (0 until chain.length()).map { chain.getInt(it) }
    hit.firstOrNull()?.let { at.put(at.length() - 1, it) }
    if (v.id in hit) return true
    val up = ancestorTags(v)
    if ((0 until up.length()).any { up.getInt(it) == hit.firstOrNull() }) return true
    val over = hit.firstOrNull()?.let { findView(it) } ?: return false
    if (over.rootView !== v.rootView) return false
    val vUp: Set<Any> = generateSequence(v.parent) { it.parent }.toSet()
    var a: Any? = over
    while (a is View && a !in vUp) { if (screenRect(a).contains(r)) return false; a = a.parent }
    return true
  }

  private fun handle(method: String, p: JSONObject, done: (Any?) -> Unit) {
    when (method) {
      // Visible share per tag (Detox semantics, see visibleRatio), for toBeInViewport and filter({ visible }).
      // hit: true (App.snapshot) adds per tag whether a touch at the centre of its visible part reaches it (null = no
      // resumed activity, can't tell), and once: focused (a window of the app has focus; false under a system
      // dialog), keyboard (IME rect or null) and screen size, all in screen dp, rects: each tag's screen rect (null =
      // not shown), state (see state()) and overlays (the app's own windows over its activity's). inputs (tags): texts, each one's text as it is natively (an uncontrolled input's too), masked for the
      // tags in secret (passwords never leave the device); null = no text field there.
      "Layout.visibility" -> {
        val tags = p.getJSONArray("tags")
        val withHit = p.optBoolean("hit")
        val out = JSONArray()
        val shown = JSONArray() // in a window and not hidden: what Detox/Espresso can match (screens below are not)
        val hits = JSONArray()
        val at = JSONArray() // tag the touch at the centre landed on (null = none): the runner maps it to the React tree
        val rects = JSONArray()
        for (i in 0 until tags.length()) {
          val v = if (tags.isNull(i)) null else findView(tags.getInt(i))
          val ratio = visibleRatio(v)
          out.put(ratio)
          shown.put(v?.isShown == true)
          if (withHit) {
            at.put(JSONObject.NULL)
            hits.put(if (ratio == 0.0) false else if (decorOrNull == null) JSONObject.NULL else reaches(v!!, at))
            rects.put(if (ratio == 0.0) JSONObject.NULL else rectOf(v!!))
          }
        }
        val res = JSONObject().put("ratios", out).put("shown", shown)
        p.optJSONArray("inputs")?.let { inputs ->
          val secret = p.optJSONArray("secret")?.let { a -> (0 until a.length()).map { a.optInt(it) }.toSet() } ?: emptySet()
          val texts = JSONArray()
          for (i in 0 until inputs.length()) {
            val et = findView(inputs.optInt(i))?.let { editTextIn(it) }
            texts.put(if (et == null) JSONObject.NULL else if (inputs.optInt(i) in secret) (if (et.text.isEmpty()) "" else "••••••••") else et.text.toString())
          }
          res.put("texts", texts)
        }
        if (withHit) {
          val win = decorOrNull ?: roots().lastOrNull() // the activity window is the bottom one
          res.put("hit", hits).put("at", at).put("rects", rects).put("focused", roots().any { it.hasWindowFocus() }).put("keyboard", keyboard())
            .put("state", state()).put("overlays", overlays())
            .put("screen", JSONObject().put("width", (win?.width ?: 0) / density).put("height", (win?.height ?: 0) / density)
              .put("density", density))
        }
        done(res)
      }

      // Detox scrollTo(edge): jump the scroll view to its start/end (programmatic, like Detox's edge scroll).
      // scrollTo to the exact end, not fullScroll(): that one smooth-scrolls and moves focus (opens the IME next to a
      // TextInput). ReactScrollView.scrollTo also updates Fabric's scroll state.
      "Input.scrollToEdge" -> {
        val sv = findView(p.getInt("tag"))
        val end = p.getString("edge") in setOf("bottom", "right")
        val content = (sv as? ViewGroup)?.getChildAt(0)
        when (sv) {
          is ScrollView -> sv.scrollTo(0, if (end && content != null) maxOf(0, content.height - (sv.height - sv.paddingTop - sv.paddingBottom)) else 0)
          is HorizontalScrollView -> sv.scrollTo(if (end && content != null) maxOf(0, content.width - (sv.width - sv.paddingLeft - sv.paddingRight)) else 0, 0)
          else -> { done(JSONObject().put("ok", false).put("reason", "not a scroll view")); return }
        }
        // 2 frames, like Input.scroll: the scroll events reach the JS queue before the runner queries again
        onFrame(done) { onFrame(done) { done(JSONObject().put("ok", true)) } }
      }

      // Actionability, native half: exists natively, stable across 2 frames, receives events at center.
      "Action.check" -> {
        val tag = p.getInt("tag")
        val tags = p.getJSONArray("tags").let { a -> (0 until a.length()).map { a.optInt(it) }.toSet() }
        val v = findView(tag)
        if (v == null || !v.isShown) { done(JSONObject().put("ok", false).put("reason", "not mounted natively")); return }
        // a just-shown window (Modal = Dialog) gets its final layout (insets) only around the time WM focuses it;
        // 2 stable frames before that can still be the provisional position (measured: shift ~36 dp, focus +~130 ms)
        if (!v.rootView.hasWindowFocus()) { done(JSONObject().put("ok", false).put("reason", "window not focused")); return }
        val r1 = rectOf(v)
        onFrame(done) {
          val r2 = rectOf(v)
          if (!sameRect(r1, r2)) { done(JSONObject().put("ok", false).put("reason", "not stable").put("r1", r1).put("r2", r2)); return@onFrame }
          // at (Detox tap(point), Playwright position): that point from the view's top-left instead of its centre
          val at = p.optJSONObject("at")
          val w = r2.getDouble("width")
          val h = r2.getDouble("height")
          val ax = at?.getDouble("x") ?: (w / 2)
          val ay = at?.getDouble("y") ?: (h / 2)
          if (at != null && (ax < 0 || ay < 0 || ax >= w || ay >= h)) {
            done(JSONObject().put("ok", false).put("reason", "point ($ax, $ay) outside the element ($w x $h)"))
            return@onFrame
          }
          val cx = (r2.getDouble("x") + ax).toFloat()
          val cy = (r2.getDouble("y") + ay).toFloat()
          // viewport: centre must be on screen and not clipped by a scroll view; delta tells the runner where to scroll
          val vp = viewport(v)
          if (!vp.contains((cx * density).toInt(), (cy * density).toInt())) {
            val sv = nearestScroller(v)?.let { viewport(it).apply { intersect(screenRect(it)) } }
            done(JSONObject().put("ok", false).put("reason", "not in viewport").put("rect", r2)
              .put("delta", sv?.let { cy - it.exactCenterY() / density } ?: 0f)
              .put("dx", sv?.let { cx - it.exactCenterX() / density } ?: 0f))
            return@onFrame
          }
          val hit = hitTest(cx, cy)
          val chain = hit.optJSONArray("chain")
          val receives = chain != null && (0 until chain.length()).any { chain.getInt(it) in tags }
          done(JSONObject().put("ok", receives).put("point", JSONObject().put("x", cx).put("y", cy)).put("rect", r2)
            .put("hit", hit).put("reason", if (receives) null else "covered by ${hit.opt("class") ?: hit.opt("covered")} (tag ${hit.opt("tag")}) at ($cx, $cy)"))
        }
      }

      // took: the innermost React view under the point (hit-test before the DOWN), null = none (another window's)
      "Input.tap" -> {
        val x = p.getDouble("x").toFloat() * density
        val y = p.getDouble("y").toFloat() * density
        val win = windowAt(x, y) ?: error("no window at (${x / density}, ${y / density})")
        val took = hitTest(x / density, y / density).optJSONArray("chain")?.opt(0) ?: JSONObject.NULL
        val (f, end) = fingerDown(win, x, y, done)
        // hold = until next frame (~16 ms), enough for Pressable / gesture handlers to see DOWN
        onFrame(end) {
          move(f, MotionEvent.ACTION_UP, x, y)
          end(JSONObject().put("ok", true).put("took", took))
        }
      }

      // Scroll = a real drag on the scroll view: DOWN, eased MOVEs (one per frame), finger held still (MOVEs at the
      // end point) for > 100 ms = VelocityTracker's horizon, then UP. Velocity at UP is 0: no fling, deterministic.
      // dy (dp) = how far content should move up (positive = reveal content below); dx instead: left (positive = reveal
      // content on the right), for a HorizontalScrollView.
      "Input.scroll" -> {
        val sv = findView(p.getInt("tag"))
        // JS commit can be ~1 frame ahead of the native mount: not ready yet, the runner retries next frame
        if (sv == null || !sv.isShown) { done(JSONObject().put("ok", false).put("reason", "scroll view not mounted natively")); return }
        // Rect.intersect leaves the rect as it was when there is no overlap
        val vp = viewport(sv)
        if (!vp.intersect(screenRect(sv)) || vp.isEmpty) { done(JSONObject().put("ok", false).put("reason", "scroll view not on screen")); return }
        val slop = ViewConfiguration.get(sv.context).scaledTouchSlop
        val horizontal = p.has("dx")
        val want = p.getDouble(if (horizontal) "dx" else "dy").toFloat() * density
        // 0 would put DOWN and UP on one point: a tap on whatever is under it
        if (want == 0f) { done(JSONObject().put("ok", false).put("reason", "dx/dy is 0, nothing to scroll")); return }
        val start = sv.scrollX to sv.scrollY
        // the first MOVE goes just past the touch slop: ScrollView starts dragging on it but doesn't scroll by it (a
        // child had the DOWN: onInterceptTouchEvent drops that whole move; none: onTouchEvent subtracts the slop)
        val amount = (Math.abs(want) + slop + 1).coerceAtMost((if (horizontal) vp.width() else vp.height()) * 0.8f) * Math.signum(want)
        val q = (slop + 1) / Math.abs(amount)
        // the drag: (x0, y0) -> (x1, y1) through the visible centre, along the axis
        val (ax, ay) = if (horizontal) amount / 2 to 0f else 0f to amount / 2
        val x0 = vp.exactCenterX() + ax
        val y0 = vp.exactCenterY() + ay
        val x1 = vp.exactCenterX() - ax
        val y1 = vp.exactCenterY() - ay
        val hit = hitTest(x0 / density, y0 / density).optJSONArray("chain")
        if (hit == null || (0 until hit.length()).none { hit.getInt(it) == sv.id }) {
          done(JSONObject().put("ok", false).put("reason", "scroll view covered at start point")); return
        }
        val win = windowAt(x0, y0) ?: error("no window at the scroll view")
        val (f, end) = fingerDown(win, x0, y0, done)
        val moves = p.optInt("moves", 6).takeIf { it > 0 } ?: 6
        var frame = 0
        var lastMove = f.down
        Choreographer.getInstance().postFrameCallback(object : Choreographer.FrameCallback {
          override fun doFrame(t: Long) = guard(end) {
            frame++
            val now = SystemClock.uptimeMillis()
            if (frame <= moves + 1) {
              val k = q + (1 - q) * (1 - (1 - (frame - 1f) / moves).let { it * it }) // slop, then ease-out
              move(f, MotionEvent.ACTION_MOVE, x0 + (x1 - x0) * k, y0 + (y1 - y0) * k)
              lastMove = now
            } else if (now - lastMove < 110) {
              move(f, MotionEvent.ACTION_MOVE, x1, y1)
            } else {
              move(f, MotionEvent.ACTION_UP, x1, y1)
              // 2 frames: lets the scroll events of the UP (momentum begin) reach the JS queue before the runner
              // queries again, so the "scroll view animating" check cannot miss them
              // moved: false = the drag happened but the content didn't move (at its end), the runner stops scrolling
              // from / to: the drag's start and end point (dp), for the runner's touch event. by: how far the content
              // moved along the axis (dp, the sign of dx / dy)
              onFrame(end) { onFrame(end) { end(JSONObject().put("ok", true).put("px", amount).put("moved", (sv.scrollX to sv.scrollY) != start)
                .put("by", ((if (horizontal) sv.scrollX - start.first else sv.scrollY - start.second) / density).toDouble())
                .put("from", JSONObject().put("x", x0 / density).put("y", y0 / density))
                .put("to", JSONObject().put("x", x1 / density).put("y", y1 / density))) } }
              return@guard
            }
            Choreographer.getInstance().postFrameCallback(this)
          }
        })
      }

      // Text via the IME path (InputConnection), not by setting props. replace = select all first (Playwright fill).
      "Input.typeText" -> {
        // the window that has window focus: popups never get it, but keep a focused view of their own (Samsung's text
        // selection toolbar after select-all: a focused RelativeLayout above the activity). No app window has it under a
        // system window (ANR dialog, notification shade): then any focused EditText, which a popup's view never is.
        val focused = roots().firstOrNull { it.hasWindowFocus() }?.findFocus()
          ?: roots().mapNotNull { it.findFocus() }.firstOrNull { it is EditText }
        if (focused !is EditText) { done(JSONObject().put("ok", false).put("reason", "focused: ${focused?.javaClass?.simpleName}")); return }
        val want = p.optJSONArray("tags")?.let { t -> (0 until t.length()).map { t.optInt(it) } }
        if (want != null && focused.id !in want) { done(JSONObject().put("ok", false).put("reason", "focus still on tag ${focused.id}")); return }
        val ic = focused.onCreateInputConnection(EditorInfo()) ?: error("no InputConnection")
        // commitText replaces the composing region when there is one, and the IME (Gboard) marks the word before the
        // cursor as composing a moment after text changes: typed one character at a time, "@" replaced "ala"
        ic.finishComposingText()
        if (p.optBoolean("replace")) ic.setSelection(0, focused.text.length)
        ic.commitText(p.getString("text"), 1)
        done(JSONObject().put("ok", true).put("focusedTag", focused.id))
      }

      // fill on a text input no tap can reach: focus it the way a tap would (iOS: alpha 0; Android never reports it
      // today, but both agents answer the same methods)
      "Input.focus" -> {
        val et = findView(p.getInt("tag"))?.let { editTextIn(it) }
        val ok = et?.requestFocus() == true
        if (ok) (app.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager).showSoftInput(et, 0)
        done(JSONObject().put("ok", ok))
      }

      // What a user does when the soft keyboard covers the next target (Detox's replaceText never opens it)
      "Input.hideKeyboard" -> {
        val imm = app.getSystemService(Context.INPUT_METHOD_SERVICE) as InputMethodManager
        val hidden = roots().any { imm.hideSoftInputFromWindow(it.windowToken, 0) }
        done(JSONObject().put("ok", hidden))
      }

      // The back button, in-process (~ms instead of `adb shell input keyevent 4`'s process start), to the window that
      // has focus: the activity, or a Modal's Dialog (closes like a real back: onRequestClose). First as a key event
      // (what the system sends without predictive back; a Modal's OnKeyListener takes it either way), then, when nothing
      // took it (predictive back: targetSdk 36 on Android 16 never calls onBackPressed from a key), the window's
      // OnBackPressedDispatcher, which the system's OnBackInvokedCallback would call. On the root screen that ends like a
      // real back too (RN: JS has no handler → invokeDefaultOnBackPressed → the task goes to the background).
      // ok: false = do it the system's way (adb keyevent): no window of the app has focus (system dialog), the keyboard is
      // up (a real back closes the IME, which an in-process event never reaches), or nothing in the window took it.
      // ponytail: non-predictive back with an enabled androidx callback goes key-first, i.e. through
      // Activity.onBackPressed like a real key; the dispatcher only runs if that one returns unhandled.
      "Input.back" -> {
        val win = roots().firstOrNull { it.hasWindowFocus() }
          ?: run { done(JSONObject().put("ok", false).put("reason", "no window of the app has focus")); return }
        if (ViewCompat.getRootWindowInsets(win)?.isVisible(WindowInsetsCompat.Type.ime()) == true) {
          done(JSONObject().put("ok", false).put("reason", "keyboard on screen")); return
        }
        val t = SystemClock.uptimeMillis()
        val key = { action: Int -> win.dispatchKeyEvent(KeyEvent(t, SystemClock.uptimeMillis(), action, KeyEvent.KEYCODE_BACK, 0, 0,
          KeyCharacterMap.VIRTUAL_KEYBOARD, 0, KeyEvent.FLAG_FROM_SYSTEM or KeyEvent.FLAG_VIRTUAL_HARD_KEY, InputDevice.SOURCE_KEYBOARD)) }
        key(KeyEvent.ACTION_DOWN)
        val via = if (key(KeyEvent.ACTION_UP)) "key" else win.findViewTreeOnBackPressedDispatcherOwner()?.let {
          it.onBackPressedDispatcher.onBackPressed(); "dispatcher"
        }
        done(if (via == null) JSONObject().put("ok", false).put("reason", "back not handled by ${win.javaClass.simpleName}")
          else JSONObject().put("ok", true).put("via", via).put("window", win.javaClass.simpleName))
      }

      // Draw clock for the runner's idle wait: ms since any window of the app last drew (idleMs) and how many draws
      // so far. A draw = a frame that changed something on screen: a mount, a native-driver / Reanimated animation,
      // a fling, a fragment transition (none of which commits in React). Windows are watched from their first poll on;
      // a window seen for the first time counts as just drawn (a Modal that opened since the last poll).
      // A drawable animating on the RenderThread draws no UI frame (see animating): changing now, busy names it.
      // net: image loads in flight (see images), as the JS agent's requests: ms, url, image: true.
      "Agent.ping" -> {
        hookImages(0)
        val roots = roots()
        for (r in roots) if (drawWatched.put(r, true) == null) {
          r.viewTreeObserver.addOnDrawListener { draws++; lastDraw = SystemClock.uptimeMillis() }
          lastDraw = SystemClock.uptimeMillis()
        }
        val busy = roots.firstNotNullOfOrNull { animating(it) }
        val now = SystemClock.uptimeMillis()
        val net = JSONArray(images.values.sortedBy { it.second }.take(100).map { (url, at) ->
          JSONObject().put("ms", now - at).put("url", url).put("image", true)
        })
        done(JSONObject().put("draws", draws).put("idleMs", if (busy != null) 0 else now - lastDraw)
          .put("busy", busy ?: JSONObject.NULL).put("net", net))
      }

      // The app's own windows, bottom-up, composed as on screen, as PNG base64 (iOS: same). No system UI: status bar
      // icons, navigation bar, keyboard (another process), system dialogs. scale: px per dp (default 1). With what is
      // on screen but not in the picture, as of the start: focused false / state not active (a window of another process
      // in front), keyboard, surfaces.
      "Page.screenshot" -> screenshot(p.optDouble("scale", 1.0).takeIf { it > 0 }?.toFloat() ?: 1f, done)

      else -> error("unknown method $method")
    }
  }

  /**
   * The first view in [v] (a shown window root) with a running Animatable drawable, for the draw clock: an
   * AnimatedVectorDrawable (an indeterminate ProgressBar, i.e. RN's ActivityIndicator) animates on the RenderThread,
   * so no draw listener fires. As on iOS, not one that is visible = GONE / INVISIBLE, transparent itself or through an
   * ancestor (a loading overlay faded out but mounted), or entirely off screen. ponytail: one covered by another view
   * still counts (no occlusion check, iOS neither). Runs on every ping: no allocation until one is found.
   */
  private fun animating(v: View): String? {
    if (v.visibility != View.VISIBLE || v.alpha < 0.01f) return null
    val d = running((v as? ProgressBar)?.takeIf { it.isIndeterminate }?.indeterminateDrawable)
      ?: running((v as? ImageView)?.drawable) ?: running(v.background) ?: running(v.foreground)
    // the view's React tag: its own, else its nearest tagged ancestor's (RN's ProgressBar sits in a tagged container)
    if (d != null && visibleRatio(v) > 0)
      return "${v.javaClass.simpleName} tag ${ancestorTags(v).opt(0)} animating ${d.javaClass.simpleName}" +
        if (v is ProgressBar) " in a loop" else ""
    if (v is ViewGroup) for (i in 0 until v.childCount) animating(v.getChildAt(i))?.let { return it }
    return null
  }

  private fun running(d: Drawable?) = d?.takeIf { it is Animatable && it.isRunning }

  private val shot by lazy { Handler(HandlerThread("mantis-screenshot").apply { start() }.looper) }

  /**
   * Each window read back by PixelCopy (what the GPU drew: hardware layers, TextureView; not a SurfaceView's own
   * surface), then scaled, composed and PNG-encoded on [shot]: the UI thread only starts the copies.
   * PixelCopy needs API 34 for any window (Dialog, popup), 26 for the activity's; a window it can't copy is drawn
   * by View.draw on the UI thread (`fallbacks`; it throws on a hardware Bitmap in the window). Below API 29 roots()
   * has the activity window only. A dimming window (FLAG_DIM_BEHIND: an AlertDialog) dims what is under it.
   */
  private fun screenshot(scale: Float, done: (Any?) -> Unit) {
    val k = scale / density
    val size = Point().also { @Suppress("DEPRECATION") (app.getSystemService(Context.WINDOW_SERVICE) as WindowManager).defaultDisplay.getRealSize(it) }
    class Layer(val win: View) {
      val at = IntArray(2).also { win.getLocationOnScreen(it) }
      val dim = (win.layoutParams as? WindowManager.LayoutParams)?.takeIf { it.flags and WindowManager.LayoutParams.FLAG_DIM_BEHIND != 0 }?.dimAmount ?: 0f
      var bmp: Bitmap? = null
    }
    val layers = roots().filter { it.width > 0 && it.height > 0 }.reversed().map { Layer(it) }
    val surfaces = JSONArray().also { a -> layers.forEachIndexed { i, l -> surfaces(l.win, i, a) } }
    val facts = JSONObject().put("focused", roots().any { it.hasWindowFocus() }).put("state", state())
      .put("keyboard", keyboard()).put("surfaces", surfaces)
    val compose = { fallbacks: Int ->
      val out = Bitmap.createBitmap((size.x * k).roundToInt(), (size.y * k).roundToInt(), Bitmap.Config.ARGB_8888)
      val png = try {
        val c = Canvas(out)
        c.drawColor(Color.BLACK)
        val paint = Paint(Paint.FILTER_BITMAP_FLAG)
        for (l in layers) {
          if (l.dim > 0) c.drawColor(Color.argb((l.dim * 255).roundToInt(), 0, 0, 0))
          val b = l.bmp ?: continue
          // a surface is larger than its window by its insets (an elevated dialog's shadow), the same on every side
          c.drawBitmap(b, Matrix().apply {
            setTranslate(l.at[0] - (b.width - l.win.width) / 2f, l.at[1] - (b.height - l.win.height) / 2f)
            postScale(k, k)
          }, paint)
        }
        java.io.ByteArrayOutputStream().also { out.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
      } finally {
        out.recycle() // ~10 MB a window at full resolution: don't leave it to the GC between screenshots
        layers.forEach { it.bmp?.recycle() }
      }
      done(facts.put("ok", true).put("fallbacks", fallbacks)
        .put("windows", JSONArray(layers.map { it.win.javaClass.simpleName })).put("png", Base64.encodeToString(png, Base64.NO_WRAP)))
    }
    // after the last copy: the windows PixelCopy couldn't read drawn on the UI thread, then composed on [shot]
    val finish = { main.post { guard(done) {
      val missing = layers.filter { it.bmp == null }
      for (l in missing) l.bmp = Bitmap.createBitmap(l.win.width, l.win.height, Bitmap.Config.ARGB_8888).also { l.win.draw(Canvas(it)) }
      shot.post { guard(done) { compose(missing.size) } }
    } } }
    var pending = layers.size
    val copied = { l: Layer, b: Bitmap? -> l.bmp = b; if (--pending == 0) finish() } // on [shot]
    for (l in layers) if (!pixelCopy(l.win) { copied(l, it) }) shot.post { copied(l, null) }
    if (layers.isEmpty()) finish()
  }

  /** Starts a PixelCopy of [win]'s window: [cb] on [shot], with its surface (insets included) or null. false = not on this API. */
  private fun pixelCopy(win: View, cb: (Bitmap?) -> Unit): Boolean {
    if (Build.VERSION.SDK_INT >= 34) return runCatching {
      PixelCopy.request(PixelCopy.Request.Builder.ofWindow(win).build(), { shot.post(it) }) {
        cb(if (it.status == PixelCopy.SUCCESS) it.bitmap else null)
      }
    }.isSuccess
    val w = activity?.window?.takeIf { it.decorView === win && Build.VERSION.SDK_INT >= 26 } ?: return false
    val b = Bitmap.createBitmap(win.width, win.height, Bitmap.Config.ARGB_8888)
    return runCatching { PixelCopy.request(w, b, { cb(if (it == PixelCopy.SUCCESS) b else null) }, shot) }.isSuccess
  }

  private val drawWatched = java.util.WeakHashMap<View, Boolean>()
  private var draws = 0
  private var lastDraw = SystemClock.uptimeMillis()

  private fun editTextIn(v: View): EditText? {
    if (v is EditText) return v
    if (v is ViewGroup) for (i in 0 until v.childCount) editTextIn(v.getChildAt(i))?.let { return it }
    return null
  }

  /** x, y in screen px; delivered to [win]'s root view in its own coordinates. */
  private fun touch(win: View, down: Long, now: Long, action: Int, x: Float, y: Float) {
    val l = IntArray(2).also { win.getLocationOnScreen(it) }
    val ev = MotionEvent.obtain(down, now, action, x - l[0], y - l[1], 0)
    ev.source = InputDevice.SOURCE_TOUCHSCREEN
    win.dispatchTouchEvent(ev)
    ev.recycle()
  }
}

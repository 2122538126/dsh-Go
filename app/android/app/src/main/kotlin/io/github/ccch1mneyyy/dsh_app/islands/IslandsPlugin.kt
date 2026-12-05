package io.github.ccch1mneyyy.dsh_app.islands

import android.app.ActivityManager
import android.app.AlertDialog
import android.app.DownloadManager
import android.content.ComponentCallbacks2
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.res.Configuration
import android.os.Debug
import android.net.Uri
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.webkit.CookieManager
import android.webkit.URLUtil
import android.webkit.WebView
import android.widget.Toast
import androidx.webkit.WebViewCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

/**
 * Web islands, Android side: MethodChannel `dsh/islands` (lib/ui/plugins/islands/island_platform.dart).
 *
 * - `device` → `{totalMem, availMem, lowRam, webView}` for the island budget.
 * - `attach {id, dark, textZoom}` takes over webview_flutter's WebView `id`
 *   (`AndroidWebViewController.webViewIdentifier`): dark mode, text zoom, renderer-crash guard.
 * - `setDark`, `setTextZoom`, `pause`, `resume`, `destroy` `{id, …}`; `appPss` → kB.
 *
 * Calls back `rendererGone {id, crashed}` and `trimMemory {level}`.
 */
class IslandsPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ComponentCallbacks2 {
    private var binding: FlutterPlugin.FlutterPluginBinding? = null
    private var methods: MethodChannel? = null
    private var context: Context? = null
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        this.binding = binding
        context = binding.applicationContext
        methods = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
        binding.applicationContext.registerComponentCallbacks(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        binding.applicationContext.unregisterComponentCallbacks(this)
        methods?.setMethodCallHandler(null)
        methods = null
        this.binding = null
        context = null
    }

    /** 页面里的下载交给系统 DownloadManager：文件进公共「下载」目录，带网页 cookie。 */
    private fun setUpDownloads(view: WebView) {
        view.setDownloadListener { url, userAgent, contentDisposition, mimetype, _ ->
            download(view.context, url, userAgent, contentDisposition, mimetype)
        }
    }

    private fun download(context: Context, url: String, userAgent: String?, contentDisposition: String?, mime: String?) {
        try {
            val name = URLUtil.guessFileName(url, contentDisposition, mime)
            val request = DownloadManager.Request(Uri.parse(url))
                .setNotificationVisibility(DownloadManager.Request.VISIBILITY_VISIBLE_NOTIFY_COMPLETED)
                .setDestinationInExternalPublicDir(Environment.DIRECTORY_DOWNLOADS, name)
                .setTitle(name)
            if (!userAgent.isNullOrEmpty()) request.addRequestHeader("User-Agent", userAgent)
            if (!mime.isNullOrEmpty()) request.setMimeType(mime)
            CookieManager.getInstance().getCookie(url)?.let { request.addRequestHeader("Cookie", it) }
            val manager = context.getSystemService(Context.DOWNLOAD_SERVICE) as DownloadManager
            manager.enqueue(request)
            toast(context, "开始下载：$name")
        } catch (e: Exception) {
            toast(context, "下载失败：${e.message ?: "未知原因"}")
        }
    }

    /** 长按链接 / 图片给个小菜单；长按文字仍走 WebView 自己的选择。 */
    private fun setUpLongPress(view: WebView) {
        view.setOnLongClickListener {
            val result = view.hitTestResult
            val extra = result.extra
            when (result.type) {
                WebView.HitTestResult.SRC_ANCHOR_TYPE, WebView.HitTestResult.ANCHOR_TYPE -> {
                    if (extra.isNullOrEmpty()) return@setOnLongClickListener false
                    showMenu(view, arrayOf("在新标签页打开", "复制链接"), extra, image = false)
                    true
                }
                WebView.HitTestResult.IMAGE_TYPE -> {
                    if (extra.isNullOrEmpty()) return@setOnLongClickListener false
                    showMenu(view, arrayOf("保存图片", "复制图片地址"), extra, image = true)
                    true
                }
                WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE -> {
                    if (extra.isNullOrEmpty()) return@setOnLongClickListener false
                    showMenu(view, arrayOf("在新标签页打开", "复制链接"), extra, image = false)
                    true
                }
                else -> false
            }
        }
    }

    private fun showMenu(view: WebView, items: Array<String>, url: String, image: Boolean) {
        val context = view.context
        runCatching {
            AlertDialog.Builder(context)
                .setItems(items) { _, which ->
                    when {
                        image && which == 0 -> download(context, url, null, null, "image/*")
                        image -> copy(context, url)
                        which == 0 -> main.post { methods?.invokeMethod("openLink", mapOf("url" to url)) }
                        else -> copy(context, url)
                    }
                }
                .show()
        }.onFailure { toast(context, "打不开菜单") }
    }

    private fun copy(context: Context, text: String) {
        runCatching {
            val manager = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
            manager.setPrimaryClip(ClipData.newPlainText("链接", text))
            toast(context, "已复制")
        }
    }

    private fun toast(context: Context, text: String) {
        runCatching { Toast.makeText(context, text, Toast.LENGTH_SHORT).show() }
    }

    private fun webView(call: MethodCall): Pair<Long, WebView>? {
        val id = IslandPolicy.webViewId(call.argument<Any>("id")) ?: return null
        val binding = binding ?: return null
        val view = runCatching { WebViewFlutterAndroidExternalApi.getWebView(binding, id) }.getOrNull() ?: return null
        return id to view
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "device" -> result.success(device())
            "appPss" -> result.success(Debug.getPss().toInt())
            "attach" -> {
                val (id, view) = webView(call) ?: return result.success(false)
                Log.i(TAG, "attach $id textZoom(default)=${view.settings.textZoom}")
                IslandWebViews.enablePersistence(view)
                setUpDownloads(view)
                setUpLongPress(view)
                IslandWebViews.setDark(view, call.argument<Boolean>("dark") == true)
                call.argument<Int>("textZoom")?.let { IslandWebViews.setTextZoom(view, it) }
                IslandWebViews.guard(view) { crashed ->
                    Log.w(TAG, "renderer gone (crashed=$crashed) for island $id")
                    main.post { methods?.invokeMethod("rendererGone", mapOf("id" to id, "crashed" to crashed)) }
                }
                result.success(true)
            }
            "setDark" -> {
                webView(call)?.let { (_, view) -> IslandWebViews.setDark(view, call.argument<Boolean>("dark") == true) }
                result.success(null)
            }
            "setTextZoom" -> {
                val zoom = call.argument<Int>("zoom")
                webView(call)?.let { (_, view) -> if (zoom != null) IslandWebViews.setTextZoom(view, zoom) }
                result.success(null)
            }
            "pause" -> {
                webView(call)?.second?.onPause()
                result.success(null)
            }
            "resume" -> {
                webView(call)?.second?.onResume()
                result.success(null)
            }
            "destroy" -> {
                webView(call)?.let { (_, view) -> runCatching { IslandWebViews.destroy(view) } }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun device(): Map<String, Any?> {
        val ctx = context ?: return emptyMap()
        val am = ctx.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo().also { am.getMemoryInfo(it) }
        val provider = runCatching { WebViewCompat.getCurrentWebViewPackage(ctx) }.getOrNull()
        return mapOf(
            "totalMem" to info.totalMem,
            "availMem" to info.availMem,
            "lowRam" to am.isLowRamDevice,
            "webView" to provider?.let { "${it.packageName} ${it.versionName}" },
        )
    }

    override fun onTrimMemory(level: Int) {
        if (IslandPolicy.forwardsTrim(level)) methods?.invokeMethod("trimMemory", mapOf("level" to level))
    }

    override fun onConfigurationChanged(newConfig: Configuration) {}

    @Deprecated("Deprecated in Java")
    override fun onLowMemory() {
        methods?.invokeMethod("trimMemory", mapOf("level" to IslandPolicy.TRIM_COMPLETE))
    }

    companion object {
        private const val CHANNEL = "dsh/islands"
        private const val TAG = "DshIslands"
    }
}

package cn.wenxiang.wenxiang

import android.content.Intent
import android.media.AudioManager
import android.os.Build
import android.os.Bundle
import androidx.core.content.FileProvider
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingSave: Pair<java.io.File, MethodChannel.Result>? = null

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != 49103) {
            super.onActivityResult(requestCode, resultCode, data)
            return
        }
        val (file, result) = pendingSave ?: return
        pendingSave = null
        val target = data?.data
        if (resultCode != RESULT_OK || target == null) {
            result.success(true) // user cancelled
            return
        }
        Thread {
            val saved = runCatching {
                require(target.scheme == "content")
                requireNotNull(contentResolver.openOutputStream(target)).use { out ->
                    file.inputStream().use { it.copyTo(out) }
                }
            }.isSuccess
            runOnUiThread { result.success(saved) }
        }.start()
    }

    private var callPcm: CallPcmOutput? = null

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        callPcm?.dispose()
        callPcm = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        keepScreenOnWhileVisible()
    }

    override fun onResume() {
        super.onResume()
        keepScreenOnWhileVisible()
        SyncService.activityVisible = true
    }

    /** Screen stays on only while this window is visible. Background still follows the system timeout. */
    private fun keepScreenOnWhileVisible() {
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun onPause() {
        SyncService.activityVisible = false
        super.onPause()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "cn.wenxiang.wenxiang/save_file")
            .setMethodCallHandler { call, result ->
                val source = java.io.File(call.argument<String>("file").orEmpty()).canonicalFile
                val downloadRoot = java.io.File(cacheDir, "device-downloads").canonicalFile
                val valid = source.parentFile?.parentFile == downloadRoot &&
                    source.name.matches(Regex("data(?:[.][a-z0-9]{1,16})?")) && source.isFile
                if (!valid) {
                    result.success(false)
                } else when (call.method) {
                    "save" -> if (pendingSave != null) {
                        result.success(false)
                    } else {
                        pendingSave = source to result
                        try {
                            startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = call.argument<String>("mime")
                                putExtra(Intent.EXTRA_TITLE, call.argument<String>("name"))
                            }, 49103)
                        } catch (_: Exception) {
                            pendingSave = null
                            result.success(false)
                        }
                    }
                    "open" -> try {
                        val content = FileProvider.getUriForFile(
                            this,
                            "$packageName.files",
                            source,
                            call.argument<String>("name") ?: source.name,
                        )
                        startActivity(Intent(Intent.ACTION_VIEW).apply {
                            setDataAndType(content, call.argument<String>("mime"))
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        })
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                    else -> result.notImplemented()
                }
            }
        callPcm = CallPcmOutput(flutterEngine.dartExecutor.binaryMessenger)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "cn.wenxiang.wenxiang/audio_route",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "resetToMediaPlayback" -> {
                    val am = getSystemService(AUDIO_SERVICE) as AudioManager
                    try {
                        am.stopBluetoothSco()
                        am.isBluetoothScoOn = false
                    } catch (_: Exception) {
                    }
                    am.mode = AudioManager.MODE_NORMAL
                    am.isSpeakerphoneOn = false
                    volumeControlStream = AudioManager.STREAM_MUSIC
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "cn.wenxiang.wenxiang/background_work",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val mic = call.argument<Boolean>("microphone") == true
                    val intent = Intent(this, PlaybackService::class.java)
                        .putExtra("microphone", mic)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(null)
                }
                "stop" -> {
                    stopService(Intent(this, PlaybackService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "cn.wenxiang.wenxiang/background_sync",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val intent = Intent(this, SyncService::class.java)
                        .putExtra("baseUrl", call.argument<String>("baseUrl"))
                        .putExtra("protected", call.argument<Boolean>("protected") == true)
                        .putExtra("apiKey", call.argument<String>("apiKey"))
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        startForegroundService(intent)
                    } else {
                        startService(intent)
                    }
                    result.success(null)
                }
                "stop" -> {
                    stopService(Intent(this, SyncService::class.java))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }
}

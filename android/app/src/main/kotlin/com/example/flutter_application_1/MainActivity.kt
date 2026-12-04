package com.example.flutter_application_1

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.VibrationAttributes
import android.os.VibrationEffect
import android.os.Vibrator
import android.provider.Settings
import android.speech.tts.TextToSpeech
import java.util.Locale
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var pendingSpeech: String? = null

    private fun speak(text: String) {
        val engine = tts
        if (engine != null && ttsReady) {
            engine.speak(text, TextToSpeech.QUEUE_FLUSH, null, "ringularity")
            return
        }
        pendingSpeech = text
        if (engine == null) {
            tts = TextToSpeech(applicationContext) { status ->
                ttsReady = status == TextToSpeech.SUCCESS
                if (ttsReady) {
                    tts?.language = Locale.getDefault()
                    pendingSpeech?.let { tts?.speak(it, TextToSpeech.QUEUE_FLUSH, null, "ringularity") }
                    pendingSpeech = null
                }
            }
        }
    }

    override fun onDestroy() {
        tts?.shutdown()
        tts = null
        super.onDestroy()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Kerv voice bridge to Hermes (Keystore-signed requests; all work runs on
        // VoiceBridgeClient's background thread, results posted to main).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/voice")
            .setMethodCallHandler { call, result ->
                val ctx = applicationContext
                fun <T> reply(work: () -> T) = VoiceBridgeClient.runAsync(work) { r, e ->
                    if (e != null) result.error(e.code, e.message, null) else result.success(r)
                }
                when (call.method) {
                    "isEnrolled" -> reply { VoiceBridgeClient.isEnrolled(ctx) }
                    "enroll" -> {
                        val secret = (call.argument<String>("secret") ?: "").toCharArray()
                        reply { VoiceBridgeClient.enroll(ctx, secret) }
                    }
                    "reset" -> reply { VoiceBridgeClient.resetPairing(ctx); true }
                    "submit" -> {
                        val path = call.argument<String>("path") ?: ""
                        val mime = call.argument<String>("mime") ?: "audio/wav"
                        reply { VoiceBridgeClient.submit(ctx, path, mime) }
                    }
                    "poll" -> {
                        val id = call.argument<String>("id") ?: ""
                        reply { VoiceBridgeClient.poll(ctx, id) }
                    }
                    "selfTest" -> reply { VoiceBridgeClient.selfTest(ctx) }
                    else -> result.notImplemented()
                }
            }
        // Android built-in text-to-speech (Hermes replies spoken on the phone).
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/tts")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "speak" -> { speak(call.argument<String>("text") ?: ""); result.success(true) }
                    "stop" -> { tts?.stop(); result.success(true) }
                    "vibrate" -> {
                        val pattern = (call.argument<List<Int>>("pattern") ?: listOf(0, 35))
                            .map { it.toLong() }.toLongArray()
                        try {
                            val vib = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                            val effect = VibrationEffect.createWaveform(pattern, -1)
                            if (Build.VERSION.SDK_INT >= 33) {
                                vib.vibrate(effect, VibrationAttributes.createForUsage(
                                    VibrationAttributes.USAGE_NOTIFICATION))
                            } else {
                                @Suppress("DEPRECATION") vib.vibrate(effect)
                            }
                        } catch (_: Exception) {}
                        result.success(true)
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/scroll")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isEnabled" -> result.success(ScrollService.instance != null)
                    "openSettings" -> {
                        startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                        result.success(null)
                    }
                    "swipe" -> result.success(
                        ScrollService.instance?.swipe(call.argument<Boolean>("next") ?: true) ?: false)
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/system")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "bluetoothSettings" -> {
                        try {
                            startActivity(Intent(Settings.ACTION_BLUETOOTH_SETTINGS))
                            result.success(true)
                        } catch (e: Exception) { result.error("INTENT", e.message, null) }
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/files")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    // Copy a private file into the public Downloads/Ringularity folder.
                    "saveToDownloads" -> {
                        val path = call.argument<String>("path")
                        val name = call.argument<String>("name")
                        val mime = call.argument<String>("mime") ?: "application/octet-stream"
                        if (path == null || name == null) {
                            result.error("ARG", "path and name required", null)
                            return@setMethodCallHandler
                        }
                        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                            result.error("OS", "Needs Android 10 or newer", null)
                            return@setMethodCallHandler
                        }
                        Thread {
                            try {
                                val values = android.content.ContentValues().apply {
                                    put(android.provider.MediaStore.Downloads.DISPLAY_NAME, name)
                                    put(android.provider.MediaStore.Downloads.MIME_TYPE, mime)
                                    put(android.provider.MediaStore.Downloads.RELATIVE_PATH, "Download/Ringularity")
                                    put(android.provider.MediaStore.Downloads.IS_PENDING, 1)
                                }
                                val uri = contentResolver.insert(
                                    android.provider.MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                                    ?: throw java.io.IOException("could not create the file")
                                contentResolver.openOutputStream(uri).use { out ->
                                    java.io.File(path).inputStream().use { it.copyTo(out!!) }
                                }
                                values.clear()
                                values.put(android.provider.MediaStore.Downloads.IS_PENDING, 0)
                                contentResolver.update(uri, values, null, null)
                                runOnUiThread { result.success("Download/Ringularity/$name") }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("IO", e.message, null) }
                            }
                        }.start()
                    }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/bgsync")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> { SyncService.start(this); result.success(true) }
                    "stop" -> { SyncService.stop(this); result.success(true) }
                    else -> result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "ringularity/gatt")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "handles" -> {
                        val addr = call.argument<String>("address")
                        if (addr == null) { result.error("ARG", "address required", null); return@setMethodCallHandler }
                        GattProbe.dump(applicationContext, addr) { rows, err ->
                            if (rows != null) result.success(rows) else result.error("GATT", err, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }
}

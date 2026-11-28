package com.example.flutter_application_1

import android.content.Intent
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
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

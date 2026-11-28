package com.example.flutter_application_1

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.os.Handler
import android.os.Looper

/**
 * Read-only GATT handle dump.
 *
 * flutter_blue_plus hides ATT handles (its instanceId is 0 unless UUIDs repeat),
 * so this opens a SECOND GATT client to the already-connected ring, runs service
 * discovery (served from Android's cache / the live link), and reports every
 * attribute's real handle:
 *   service    -> start handle
 *   char       -> value handle
 *   descriptor -> descriptor handle
 * Nothing is read or written on the ring. close() drops only this client; the
 * app's own (flutter_blue_plus) connection keeps the link up.
 */
object GattProbe {
    private const val TIMEOUT_MS = 15_000L

    @SuppressLint("MissingPermission")
    fun dump(ctx: Context, address: String, done: (List<Map<String, Any>>?, String?) -> Unit) {
        val main = Handler(Looper.getMainLooper())
        val adapter = (ctx.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager).adapter
        val device = try {
            adapter.getRemoteDevice(address)
        } catch (e: IllegalArgumentException) {
            done(null, "bad address $address"); return
        }

        var finished = false
        var gattRef: BluetoothGatt? = null
        fun finish(rows: List<Map<String, Any>>?, err: String?) {
            if (finished) return
            finished = true
            try { gattRef?.close() } catch (_: Exception) {}
            main.post { done(rows, err) }
        }

        val cb = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) {
                if (newState == BluetoothProfile.STATE_CONNECTED) {
                    if (!gatt.discoverServices()) finish(null, "discoverServices() refused")
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    finish(null, "disconnected (status=$status) — is the ring connected?")
                }
            }

            override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) {
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    finish(null, "service discovery failed (status=$status)"); return
                }
                val rows = mutableListOf<Map<String, Any>>()
                for (s in gatt.services) {
                    rows.add(mapOf("kind" to "svc", "uuid" to s.uuid.toString(),
                        "handle" to s.instanceId, "props" to 0))
                    for (c in s.characteristics) {
                        rows.add(mapOf("kind" to "chr", "uuid" to c.uuid.toString(),
                            "handle" to c.instanceId, "props" to c.properties))
                        for (d in c.descriptors) {
                            // Descriptor handles are not exposed publicly on all API levels;
                            // report the UUID only.
                            rows.add(mapOf("kind" to "dsc", "uuid" to d.uuid.toString(),
                                "handle" to -1, "props" to 0))
                        }
                    }
                }
                finish(rows, null)
            }
        }

        main.postDelayed({ finish(null, "timed out after ${TIMEOUT_MS / 1000}s") }, TIMEOUT_MS)
        gattRef = device.connectGatt(ctx, false, cb, BluetoothDevice.TRANSPORT_LE)
        if (gattRef == null) finish(null, "connectGatt returned null")
    }
}

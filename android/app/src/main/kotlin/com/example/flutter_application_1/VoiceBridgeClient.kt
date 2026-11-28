package com.example.flutter_application_1

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.InvalidKeyException
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.SecureRandom
import java.security.Signature
import java.security.UnrecoverableKeyException
import java.security.spec.ECGenParameterSpec
import java.util.concurrent.Executors
import javax.net.ssl.HttpsURLConnection
import org.json.JSONObject

/**
 * Private voice messaging to Hermes via the Kerv voice bridge.
 *
 * Server: https://kerv.net, API prefix /voice/v1 (API, signing format and auth
 * scheme are fixed by the server — do not change them here).
 *
 * Security model:
 *  - Device key: ECDSA P-256 (secp256r1) generated inside Android Keystore under
 *    alias [KEY_ALIAS]; SHA256withECDSA. The private key never leaves Keystore —
 *    it is not exported, logged, backed up or sent anywhere.
 *  - Enrollment: one-time, using a secret the user types in. The secret is only
 *    held in memory for the single enroll request and is never persisted/logged.
 *  - Requests: signed headers X-Voice-Device / -Timestamp / -Nonce / -Signature
 *    over METHOD\nPATH\nTIMESTAMP\nNONCE\nSHA256_HEX(raw body bytes).
 *  - Standard HTTPS only (default TrustManager + hostname verification).
 *  - All network work runs on a single background thread; results are posted
 *    back to the main thread.
 */
object VoiceBridgeClient {
    private const val BASE_URL = "https://kerv.net"
    private const val API_PREFIX = "/voice/v1"
    private const val KEY_ALIAS = "kerv-hermes-voice-key-v1"
    const val DEVICE_ID = "kevin-phone" // stable, not derived from Android IDs
    private const val PREFS = "voice_bridge" // holds ONLY the enrolled flag
    private const val MAX_UPLOAD_BYTES = 25L * 1024 * 1024

    private val executor = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val rng = SecureRandom()

    class BridgeException(val code: String, message: String) : Exception(message)

    // ------------------------------------------------------------ async API
    fun <T> runAsync(work: () -> T, done: (T?, BridgeException?) -> Unit) {
        executor.execute {
            try {
                val r = work()
                main.post { done(r, null) }
            } catch (e: BridgeException) {
                main.post { done(null, e) }
            } catch (e: Exception) {
                // Never surface raw exception text (could contain request data).
                main.post { done(null, BridgeException("error", "Unexpected error (${e.javaClass.simpleName})")) }
            }
        }
    }

    // ------------------------------------------------------------ state
    fun isEnrolled(ctx: Context): Boolean {
        val flag = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("enrolled", false)
        if (flag && loadPrivateKey() == null) {
            // Restored from a backup or key lost: pairing state is no longer valid.
            resetPairing(ctx)
            return false
        }
        return flag
    }

    private fun setEnrolled(ctx: Context, v: Boolean) {
        ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("enrolled", v).apply()
    }

    /** Delete local pairing state (key + flag); manual re-enrollment required. */
    fun resetPairing(ctx: Context) {
        try {
            val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            if (ks.containsAlias(KEY_ALIAS)) ks.deleteEntry(KEY_ALIAS)
        } catch (_: Exception) {}
        setEnrolled(ctx, false)
    }

    // ------------------------------------------------------------ keys
    private fun loadPrivateKey(): PrivateKey? = try {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        ks.getKey(KEY_ALIAS, null) as? PrivateKey
    } catch (_: UnrecoverableKeyException) {
        null
    } catch (_: Exception) {
        null
    }

    private fun ensureKeyPair() {
        if (loadPrivateKey() != null) return
        val kpg = KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore")
        kpg.initialize(
            KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_SIGN)
                .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                .setDigests(KeyProperties.DIGEST_SHA256)
                .build()
        )
        kpg.generateKeyPair()
    }

    private fun publicKeyPem(): String {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val der = ks.getCertificate(KEY_ALIAS).publicKey.encoded // X.509 SubjectPublicKeyInfo
        val b64 = Base64.encodeToString(der, Base64.NO_WRAP)
        val body = b64.chunked(64).joinToString("\n")
        return "-----BEGIN PUBLIC KEY-----\n$body\n-----END PUBLIC KEY-----\n"
    }

    // ------------------------------------------------------------ enroll
    /**
     * One-time enrollment. [secret] is used for this single request only and
     * is not stored anywhere. Returns "enrolled" or "already_enrolled".
     */
    fun enroll(ctx: Context, secret: CharArray): String {
        try {
            ensureKeyPair()
            val json = JSONObject()
                .put("device_id", DEVICE_ID)
                .put("public_key", publicKeyPem())
                .toString().toByteArray(Charsets.UTF_8)
            val conn = open("$API_PREFIX/enroll", "POST")
            conn.setRequestProperty("Authorization", "Bearer " + String(secret))
            conn.setRequestProperty("Content-Type", "application/json")
            conn.doOutput = true
            conn.setFixedLengthStreamingMode(json.size)
            conn.outputStream.use { it.write(json) }
            val code = conn.responseCode
            val text = readBody(conn)
            conn.disconnect()
            return when {
                code == 201 -> { setEnrolled(ctx, true); "enrolled" }
                code == 409 || text.contains("already", ignoreCase = true) -> {
                    setEnrolled(ctx, true); "already_enrolled"
                }
                code == 401 || code == 403 -> throw BridgeException("auth", "Enrollment secret was rejected.")
                else -> throw BridgeException("http", "Enrollment failed (HTTP $code).")
            }
        } finally {
            secret.fill('\u0000') // wipe the in-memory copy
        }
    }

    // ------------------------------------------------------------ jobs
    /** Upload one audio file. Returns the job JSON ({id, status, poll_url}). */
    fun submit(ctx: Context, path: String, mime: String): String {
        val f = File(path)
        if (!f.exists()) throw BridgeException("file", "Recording not found.")
        if (f.length() > MAX_UPLOAD_BYTES - 4096) throw BridgeException("too_large", "Recording too long — please make a shorter one.")
        val boundary = "----kerv" + randomToken(18)
        val body = ByteArrayOutputStream().apply {
            write("--$boundary\r\n".toByteArray(Charsets.UTF_8))
            write("Content-Disposition: form-data; name=\"audio\"; filename=\"${f.name}\"\r\n".toByteArray(Charsets.UTF_8))
            write("Content-Type: $mime\r\n\r\n".toByteArray(Charsets.UTF_8))
            write(f.readBytes())
            write("\r\n--$boundary--\r\n".toByteArray(Charsets.UTF_8))
        }.toByteArray()
        val (code, text) = signedRequest(ctx, "POST", "$API_PREFIX/jobs", body,
            "multipart/form-data; boundary=$boundary")
        return when (code) {
            202 -> text
            413 -> throw BridgeException("too_large", "Recording too long — please make a shorter one.")
            else -> throw httpError(ctx, code)
        }
    }

    /** Poll a job. Returns the job JSON. */
    fun poll(ctx: Context, jobId: String): String {
        if (!jobId.matches(Regex("[A-Za-z0-9._-]{1,128}"))) throw BridgeException("bad_id", "Invalid job id.")
        val (code, text) = signedRequest(ctx, "GET", "$API_PREFIX/jobs/$jobId", ByteArray(0), null)
        if (code == 200) return text
        throw httpError(ctx, code)
    }

    // ------------------------------------------------------------ self-test
    /**
     * Acceptance checks against the live server: (1) a reused nonce must be
     * rejected, (2) a body modified after signing must be rejected. Uses
     * signed GETs of a dummy job / a tiny multipart upload. Returns a summary.
     */
    fun selfTest(ctx: Context): String {
        val out = StringBuilder()
        // (1) nonce replay: same timestamp+nonce+signature sent twice.
        val path = "$API_PREFIX/jobs/selftest-nonexistent"
        val ts = (System.currentTimeMillis() / 1000).toString()
        val nonce = randomToken(18)
        val sig = sign("GET", path, ts, nonce, ByteArray(0))
        val c1 = rawSigned("GET", path, ByteArray(0), null, ts, nonce, sig)
        val c2 = rawSigned("GET", path, ByteArray(0), null, ts, nonce, sig)
        out.append("Nonce replay: first=HTTP $c1, replay=HTTP $c2 → ")
            .append(if (c2 == 401 || c2 == 403 || c2 == 409) "REJECTED ✓" else "NOT rejected ✗").append('\n')
        // (2) tampered body: sign one body, send a different one.
        val boundary = "----kerv" + randomToken(18)
        fun mp(payload: String) = ("--$boundary\r\nContent-Disposition: form-data; name=\"audio\"; filename=\"t.wav\"\r\n" +
            "Content-Type: audio/wav\r\n\r\n$payload\r\n--$boundary--\r\n").toByteArray(Charsets.UTF_8)
        val signedBody = mp("A")
        val sentBody = mp("B")
        val ts2 = (System.currentTimeMillis() / 1000).toString()
        val n2 = randomToken(18)
        val sig2 = sign("POST", "$API_PREFIX/jobs", ts2, n2, signedBody)
        val c3 = rawSigned("POST", "$API_PREFIX/jobs", sentBody, "multipart/form-data; boundary=$boundary", ts2, n2, sig2)
        out.append("Modified body: HTTP $c3 → ")
            .append(if (c3 == 401 || c3 == 403) "REJECTED ✓" else "NOT rejected ✗")
        return out.toString()
    }

    // ------------------------------------------------------------ signing
    private fun signedRequest(ctx: Context, method: String, path: String, body: ByteArray,
                              contentType: String?): Pair<Int, String> {
        val ts = (System.currentTimeMillis() / 1000).toString()
        val nonce = randomToken(18)
        val sig = try {
            sign(method, path, ts, nonce, body)
        } catch (e: KeyPermanentlyInvalidatedException) {
            resetPairing(ctx); throw BridgeException("key_invalid", "Device key was invalidated — please pair again.")
        } catch (e: InvalidKeyException) {
            resetPairing(ctx); throw BridgeException("key_invalid", "Device key unavailable — please pair again.")
        }
        val conn = open(path, method)
        conn.setRequestProperty("X-Voice-Device", DEVICE_ID)
        conn.setRequestProperty("X-Voice-Timestamp", ts)
        conn.setRequestProperty("X-Voice-Nonce", nonce)
        conn.setRequestProperty("X-Voice-Signature", sig)
        if (method == "POST") {
            conn.setRequestProperty("Content-Type", contentType ?: "application/octet-stream")
            conn.doOutput = true
            conn.setFixedLengthStreamingMode(body.size) // exact signed bytes, unaltered
            conn.outputStream.use { it.write(body) }
        }
        val code = conn.responseCode
        val text = readBody(conn)
        conn.disconnect()
        return code to text
    }

    private fun rawSigned(method: String, path: String, body: ByteArray, contentType: String?,
                          ts: String, nonce: String, sig: String): Int {
        val conn = open(path, method)
        conn.setRequestProperty("X-Voice-Device", DEVICE_ID)
        conn.setRequestProperty("X-Voice-Timestamp", ts)
        conn.setRequestProperty("X-Voice-Nonce", nonce)
        conn.setRequestProperty("X-Voice-Signature", sig)
        if (method == "POST") {
            conn.setRequestProperty("Content-Type", contentType ?: "application/octet-stream")
            conn.doOutput = true
            conn.setFixedLengthStreamingMode(body.size)
            conn.outputStream.use { it.write(body) }
        }
        val code = conn.responseCode
        readBody(conn)
        conn.disconnect()
        return code
    }

    private fun sign(method: String, path: String, ts: String, nonce: String, body: ByteArray): String {
        val key = loadPrivateKey() ?: throw InvalidKeyException("no key")
        val canonical = "$method\n$path\n$ts\n$nonce\n${sha256Hex(body)}".toByteArray(Charsets.UTF_8)
        val s = Signature.getInstance("SHA256withECDSA")
        s.initSign(key)
        s.update(canonical)
        return Base64.encodeToString(s.sign(), Base64.NO_WRAP) // DER-encoded ECDSA
    }

    // ------------------------------------------------------------ helpers
    private fun open(path: String, method: String): HttpsURLConnection {
        val c = URL(BASE_URL + path).openConnection() as HttpsURLConnection // default TLS verification
        c.requestMethod = method
        c.connectTimeout = 15_000
        c.readTimeout = 60_000
        c.instanceFollowRedirects = false
        c.useCaches = false
        return c
    }

    private fun readBody(c: HttpURLConnection): String = try {
        val s = if (c.responseCode in 200..399) c.inputStream else c.errorStream
        s?.use { String(it.readBytes(), Charsets.UTF_8) } ?: ""
    } catch (_: Exception) { "" }

    private fun httpError(ctx: Context, code: Int): BridgeException = when (code) {
        401 -> BridgeException("auth", "Authentication failed — the device may need to be paired again.")
        413 -> BridgeException("too_large", "Recording too long — please make a shorter one.")
        404 -> BridgeException("not_found", "Job not found.")
        else -> BridgeException("http", "Server error (HTTP $code).")
    }

    private fun sha256Hex(b: ByteArray): String =
        MessageDigest.getInstance("SHA-256").digest(b).joinToString("") { "%02x".format(it) }

    private fun randomToken(nBytes: Int): String {
        val b = ByteArray(nBytes); rng.nextBytes(b)
        return Base64.encodeToString(b, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    }
}

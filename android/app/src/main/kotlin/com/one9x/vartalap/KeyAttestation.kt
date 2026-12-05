package com.one9x.vartalap

import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.MethodChannel
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.PrivateKey
import java.security.Signature
import java.security.spec.ECGenParameterSpec

/**
 * OTP device attestation (decision 278): a throwaway keystore key whose
 * certificate chain, signed by the phone's secure hardware, carries the
 * server's challenge. The server checks the chain against Google's roots
 * before an OTP send gets the normal budget.
 *
 * Decision 297: also a lasting key ([JWT_ALIAS]) the server registers once
 * per sign-in from its attestation chain; it then signs the device's
 * attestation JWTs (ES256), which name it by `kid`.
 */
object KeyAttestation {
    private const val ALIAS = "vartalap-otp-attestation"
    private const val JWT_ALIAS = "vartalap-attestation-jwt"
    private val main = Handler(Looper.getMainLooper())

    fun handle(method: String, arg: ByteArray, result: MethodChannel.Result) {
        val work: () -> Any = when (method) {
            "chain" -> { -> generate(ALIAS, arg, keep = false) }
            "jwtKey" -> { -> generate(JWT_ALIAS, arg, keep = true) }
            "jwtSign" -> { -> sign(arg) }
            else -> {
                result.notImplemented()
                return
            }
        }
        Thread {
            try {
                val answer = work()
                main.post { result.success(answer) }
            } catch (e: Exception) {
                main.post { result.error("attest", e.toString(), null) }
            }
        }.start()
    }

    /**
     * A new key under [alias] attested over [challenge], replacing any;
     * its certificate chain, leaf first. A throwaway one ([keep] false) is
     * deleted at once. Secure-hardware keygen can take seconds: on a
     * worker thread.
     */
    private fun generate(alias: String, challenge: ByteArray, keep: Boolean): List<ByteArray> {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        keyStore.deleteEntry(alias)
        try {
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                initialize(
                    KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_SIGN)
                        .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                        .setDigests(KeyProperties.DIGEST_SHA256)
                        .setAttestationChallenge(challenge)
                        .build()
                )
                generateKeyPair()
            }
            return keyStore.getCertificateChain(alias).map { it.encoded }
        } finally {
            if (!keep) keyStore.deleteEntry(alias)
        }
    }

    /**
     * [data] signed by the lasting key, as a JWT's ES256 wants it: r and s,
     * 32 bytes each (the keystore gives DER).
     */
    private fun sign(data: ByteArray): ByteArray {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = keyStore.getKey(JWT_ALIAS, null) as PrivateKey? ?: error("no attestation key")
        val der = Signature.getInstance("SHA256withECDSA").run {
            initSign(key)
            update(data)
            sign()
        }
        return derToRaw(der)
    }

    /** SEQUENCE { INTEGER r, INTEGER s } to r || s, each 32 bytes. */
    private fun derToRaw(der: ByteArray): ByteArray {
        var at = 2 + if (der[1].toInt() and 0x80 != 0) der[1].toInt() and 0x7f else 0
        val out = ByteArray(64)
        for (part in 0..1) {
            require(der[at].toInt() == 0x02) { "not an ECDSA signature" }
            val len = der[at + 1].toInt()
            var value = der.copyOfRange(at + 2, at + 2 + len)
            value = value.dropWhile { it == 0.toByte() }.toByteArray()
            System.arraycopy(value, 0, out, part * 32 + 32 - value.size, value.size)
            at += 2 + len
        }
        return out
    }
}

package com.one9x.vartalap

import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.flutter.plugin.common.MethodChannel
import java.security.KeyPairGenerator
import java.security.KeyStore
import java.security.spec.ECGenParameterSpec

/**
 * OTP device attestation (decision 278): a throwaway keystore key whose
 * certificate chain, signed by the phone's secure hardware, carries the
 * server's challenge. The server checks the chain against Google's roots
 * before an OTP send gets the normal budget.
 */
object KeyAttestation {
    private const val ALIAS = "vartalap-otp-attestation"

    /** On a worker thread: secure-hardware keygen can take seconds. */
    fun chain(challenge: ByteArray, result: MethodChannel.Result) {
        val main = Handler(Looper.getMainLooper())
        Thread {
            try {
                val chain = generate(challenge)
                main.post { result.success(chain) }
            } catch (e: Exception) {
                main.post { result.error("attest", e.toString(), null) }
            }
        }.start()
    }

    private fun generate(challenge: ByteArray): List<ByteArray> {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        try {
            KeyPairGenerator.getInstance(KeyProperties.KEY_ALGORITHM_EC, "AndroidKeyStore").apply {
                initialize(
                    KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_SIGN)
                        .setAlgorithmParameterSpec(ECGenParameterSpec("secp256r1"))
                        .setDigests(KeyProperties.DIGEST_SHA256)
                        .setAttestationChallenge(challenge)
                        .build()
                )
                generateKeyPair()
            }
            return keyStore.getCertificateChain(ALIAS).map { it.encoded }
        } finally {
            keyStore.deleteEntry(ALIAS)
        }
    }
}

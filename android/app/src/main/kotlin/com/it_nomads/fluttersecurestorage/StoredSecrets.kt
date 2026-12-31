package com.it_nomads.fluttersecurestorage

import android.content.Context

/**
 * What the app keeps in secure storage, read without Flutter and by the
 * plugin's own code, so nothing is copied anywhere weaker. In the plugin's
 * package because it keeps this to itself. [options]: Dart's own, `AndroidOptions.toMap()`;
 * with others the plugin would take it for a change of cipher and convert.
 */
class StoredSecrets(context: Context, options: Map<String, String>) {
    private val storage = FlutterSecureStorage(context)

    init {
        var failed: Exception? = null
        storage.initialize(
            FlutterSecureStorageConfig(options),
            object : SecurePreferencesCallback<Void> {
                override fun onSuccess(result: Void?) {}
                override fun onError(e: Exception) {
                    failed = e
                }
            }
        )
        failed?.let { throw it }
    }

    fun read(key: String): String? = storage.read(storage.addPrefixToKey(key))
}

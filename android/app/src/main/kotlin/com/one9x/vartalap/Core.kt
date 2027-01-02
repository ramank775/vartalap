package com.one9x.vartalap

import androidx.annotation.Keep

/** The app's core in Rust: packages/vartalap_core/rust/vartalap/src/android.rs. */
object Core {
    /** False on a phone that cannot load it; the app then does all of it. */
    val loaded: Boolean by lazy {
        try {
            System.loadLibrary("vartalap_core")
            true
        } catch (e: UnsatisfiedLinkError) {
            false
        }
    }

    /** What a wake asks of the phone. Rust calls these by name. */
    @Keep
    interface Host {
        /** Our server's API. The status in two bytes, then the body; null: no answer. */
        fun get(path: String): ByteArray?
        fun post(path: String, body: String): ByteArray?

        /** Not waited for. */
        fun show(notifications: String)
        fun log(line: String)
    }

    /** See `job::run`. JSON in and out. */
    @JvmStatic
    external fun run(account: String, key: ByteArray, host: Host): String
}

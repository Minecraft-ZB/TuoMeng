package io.github.minecraftzb.tuomeng

import java.io.OutputStream

/** A picked document only becomes a finished download if all writes and
 * the provider's final close complete. Every other path is a partial file. */
internal fun completeDocument(stream: OutputStream?, success: Boolean, removePartial: () -> Unit) {
    var complete = false
    try {
        stream?.close()
        complete = success && stream != null
    } finally {
        if (!complete) removePartial()
    }
}

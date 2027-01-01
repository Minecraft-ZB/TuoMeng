package io.github.minecraftzb.tuomeng

/** The engine and activity can both request cleanup, in either order. */
internal class CallSessionCleanup {
    private var attached = false
    fun attach() { attached = true }

    fun close(stopAudio: () -> Unit, stopService: () -> Unit) {
        if (!attached) return
        attached = false
        try {
            stopAudio()
        } finally {
            stopService()
        }
    }
}

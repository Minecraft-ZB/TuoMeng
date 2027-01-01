package io.github.minecraftzb.tuomeng

/**
 * A phone-mode change and the focus callback can arrive in either order.
 * Neither one alone may resume audio while the other still blocks it.
 * This controller owns no microphone state and never leaves a voice room.
 */
internal class CallAudioFocus {
    companion object {
        // Video playback can lag the focus request during cold start. A real
        // telecom mode or competing recorder still preempts this deadline.
        const val PLAYBACK_GRACE_MS = 1_800L
    }
    enum class Change { MODE, TRANSIENT_LOSS, LOSS, GAIN, RETRY_GRANTED }
    enum class Event(val type: String, val resume: Boolean = false) {
        PAUSE("audioInterruptionBegan"),
        RESUME("audioInterruptionEnded", true),
        PHONE_START("phoneCallStarted"),
        PHONE_END("phoneCallEnded", true),
    }

    private var waitingForGain = false
    private var lastPause: Event? = null
    var needsUserResume = false
        private set
    val paused: Boolean get() = lastPause != null

    fun canRetry(active: Boolean, phone: Boolean) = active && paused && !phone

    enum class MediaDecision { WAIT, MIX, PAUSE }

    // Playback can start a few frames after its request for focus. Never
    // use late playback evidence to undo an already issued hard pause.
    fun mediaDecision(playing: Boolean, blocked: Boolean, deadline: Boolean) = when {
        paused || blocked -> MediaDecision.PAUSE
        playing -> MediaDecision.MIX
        deadline -> MediaDecision.PAUSE
        else -> MediaDecision.WAIT
    }

    fun observe(change: Change, phone: Boolean): Event? {
        val requiredUser = needsUserResume
        when (change) {
            Change.LOSS -> needsUserResume = true
            Change.TRANSIENT_LOSS -> waitingForGain = true
            Change.GAIN -> waitingForGain = false
            Change.RETRY_GRANTED -> {
                if (phone || !paused) return null
                needsUserResume = false
                waitingForGain = false
            }
            Change.MODE -> Unit
        }
        val pause = when {
            phone -> Event.PHONE_START
            needsUserResume || waitingForGain -> Event.PAUSE
            else -> null
        }
        val prior = lastPause
        lastPause = pause
        if (pause != null) {
            // A transient loss can become permanent before returning to the app.
            return pause.takeIf { it != prior || (it == Event.PAUSE && !requiredUser && needsUserResume) }
        }
        return when {
            prior == null -> null
            change == Change.RETRY_GRANTED -> Event.RESUME
            prior == Event.PHONE_START -> Event.PHONE_END
            else -> Event.RESUME
        }
    }
}

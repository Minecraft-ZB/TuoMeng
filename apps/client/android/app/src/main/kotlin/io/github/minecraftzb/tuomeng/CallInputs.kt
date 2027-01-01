package io.github.minecraftzb.tuomeng

internal object CallInputs {
    // MediaRecorder.AudioSource.HOTWORD is a hidden @SystemApi. Recognize
    // the public source value only if a vendor reports it. Do not open it.
    const val SYSTEM_HOTWORD = 1999

    data class Input(val communication: Boolean, val hotword: Boolean, val silenced: Boolean)

    fun blocked(sources: List<Input>, retrying: Boolean): Boolean {
        val inputs = sources.filterNot { it.hotword }
        if (inputs.size > 1) return true
        val input = inputs.firstOrNull() ?: return false
        // A previously silenced VOICE_COMMUNICATION stream can linger in
        // framework snapshots while the user explicitly reclaims focus.
        return !input.communication || (input.silenced && !retrying)
    }
}

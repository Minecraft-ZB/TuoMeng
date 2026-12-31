package io.github.minecraftzb.tuomeng

import io.github.minecraftzb.tuomeng.CallAudioFocus.Change.*
import io.github.minecraftzb.tuomeng.CallAudioFocus.Event.*
import io.github.minecraftzb.tuomeng.CallAudioFocus.MediaDecision

// Host JVM, no Android device or microphone required:
// kotlinc CallAudioFocus.kt CallAudioFocusTest.kt -include-runtime -d focus.jar
// java -jar focus.jar
fun main() {
    // A video acquired permanent focus. Neither app resume nor a queued
    // gain callback may silently resume the user's microphone.
    CallAudioFocus().run {
        check(observe(LOSS, false) == PAUSE)
        check(observe(MODE, false) == null)
        check(observe(GAIN, false) == null)
        check(paused && needsUserResume)
        check(observe(RETRY_GRANTED, false) == RESUME)
        check(!paused && !needsUserResume)
        check(observe(GAIN, false) == null)
    }
    // A delayed request or short interruption resumes once.
    CallAudioFocus().run {
        check(observe(TRANSIENT_LOSS, false) == PAUSE)
        check(observe(TRANSIENT_LOSS, false) == null)
        check(observe(GAIN, false) == RESUME)
        check(!paused)
        check(observe(GAIN, false) == null)
    }
    // A delayed request followed by denial or a full loss remains paused.
    CallAudioFocus().run {
        check(observe(TRANSIENT_LOSS, false) == PAUSE)
        check(observe(LOSS, false) == PAUSE)
        check(observe(GAIN, false) == null)
        check(paused && needsUserResume)
    }
    // Ringing before the focus callback. Gaining focus alone is insufficient.
    CallAudioFocus().run {
        check(observe(MODE, true) == PHONE_START)
        check(observe(TRANSIENT_LOSS, true) == null)
        check(observe(GAIN, true) == null)
        check(paused)
        check(observe(MODE, false) == PHONE_END)
        check(!paused)
    }
    // Focus changes first. Ending phone mode alone is insufficient.
    CallAudioFocus().run {
        check(observe(TRANSIENT_LOSS, false) == PAUSE)
        check(observe(MODE, true) == PHONE_START)
        check(observe(MODE, false) == PAUSE)
        check(paused)
        check(observe(GAIN, false) == RESUME)
    }
    // Android <= 11 may only notice a call ending on the next app resume.
    CallAudioFocus().run {
        check(observe(LOSS, true) == PHONE_START)
        check(observe(RETRY_GRANTED, true) == null)
        check(observe(MODE, false) == PAUSE)
        check(paused && needsUserResume)
        check(observe(RETRY_GRANTED, false) == RESUME)
    }
    // Incoming phone mode preempts the pending user action.
    CallAudioFocus().run {
        check(observe(LOSS, false) == PAUSE)
        check(observe(MODE, true) == PHONE_START)
        check(observe(LOSS, true) == null)
        check(observe(MODE, false) == PAUSE)
        check(observe(GAIN, false) == null)
        check(paused)
    }
    // A new channel must not inherit a stale resume action.
    CallAudioFocus().run {
        check(observe(RETRY_GRANTED, false) == null)
        check(observe(MODE, false) == null)
        check(!paused)
    }
    // Media starts between its focus request and the first output frame.
    CallAudioFocus().run {
        check(mediaDecision(false, false, false) == MediaDecision.WAIT)
        check(mediaDecision(true, false, false) == MediaDecision.MIX)
        check(!paused && !needsUserResume)
    }
    // A competing microphone or an incoming call always outranks video.
    CallAudioFocus().run {
        check(mediaDecision(true, true, false) == MediaDecision.PAUSE)
        check(observe(LOSS, true) == PHONE_START)
        check(mediaDecision(true, false, true) == MediaDecision.PAUSE)
        check(paused)
    }
    // No evidence by the deadline means pause. A late callback cannot undo it.
    CallAudioFocus().run {
        check(mediaDecision(false, false, true) == MediaDecision.PAUSE)
        check(observe(LOSS, false) == PAUSE)
        check(mediaDecision(true, false, false) == MediaDecision.PAUSE)
        check(paused && needsUserResume)
    }
    println("11 audio-focus scenarios passed")
}

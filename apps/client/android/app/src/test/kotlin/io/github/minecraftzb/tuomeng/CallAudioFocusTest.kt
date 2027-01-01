package io.github.minecraftzb.tuomeng

import io.github.minecraftzb.tuomeng.CallAudioFocus.Change.*
import io.github.minecraftzb.tuomeng.CallAudioFocus.Event.*
import io.github.minecraftzb.tuomeng.CallAudioFocus.MediaDecision

import org.junit.Test
import java.io.IOException
import java.io.OutputStream

class CallAudioFocusTest {
    @Test fun focusAndModeOrdering() {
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
    }

    @Test fun previouslySilencedMicIsNotPermanentLoss() {
        val focus = CallAudioFocus()
        check(focus.observe(LOSS, false) == PAUSE)
        check(!focus.canRetry(true, true))
        check(!focus.canRetry(false, false))
        check(focus.canRetry(true, false))
        val silent = CallInputs.Input(true, false, true)
        val competitor = CallInputs.Input(false, false, false)
        check(CallInputs.blocked(listOf(silent), false))
        check(!CallInputs.blocked(listOf(silent), true))
        check(CallInputs.blocked(listOf(silent, competitor), true))
        check(CallInputs.blocked(listOf(competitor), true))
        check(focus.observe(RETRY_GRANTED, false) == RESUME)
        check(!focus.canRetry(true, false))
    }

    @Test fun coldMediaAndPassiveAssistantDoNotPauseCall() {
        check(CallAudioFocus.PLAYBACK_GRACE_MS in 1500L..2000L)
        val focus = CallAudioFocus()
        val capture = CallInputs.Input(true, false, false)
        val assistant = CallInputs.Input(false, true, false)
        check(!CallInputs.blocked(listOf(capture, assistant), false))
        check(focus.mediaDecision(false, false, false) == MediaDecision.WAIT)
        check(focus.mediaDecision(true, false, false) == MediaDecision.MIX)
        check(focus.mediaDecision(true, true, false) == MediaDecision.PAUSE)
    }

    @Test fun onlyActiveHeadsetLossMutes() {
        val selected = CallRoute()
        selected.update("speaker", 1)
        check(!selected.lost("bluetooth", 2))
        check(!selected.lost("wiredHeadset"))
        selected.update("bluetooth", 3)
        check(!selected.lost("bluetooth", 2))
        check(selected.lost("bluetooth", 3))
        check(!selected.lost("bluetooth", 3))
    }

    @Test fun engineAndActivityCleanupReleaseBothOnce() {
        val session = CallSessionCleanup()
        var audio = 0
        var service = 0
        session.attach()
        repeat(2) { session.close({ audio++ }, { service++ }) }
        check(audio == 1 && service == 1)
        session.attach()
        runCatching { session.close({ error("audio cleanup") }, { service++ }) }
        check(service == 2)
    }

    @Test fun configuredServicePrefixes() {
        for (prefix in listOf("", "/dreamlink", "/chat/server-2", "/private_voice")) {
            check(TuoMengNetwork.validServicePath(prefix))
        }
        for (prefix in listOf("//other", "/../private", "/%2e%2e", "/app?override", "path")) {
            check(!TuoMengNetwork.validServicePath(prefix))
        }
    }

    @Test fun incompleteDownloadsRemoveOnlyThePickedDocument() {
        var removed = 0
        val discard = { removed++; Unit }
        // Aborted before the provider even returned an output stream.
        completeDocument(null, false, discard)
        check(removed == 1)
        for (failure in listOf("write", "close", "none")) {
            var closed = false
            val output = object : OutputStream() {
                override fun write(b: Int) {
                    if (failure == "write") throw IOException("provider full")
                }
                override fun close() {
                    closed = true
                    if (failure == "close") throw IOException("provider retired")
                }
            }
            val saved = runCatching { output.write(1) }.isSuccess
            val result = runCatching { completeDocument(output, saved, discard) }
            check(result.isSuccess == (failure != "close"))
            check(closed)
            check(removed == (if (failure == "write") 2 else 3))
        }
    }
}

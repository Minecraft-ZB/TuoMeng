package io.github.minecraftzb.tuomeng

import com.cloudwebrtc.webrtc.TuoMengProjection
import com.cloudwebrtc.webrtc.TuoMengPlayback
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ScreenCaptureTest {
    @Test fun playbackRunsAt100FramesPerSecondAndNeverReplaysAStall() {
        val start = 1_000_000_000L
        var due = 0L
        repeat(100) { frame ->
            due = TuoMengPlayback.nextDeadline(due, start + frame * 10_000_000L)
        }
        assertEquals(start + 1_000_000_000L, due)
        assertEquals(due + 10_000_000L, TuoMengPlayback.nextDeadline(due, due + 200_000L))
        val afterStall = due + 3_000_000_000L
        assertEquals(afterStall + 10_000_000L, TuoMengPlayback.nextDeadline(due, afterStall))
    }

    @Test fun ordinaryPeerRejectsAnyPlaybackTrackAndPreservesVoice() {
        assertTrue(TuoMengPlayback.matches(null, "voice-track", false))
        assertFalse(TuoMengPlayback.matches(null, "tuomeng-playback-old", false))
    }

    @Test fun playbackPeerRejectsVoiceRevokedAndStaleTracks() {
        val owner = "tuomeng-playback-active"
        assertFalse(TuoMengPlayback.matches(owner, "voice-track", true))
        assertFalse(TuoMengPlayback.matches(owner, "tuomeng-playback-old", true))
        assertFalse(TuoMengPlayback.matches(owner, owner, false))
        assertTrue(TuoMengPlayback.matches(owner, owner, true))
    }

    @Test fun preservesTheSourceAspectOnPortraitAndRotation() {
        assertArrayEquals(intArrayOf(576, 1280), TuoMengProjection.fit(1080, 2400, 1280, 720))
        assertArrayEquals(intArrayOf(1280, 576), TuoMengProjection.fit(2400, 1080, 1280, 720))
        assertArrayEquals(intArrayOf(960, 720), TuoMengProjection.fit(2048, 1536, 1280, 720))
    }

    @Test fun avoidsUpscalingAndOddFrames() {
        assertArrayEquals(intArrayOf(800, 480), TuoMengProjection.fit(801, 481, 1920, 1080))
        for (size in listOf(800, 1101, 1536, 2048)) {
            val frame = TuoMengProjection.fit(size, 2560, 853, 480)
            assertTrue(frame[0] in 2..480 && frame[1] in 2..853)
            assertTrue(frame.all { it % 2 == 0 })
        }
    }
}

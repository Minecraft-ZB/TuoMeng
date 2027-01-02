package io.github.minecraftzb.tuomeng

import com.cloudwebrtc.webrtc.TuoMengProjection
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ScreenCaptureTest {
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

package ren.onekb.openuu

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VideoEnhancementPolicyTest {
    @Test
    fun enablesOnlyForClearlyEnlargedLowResolutionVideo() {
        assertTrue(shouldEnhanceVideo(true, false, 960, 540, 1920, 1080))
        assertFalse(shouldEnhanceVideo(false, false, 960, 540, 1920, 1080))
        assertFalse(shouldEnhanceVideo(true, true, 960, 540, 1920, 1080))
        assertFalse(shouldEnhanceVideo(true, false, 1920, 1080, 3840, 2160))
        assertFalse(shouldEnhanceVideo(true, false, 960, 540, 1200, 675))
    }

    @Test
    fun usesActualDecodedSizeInsteadOfNominalPacketSize() {
        assertFalse(shouldEnhanceVideo(true, false, 3840, 2160, 2400, 1350))
        assertTrue(shouldEnhanceVideo(true, false, 1280, 720, 2400, 1350))
    }
}

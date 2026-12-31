package dev.sebastiano.remozio.android.push

import androidx.work.NetworkType
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class WakeFetchRequestTest {
    /** Both are needed. Without one of them, an idle phone closes the network before a slow fetch ends. */
    @Test fun theFetchKeepsTheNetworkOnAnIdlePhone() {
        val spec = wakeFetchRequest(UUID.randomUUID(), "enrollment", "fetch").workSpec
        assertTrue(spec.expedited)
        assertEquals(NetworkType.CONNECTED, spec.constraints.requiredNetworkType)
    }
}

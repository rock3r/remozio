package dev.sebastiano.remozio.android.enrollment

import android.content.Context
import android.content.ContextWrapper
import android.os.Build
import android.security.keystore.KeyProperties
import androidx.test.platform.app.InstrumentationRegistry
import dev.remozio.phone.enrollment.EncryptedEnrollmentStore
import dev.remozio.phone.enrollment.EnrollmentStoreUnavailable
import java.io.File
import java.security.KeyStore
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

/** The real Keystore and file system. An own folder and key keep the pairings of an installed app untouched. */
class AndroidEnrollmentStoreTest {
    private val alias = "remozio.enrollment-storage.test"
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val root = File(app.cacheDir, "enrollment-store-test")
    private val context = object : ContextWrapper(app) {
        override fun getApplicationContext(): Context = this
        override fun getNoBackupFilesDir() = root
    }
    private val folder = File(root, "enrollments")
    private val archive = File(folder, "state")
    private val partial = File(folder, "state.new")
    private val marker = File(folder, "state.first")
    private val hardware = setOf(KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT, KeyProperties.SECURITY_LEVEL_STRONGBOX)
    private val levels = if (Build.HARDWARE == "ranchu") hardware + KeyProperties.SECURITY_LEVEL_SOFTWARE else hardware

    private fun open(create: Boolean, accepted: Set<Int> = levels): EncryptedEnrollmentStore? =
        AndroidEnrollmentStore.open(context, 16, 65_536, create, alias, accepted)
    private fun keys() = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
    private fun hasKey() = keys().containsAlias(alias)
    private fun assertRefused() {
        for (create in listOf(false, true)) assertThrows(EnrollmentStoreUnavailable::class.java) { open(create)?.close() }
    }
    /** Pairing works, and the stored archive opens again. */
    private fun assertPairingCanStart() {
        assertNull(open(create = false))
        checkNotNull(open(create = true)).use { assertEquals(0uL, it.snapshot().revision) }
        assertStored()
    }
    private fun assertStored() {
        checkNotNull(open(create = false)).close()
        assertTrue(archive.exists()); assertFalse(partial.exists()); assertFalse(marker.exists()); assertTrue(hasKey())
    }

    @Before fun prepare() { clean(); assertTrue(root.mkdirs()) }
    @After fun clean() { root.deleteRecursively(); keys().deleteEntry(alias) }

    @Test fun theFirstSaveLeavesNoMarker() = assertPairingCanStart()

    @Test fun startsAgainAfterAStopBeforeTheKey() {
        assertTrue(folder.mkdirs()); assertTrue(marker.createNewFile())
        assertPairingCanStart()
    }

    @Test fun startsAgainWithANewKeyAfterAStopBeforeTheArchive() {
        // No accepted security level: the store creates its key and then fails, before it writes an archive.
        assertThrows(EnrollmentStoreUnavailable::class.java) { open(create = true, accepted = emptySet()) }
        assertTrue(marker.exists()); assertTrue(hasKey()); assertFalse(archive.exists())
        val unused = keys().getCreationDate(alias)
        Thread.sleep(5)
        assertPairingCanStart()
        assertTrue(keys().getCreationDate(alias).after(unused))
    }

    @Test fun startsAgainAfterAStopWhileTheArchiveWasWritten() {
        assertThrows(EnrollmentStoreUnavailable::class.java) { open(create = true, accepted = emptySet()) }
        partial.writeBytes(ByteArray(7))
        assertPairingCanStart()
    }

    @Test fun keepsTheArchiveAfterAStopBeforeTheMarkerWasDeleted() {
        checkNotNull(open(create = true)).close()
        val stored = archive.readBytes()
        assertTrue(marker.createNewFile())
        assertStored()
        assertArrayEquals(stored, archive.readBytes())
        assertTrue(archive.delete())
        assertRefused()
    }

    @Test fun refusesAnArchiveThatDisappeared() {
        checkNotNull(open(create = true)).close()
        assertTrue(archive.delete())
        assertRefused()
        partial.writeBytes(ByteArray(7))
        assertRefused()
        assertTrue(hasKey())
    }

    @Test fun refusesAnArchiveWithoutItsKey() {
        checkNotNull(open(create = true)).close()
        keys().deleteEntry(alias)
        assertTrue(marker.createNewFile())
        assertRefused()
        assertTrue(archive.exists())
    }
}

package dev.sebastiano.remozio.android.storage

import android.content.Context
import android.content.ContextWrapper
import android.util.AtomicFile
import androidx.test.platform.app.InstrumentationRegistry
import dev.sebastiano.remozio.android.push.AndroidPushConfigurationStorage
import dev.sebastiano.remozio.android.push.AndroidPushProofs
import dev.sebastiano.remozio.android.push.AndroidWakeDemand
import dev.sebastiano.remozio.android.push.FCMClientConfiguration
import dev.sebastiano.remozio.android.push.StoredPushConfiguration
import dev.remozio.protocol.CborValue
import java.io.File
import java.io.FileNotFoundException
import java.util.UUID
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test

/** The real file system, in an own folder, so the data of an installed app stays untouched. */
class SavedFileTest {
    private val app = InstrumentationRegistry.getInstrumentation().targetContext
    private val root = File(app.cacheDir, "saved-file-test")
    private val context = object : ContextWrapper(app) {
        override fun getApplicationContext(): Context = this
        override fun getNoBackupFilesDir() = root
    }
    private val base = File(root, "state")
    private val unfinished = File(root, "state.new")
    private val file = AtomicFile(base)
    private val partial = ByteArray(7) { 1 }

    private fun save(vararg bytes: Byte) = file.startWrite().let { it.write(bytes); file.finishWrite(it) }
    private fun saved() = file.openSaved()?.use { it.readBytes() }

    @Before fun prepare() { clean(); assertTrue(root.mkdirs()) }
    @After fun clean() { root.deleteRecursively() }

    @Test fun aFirstSaveThatStoppedHalfwayReadsAsNone() {
        assertNull(saved()); assertFalse(file.hasSavedVersion())
        unfinished.writeBytes(partial)
        assertNull(saved()); assertFalse(file.hasSavedVersion())
        save(2, 3)
        assertArrayEquals(byteArrayOf(2, 3), saved()); assertTrue(file.hasSavedVersion()); assertFalse(unfinished.exists())
    }

    @Test fun aLaterSaveThatStoppedHalfwayKeepsTheSavedFile() {
        save(2, 3)
        unfinished.writeBytes(partial)
        assertArrayEquals(byteArrayOf(2, 3), saved())
    }

    @Test fun aSavedFileThatCannotBeOpenedStillFails() {
        assertTrue(base.mkdir())
        assertThrows(FileNotFoundException::class.java) { saved() }
    }

    @Test fun pushSettingsCanBeSavedAfterAFirstSaveThatStopped() {
        val name = context.packageName
        val settings = StoredPushConfiguration(UUID.randomUUID(),
            FCMClientConfiguration(name, "synthetic-project", "123", "1:123:android:ab", "A" + "b".repeat(38)), true)
        File(root, "fcm-client-v1.json.new").writeBytes(partial)
        assertNull(AndroidPushConfigurationStorage(context).read())
        AndroidPushConfigurationStorage(context).replace(settings)
        assertEquals(settings.generation, AndroidPushConfigurationStorage(context).read()?.generation)
        File(root, "fcm-client-v1.json").writeBytes(partial)
        assertTrue(runCatching { AndroidPushConfigurationStorage(context).read() }.isFailure)
    }

    @Test fun aReceivedPushIsKeptAfterAFirstSaveThatStopped() {
        val folder = File(root, "wake-demand").apply { mkdirs() }
        File(folder, "state.new").writeBytes(partial)
        val generation = UUID.randomUUID()
        AndroidWakeDemand.open(context).run { try { selectGeneration(generation); mark(generation, ByteArray(32) { 6 }) } finally { close() } }
        AndroidWakeDemand.open(context).run { try { assertEquals(1, pending(generation).size) } finally { close() } }
        File(folder, "state").writeBytes(partial)
        assertTrue(runCatching { AndroidWakeDemand.open(context).close() }.isFailure)
    }

    @Test fun pushProofsOpenAfterAFirstSaveThatStopped() {
        val folder = File(root, "push-proof-history").apply { mkdirs() }
        File(folder, "state.new").writeBytes(partial)
        AndroidPushProofs.open(context).run { try { retainActiveRecords(emptySet<CborValue.Bytes>()) } finally { close() } }
        File(folder, "state").writeBytes(partial)
        assertTrue(runCatching { AndroidPushProofs.open(context).close() }.isFailure)
    }
}

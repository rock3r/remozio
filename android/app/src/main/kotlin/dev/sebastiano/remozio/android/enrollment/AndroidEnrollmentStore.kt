package dev.sebastiano.remozio.android.enrollment

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyInfo
import android.security.keystore.KeyProperties
import android.security.keystore.StrongBoxUnavailableException
import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import androidx.annotation.WorkerThread
import dev.sebastiano.remozio.android.storage.ExclusiveFileOwner
import dev.sebastiano.remozio.android.storage.hasSavedVersion
import dev.sebastiano.remozio.android.storage.openSaved
import dev.remozio.phone.enrollment.*
import java.io.ByteArrayOutputStream
import java.io.File
import java.security.KeyStore
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.SecretKeyFactory

/** One exclusive owner. Invoke off the main thread and close when the enrollment host stops. */
internal object AndroidEnrollmentStore {
    private const val KEY_ALIAS = "remozio.enrollment-storage.v1"
    private val SECURE_HARDWARE = setOf(KeyProperties.SECURITY_LEVEL_STRONGBOX, KeyProperties.SECURITY_LEVEL_TRUSTED_ENVIRONMENT)

    @WorkerThread
    fun open(context: Context, maximumRecords: Int, maximumPlaintextBytes: Int): EncryptedEnrollmentStore =
        checkNotNull(open(context, maximumRecords, maximumPlaintextBytes, createIfAbsent = true))

    /** Inventory reads never provision a key or reset an archive. Null means that no archive was ever stored. */
    @WorkerThread
    fun openExisting(context: Context, maximumRecords: Int, maximumPlaintextBytes: Int): EncryptedEnrollmentStore? =
        open(context, maximumRecords, maximumPlaintextBytes, createIfAbsent = false)

    /** Only a test on an emulator, which has no secure hardware, passes its own [keyAlias] and [securityLevels]. */
    @WorkerThread
    internal fun open(context: Context, maximumRecords: Int, maximumPlaintextBytes: Int, createIfAbsent: Boolean,
        keyAlias: String = KEY_ALIAS, securityLevels: Set<Int> = SECURE_HARDWARE): EncryptedEnrollmentStore? {
        EncryptedEnrollmentStore.validateConfiguration(maximumRecords, maximumPlaintextBytes)
        val app = context.applicationContext
        check(!app.isDeviceProtectedStorage)
        val directory = File(app.noBackupFilesDir, "enrollments")
        if (!directory.isDirectory) {
            check(directory.mkdirs())
            syncDirectory(app.noBackupFilesDir)
        }
        val storage = EnrollmentFile(File(directory, "state"))
        try {
            val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
            val mode = enrollmentOpenMode(store.containsAlias(keyAlias), storage.hasArchive(),
                storage.firstSaveUnfinished(), createIfAbsent)
            if (mode == EnrollmentOpenMode.EMPTY) { storage.close(); return null }
            if (mode == EnrollmentOpenMode.CREATE) {
                storage.beginFirstSave()
                // Only an unfinished first save leaves a key here. It never protected a stored archive.
                if (store.containsAlias(keyAlias)) store.deleteEntry(keyAlias)
                try { generate(keyAlias, strongBox = true) }
                catch (_: StrongBoxUnavailableException) {
                    check(!store.containsAlias(keyAlias))
                    generate(keyAlias, strongBox = false)
                }
            }
            val key = store.getKey(keyAlias, null) as? SecretKey ?: throw EnrollmentStoreUnavailable()
            val info = SecretKeyFactory.getInstance(key.algorithm, "AndroidKeyStore").getKeySpec(key, KeyInfo::class.java) as KeyInfo
            check(key.algorithm == KeyProperties.KEY_ALGORITHM_AES && key.encoded == null && key.format == null)
            check(info.keystoreAlias == keyAlias && info.origin == KeyProperties.ORIGIN_GENERATED && info.keySize == 256)
            check(info.securityLevel in securityLevels)
            check(info.purposes == (KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT))
            check(info.blockModes.toSet() == setOf(KeyProperties.BLOCK_MODE_GCM))
            check(info.encryptionPaddings.toSet() == setOf(KeyProperties.ENCRYPTION_PADDING_NONE))
            check(!info.isUserAuthenticationRequired && !info.isUnlockedDeviceRequired)
            val cipher = EnrollmentCipher(key, maximumPlaintextBytes)
            val opened = if (mode == EnrollmentOpenMode.OPEN) EncryptedEnrollmentStore.open(storage, cipher, maximumRecords)
                else EncryptedEnrollmentStore.create(storage, cipher, maximumRecords)
            // Before any Mac is stored: from here on, a missing archive must be refused.
            storage.endFirstSave()
            return opened
        } catch (_: Exception) { storage.close(); throw EnrollmentStoreUnavailable() }
    }

    private fun generate(keyAlias: String, strongBox: Boolean) {
        val spec = KeyGenParameterSpec.Builder(keyAlias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setRandomizedEncryptionRequired(true).setIsStrongBoxBacked(strongBox)
            .setUserAuthenticationRequired(false).setUnlockedDeviceRequired(false).build()
        KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").apply { init(spec) }.generateKey()
    }
}

private class EnrollmentFile(private val file: File) : EnrollmentStorage {
    private val owner = ExclusiveFileOwner.acquire(File(file.path + ".lock"))
    private val atomic = AtomicFile(file)
    private val firstSave = File(file.path + ".first")
    private var closed = false

    /** True only while the first archive was never stored. A stored archive that disappears later does not count. */
    fun firstSaveUnfinished() = firstSave.exists() && !atomic.hasSavedVersion()
    fun beginFirstSave() {
        // Sync an existing marker too: the last attempt may have stopped before its own sync.
        firstSave.createNewFile()
        syncDirectory(requireNotNull(file.parentFile))
    }
    fun endFirstSave() {
        if (!firstSave.exists()) return
        check(firstSave.delete())
        syncDirectory(requireNotNull(file.parentFile))
    }
    /** Counts a lone ".new" file too: without the marker, it may follow an archive that disappeared. */
    fun hasArchive() = listOf(file, File(file.path + ".bak"), File(file.path + ".new")).any { it.exists() }
    @Synchronized override fun read(maximumBytes: Int): ByteArray? {
        check(!closed && maximumBytes > 0)
        val input = atomic.openSaved() ?: return null
        return input.use {
            val output = ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val count = it.read(buffer)
                if (count < 0) break
                check(count <= maximumBytes - output.size())
                output.write(buffer, 0, count)
            }
            output.toByteArray()
        }
    }
    @Synchronized override fun replace(ciphertext: ByteArray) {
        check(!closed)
        val output = atomic.startWrite()
        try { output.write(ciphertext); output.fd.sync(); atomic.finishWrite(output) }
        catch (failure: Exception) { atomic.failWrite(output); throw failure }
        syncDirectory(requireNotNull(file.parentFile))
        check(read(ciphertext.size)?.contentEquals(ciphertext) == true)
    }
    @Synchronized override fun close() {
        if (!closed) {
            closed = true
            owner.close()
        }
    }
}

private fun syncDirectory(directory: File) {
    val descriptor = Os.open(directory.path, OsConstants.O_RDONLY or OsConstants.O_CLOEXEC, 0)
    try { check(OsConstants.S_ISDIR(Os.fstat(descriptor).st_mode)); Os.fsync(descriptor) } finally { Os.close(descriptor) }
}

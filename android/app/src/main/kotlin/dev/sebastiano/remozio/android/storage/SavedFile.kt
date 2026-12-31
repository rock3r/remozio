package dev.sebastiano.remozio.android.storage

import android.util.AtomicFile
import java.io.File
import java.io.FileInputStream
import java.io.FileNotFoundException

/**
 * [AtomicFile] writes `NAME.new` and renames it when the save is complete.
 * A `NAME.new` alone is a first save that stopped halfway, so nothing was saved and the next save replaces it.
 */
internal fun AtomicFile.hasSavedVersion() = baseFile.exists() || File(baseFile.path + ".bak").exists()

/** Null means that nothing was saved. A saved file that cannot be opened still fails. */
internal fun AtomicFile.openSaved(): FileInputStream? = try { openRead() } catch (failure: FileNotFoundException) {
    if (hasSavedVersion()) throw failure
    null
}

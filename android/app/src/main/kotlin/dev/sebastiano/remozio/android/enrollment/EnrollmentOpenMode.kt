package dev.sebastiano.remozio.android.enrollment

import dev.remozio.phone.enrollment.EnrollmentStoreUnavailable

internal enum class EnrollmentOpenMode { EMPTY, OPEN, CREATE }

/** [firstSaveUnfinished]: the first archive was started and never stored, so no Mac can be lost by starting again. */
internal fun enrollmentOpenMode(
    hasKey: Boolean, hasArchive: Boolean, firstSaveUnfinished: Boolean, createIfAbsent: Boolean,
): EnrollmentOpenMode {
    if (!firstSaveUnfinished && hasKey != hasArchive) throw EnrollmentStoreUnavailable()
    return when {
        firstSaveUnfinished -> if (createIfAbsent) EnrollmentOpenMode.CREATE else EnrollmentOpenMode.EMPTY
        hasKey -> EnrollmentOpenMode.OPEN
        createIfAbsent -> EnrollmentOpenMode.CREATE
        else -> EnrollmentOpenMode.EMPTY
    }
}

package org.shelfarr.app.update

enum class UpdateProblem {
    OFFLINE,

    SERVER,

    BAD_FEED,

    WRONG_APP,

    UNTRUSTED_LOCATION,

    TOO_LARGE,

    INCOMPLETE,

    CHECKSUM,

    IDENTITY,

    STORAGE,

    INCOMPATIBLE,

    INSTALL_FAILED,
}

class UpdateException(
    val problem: UpdateProblem,
    message: String,
    cause: Throwable? = null,
    val status: Int? = null,
) : Exception(message, cause) {
    val isTransient: Boolean get() = problem == UpdateProblem.OFFLINE || problem == UpdateProblem.SERVER
}

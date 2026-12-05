package org.shelfarr.app.reader.pages

import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow

class PageProgress {
    private val position = MutableStateFlow(0)

    val page: StateFlow<Int> = position.asStateFlow()

    private val mutableCommands = MutableSharedFlow<PageCommand>(extraBufferCapacity = 8)

    val commands: SharedFlow<PageCommand> = mutableCommands.asSharedFlow()

    private var pageCount = 0
    private var place = 0
    private var onRead: (index: Int, observedAtEpochMs: Long) -> Unit = { _, _ -> }

    val readingPlace: Int get() = place

    fun open(pageCount: Int, index: Int, onRead: (index: Int, observedAtEpochMs: Long) -> Unit) {
        this.pageCount = pageCount
        this.onRead = onRead
        place = index.coerceIn(0, (pageCount - 1).coerceAtLeast(0))
        position.value = place
    }

    fun onSettled(index: Int) {
        if (index in 0 until pageCount) position.value = index
    }

    fun onShown(index: Int, observedAtEpochMs: Long) {
        if (index !in 0 until pageCount || index == place) return
        place = index
        onRead(index, observedAtEpochMs)
    }

    fun turn(delta: Int) {
        if (pageCount <= 0) return
        val target = (position.value + delta).coerceIn(0, pageCount - 1)
        if (target != position.value) mutableCommands.tryEmit(PageCommand(target, animate = true))
    }

    fun goToSaved(index: Int) {
        if (pageCount <= 0) return
        val target = index.coerceIn(0, pageCount - 1)
        place = target
        position.value = target
        mutableCommands.tryEmit(PageCommand(target, animate = false))
    }
}

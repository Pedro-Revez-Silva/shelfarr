package org.shelfarr.app.ui.player

import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import org.shelfarr.app.AppContainer
import org.shelfarr.app.core.ApiException
import org.shelfarr.app.core.Progress
import org.shelfarr.app.core.ProgressSync
import org.shelfarr.app.core.Publication
import org.shelfarr.app.core.ResumeDecision
import org.shelfarr.app.core.SavedPosition
import org.shelfarr.app.core.SyncStatus

sealed interface PlayerState {
    data object Loading : PlayerState
    data class ChooseResume(val publication: Publication, val local: SavedPosition, val server: Progress) : PlayerState
    data class Active(val notice: String? = null) : PlayerState
    data class Failed(val error: Throwable) : PlayerState
    data object NoAudio : PlayerState
}

class PlayerViewModel(
    private val container: AppContainer,
    private val publicationId: String,
    private val playOnOpen: Boolean = false,
) : ViewModel() {
    private val account = container.currentAccount()
    private val sync: ProgressSync? = account?.progress?.sync(publicationId)

    private val mutableState = MutableStateFlow<PlayerState>(PlayerState.Loading)
    val state: StateFlow<PlayerState> = mutableState.asStateFlow()

    val playback = container.playback.snapshot
    val syncStatus: StateFlow<SyncStatus> = sync?.status ?: MutableStateFlow(SyncStatus.Idle)

    init {
        start()
    }

    fun start() {
        val active = container.playback.snapshot.value
        if (active.publication?.id == publicationId && active.narration == null) {
            mutableState.value = PlayerState.Active()
            return
        }
        val services = account ?: return
        mutableState.value = PlayerState.Loading
        viewModelScope.launch {
            try {
                var offline = false
                val online = try {
                    services.publication(publicationId)
                } catch (error: ApiException.Offline) {
                    if (error.certificate) throw error
                    offline = true
                    null
                }
                val download = services.downloads.find(publicationId)?.takeIf { it.isReady }
                    ?.takeIf { online == null || it.matches(online) }
                val publication = online ?: download?.publication ?: throw ApiException.Offline()
                if (publication.audioAssets.isEmpty()) {
                    mutableState.value = PlayerState.NoAudio
                    return@launch
                }
                localFiles = download?.let(services.downloads::filesFor)
                if (offline && localFiles == null) throw ApiException.Offline()
                val offlineNotice = if (offline) "Playing the download on this device. Your place will sync when you're back online." else null
                when (val decision = ResumeDecision.decide(publication, publication.progress, sync?.snapshot(), offline = offline)) {
                    ResumeDecision.Beginning -> openAudio(publication, null, 0, offlineNotice)
                    is ResumeDecision.Continue ->
                        openAudio(publication, decision.position, decision.baseVersion, offlineNotice, decision.observedAtEpochMs)
                    is ResumeDecision.Choose ->
                        mutableState.value = PlayerState.ChooseResume(publication, decision.local, decision.server)
                    is ResumeDecision.EditionChanged -> openAudio(
                        publication,
                        null,
                        decision.staleVersion,
                        "These audio files were replaced, so your old place doesn't apply. Starting from the beginning.",
                    )
                }
            } catch (error: ApiException) {
                mutableState.value = PlayerState.Failed(error)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                mutableState.value = PlayerState.Failed(ApiException.Protocol(error))
            }
        }
    }

    private var localFiles: Map<String, java.io.File>? = null

    fun chooseResume(keepLocal: Boolean) {
        val choice = mutableState.value as? PlayerState.ChooseResume ?: return
        mutableState.value = PlayerState.Loading
        viewModelScope.launch {
            try {
                val position = if (keepLocal) choice.local else SavedPosition.from(choice.server)
                sync?.chooseAtOpen(position, choice.server, keepLocal)
                openAudio(choice.publication, position, choice.server.version)
            } catch (error: ApiException) {
                mutableState.value = PlayerState.Failed(error)
            } catch (cancelled: kotlinx.coroutines.CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                mutableState.value = PlayerState.Failed(ApiException.Protocol(error))
            }
        }
    }

    private suspend fun openAudio(
        publication: Publication,
        start: SavedPosition?,
        baseVersion: Int,
        notice: String? = null,
        observedAtEpochMs: Long? = null,
    ) {
        val session = account?.session ?: return
        val target = sync ?: return
        target.begin(start, baseVersion, observedAtEpochMs, publication.playableAssets.map { it.id })
        container.playback.load(publication, session.server, target, start, localFiles, playOnLoad = playOnOpen)
        mutableState.value = PlayerState.Active(notice)
    }

    fun keepThisPlace() {
        val target = sync ?: return
        container.scope.launch { target.keepLocal() }
    }

    fun useOtherPlace() {
        val target = sync ?: return
        viewModelScope.launch { target.useServer()?.let(container.playback::jumpTo) }
    }
}

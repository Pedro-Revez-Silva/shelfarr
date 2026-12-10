package org.shelfarr.app.core

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.util.Log
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

class NetworkMonitor(context: Context) {
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val state = MutableStateFlow(current())
    val online: StateFlow<Boolean> = state.asStateFlow()

    init {
        try {
            connectivity.registerDefaultNetworkCallback(object : ConnectivityManager.NetworkCallback() {
                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                    state.value = capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                }

                override fun onLost(network: Network) {
                    state.value = false
                }
            })
        } catch (error: RuntimeException) {
            Log.w("ShelfarrNetwork", "Could not watch connectivity", error)
        }
    }

    fun isUnmetered(): Boolean = try {
        connectivity.activeNetwork != null && !connectivity.isActiveNetworkMetered
    } catch (error: RuntimeException) {
        Log.w("ShelfarrNetwork", "Could not read the network's metering", error)
        false
    }

    private fun current(): Boolean {
        val network = connectivity.activeNetwork ?: return false
        return connectivity.getNetworkCapabilities(network)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) == true
    }
}

package org.shelfarr.app.ui

import android.net.Uri
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.navigation.NavGraph.Companion.findStartDestination
import androidx.navigation.NavGraphBuilder
import androidx.navigation.NavHostController
import androidx.navigation.NavType
import androidx.navigation.navArgument
import org.shelfarr.app.core.Publication
import org.shelfarr.app.ui.find.FindDestination
import org.shelfarr.app.ui.find.FindScreen
import org.shelfarr.app.ui.find.FindViewModel
import org.shelfarr.app.ui.find.RequestScreen
import org.shelfarr.app.ui.find.RequestsScreen
import org.shelfarr.app.ui.find.TitleScreen

@Composable
internal fun FindNavigation(find: FindViewModel, navController: NavHostController, openBrowser: (String) -> Unit) {
    LaunchedEffect(find) { find.openBrowser.collect(openBrowser) }
    LaunchedEffect(find, navController) {
        find.destinations.collect { destination ->
            when (destination) {
                FindDestination.Title -> navController.navigate(FIND_TITLE) { launchSingleTop = true }
                is FindDestination.Request -> navController.navigate("request/${Uri.encode(destination.id)}") {
                    popUpTo(FIND_TITLE) { inclusive = true }
                    launchSingleTop = true
                }
            }
        }
    }
}

internal fun NavGraphBuilder.findScreens(
    find: FindViewModel,
    navController: NavHostController,
    host: String,
    accountName: String,
    openWebsite: () -> Unit,
    openPublication: (Publication) -> Unit,
    openDetails: (String) -> Unit = { id -> navController.navigate("details/${Uri.encode(id)}") },
    openFind: () -> Unit = {
        navController.navigate(FIND) {
            popUpTo(navController.graph.findStartDestination().id) { saveState = true }
            launchSingleTop = true
            restoreState = true
        }
    },
) {
    screen(FIND) {
        val access by find.access.collectAsStateWithLifecycle()
        val state by find.find.collectAsStateWithLifecycle()
        LifecycleResumeEffect(find) {
            find.onShown()
            onPauseOrDispose {}
        }
        LaunchedEffect(find) { find.followRequests() }
        FindScreen(
            access = access,
            state = state,
            host = host,
            accountName = accountName,
            onQuery = find::setQuery,
            onClearQuery = find::clearQuery,
            onSearch = find::search,
            onChoose = find::choose,
            onOpenRequest = find::openRequest,
            onAllow = find::allowRequesting,
            onReopenBrowser = find::reopenApproval,
            onCancelApproval = find::cancelApproval,
            onOpenWebsite = openWebsite,
            onRetryRequests = find::loadRequests,
        )
    }
    screen(REQUESTS) {
        val access by find.access.collectAsStateWithLifecycle()
        val state by find.find.collectAsStateWithLifecycle()
        LifecycleResumeEffect(find) {
            find.onShown()
            onPauseOrDispose {}
        }
        LaunchedEffect(find) { find.followRequests() }
        RequestsScreen(
            access = access,
            state = state,
            host = host,
            accountName = accountName,
            onOpenRequest = find::openRequest,
            onRefresh = find::loadRequests,
            onFind = openFind,
            onAllow = find::allowRequesting,
            onReopenBrowser = find::reopenApproval,
            onCancelApproval = find::cancelApproval,
            onOpenWebsite = openWebsite,
        )
    }
    screen(FIND_TITLE) {
        val state by find.title.collectAsStateWithLifecycle()
        TitleScreen(
            state = state,
            onBack = navController::popBackStack,
            onToggle = find::toggleFormat,
            onSubmit = { find.submit(state.formats) },
            onOpenPublication = openDetails,
            onOpenRequest = find::openRequest,
        )
    }
    screen(REQUEST, listOf(navArgument("id") { type = NavType.StringType })) { entry ->
        val id = requireNotNull(entry.arguments?.getString("id"))
        val state by find.track.collectAsStateWithLifecycle()
        LifecycleResumeEffect(find, id) {
            find.followId(id)
            find.startTracking(id)
            onPauseOrDispose { find.stopTracking() }
        }
        RequestScreen(
            state = state,
            host = host,
            onBack = navController::popBackStack,
            onOpen = { publicationId -> find.openPublication(publicationId, openPublication) },
            onDetails = openDetails,
            onCancel = find::cancelRequest,
            onRetry = { find.startTracking(id) },
        )
    }
}

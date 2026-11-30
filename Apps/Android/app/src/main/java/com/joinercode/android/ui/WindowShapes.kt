package com.joinercode.android.ui

import androidx.activity.compose.LocalActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.window.layout.FoldingFeature
import androidx.window.layout.WindowInfoTracker
import androidx.window.layout.WindowMetricsCalculator
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map

/**
 * The window's size and its fold, as they change: folding, unfolding, rotating and half opening all arrive as
 * a configuration change (the activity handles them in place) or a new window layout from Jetpack WindowManager.
 */
@Composable
fun currentWindowShape(): WindowShape {
    val activity = LocalActivity.current
    val config = LocalConfiguration.current
    val density = LocalDensity.current.density
    val foldFlow = remember(activity) {
        if (activity == null) flowOf(null)
        else WindowInfoTracker.getOrCreate(activity).windowLayoutInfo(activity)
            .map { info -> info.displayFeatures.filterIsInstance<FoldingFeature>().firstOrNull() }
    }
    val feature by foldFlow.collectAsStateWithLifecycle(null)
    val bounds = remember(activity, config) { activity?.let { WindowMetricsCalculator.getOrCreate().computeCurrentWindowMetrics(it).bounds } }
    val width = bounds?.let { it.width() / density } ?: config.screenWidthDp.toFloat()
    val height = bounds?.let { it.height() / density } ?: config.screenHeightDp.toFloat()
    val fold = feature?.let { f ->
        val vertical = f.orientation == FoldingFeature.Orientation.VERTICAL
        val r = f.bounds
        Fold(vertical, f.isSeparating, f.state == FoldingFeature.State.HALF_OPENED,
            (if (vertical) r.left else r.top) / density, (if (vertical) r.right else r.bottom) / density)
    }
    return WindowShape(width, height, fold)
}

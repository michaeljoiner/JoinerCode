package com.joinercode.android.ui

import android.Manifest
import android.content.pm.PackageManager
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.HorizontalDivider
import androidx.compose.foundation.clickable
import androidx.compose.material3.RadioButton
import androidx.compose.material3.RadioButtonDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.joinercode.android.BuildConfig
import com.joinercode.android.MainActivity
import com.joinercode.android.app.AppModel
import com.joinercode.android.app.Platform
import com.joinercode.android.feed.ReaderVisibility

@Composable
fun SettingsScreen(model: AppModel) {
    val c = JC.c
    val context = LocalContext.current
    val stay by model.stayConnected.collectAsState()
    val visibility by model.visibility.collectAsState()
    val links by model.links.collectAsState()
    val many = links.size > 1
    val notificationsOn = context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED

    Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState())) {
        ScreenTitle("Settings")
        ComputersSection(model)
        HorizontalDivider(color = c.line, modifier = Modifier.padding(top = 4.dp))

        SectionLabel("Notifications", modifier = Modifier.padding(start = 20.dp, top = 16.dp))
        val where = if (many) "your computers" else if (links.firstOrNull()?.computer?.value?.platform == Platform.MAC) "the Mac" else "the computer"
        Toggle("Stay connected", "Keeps the link to $where open while the app is closed, so requests from your agents arrive as notifications. " +
            (if (many) "Only computers with notifications on stay connected. " else "") +
            "Shows an ongoing notification and uses some battery.", stay) {
            if (it) (context as? MainActivity)?.askForNotifications()
            model.setStayConnected(it)
        }
        if (!notificationsOn) {
            TextButton({ (context as? MainActivity)?.askForNotifications() }, Modifier.padding(start = 8.dp)) { Text("Allow notifications", color = c.accent) }
        }
        HorizontalDivider(color = c.line, modifier = Modifier.padding(top = 8.dp))

        SectionLabel("Reader", modifier = Modifier.padding(start = 20.dp, top = 16.dp))
        ReaderVisibility.entries.forEach { mode ->
            Row(Modifier.fillMaxWidth().clickable { model.setVisibility(mode) }.padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically) {
                RadioButton(visibility == mode, { model.setVisibility(mode) }, colors = RadioButtonDefaults.colors(selectedColor = c.accent))
                Column(Modifier.weight(1f)) {
                    Text(mode.label, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium)
                    Text(mode.blurb, color = c.text2, fontSize = 13.sp)
                }
            }
        }
        HorizontalDivider(color = c.line, modifier = Modifier.padding(top = 8.dp))

        SectionLabel("Terminal", modifier = Modifier.padding(start = 20.dp, top = 16.dp))
        TerminalTextSize(model)
        HorizontalDivider(color = c.line, modifier = Modifier.padding(top = 8.dp))

        SectionLabel("About", modifier = Modifier.padding(start = 20.dp, top = 16.dp))
        Text("JoinerCode ${BuildConfig.VERSION_NAME} for Android", Modifier.padding(horizontal = 20.dp, vertical = 12.dp), color = c.text2, fontSize = 13.sp)
    }
}

/** The terminal's text size: a slider with a live sample, and a way back to the size that follows the window. */
@Composable
private fun TerminalTextSize(model: AppModel) {
    val c = JC.c
    val picked by model.terminalTextSize.collectAsState()
    val window = currentWindowShape()
    val default = TerminalText.defaultSize(window.width, window.height)
    val size = TerminalText.size(picked, window.width, window.height)
    Column(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text("Terminal text size", Modifier.weight(1f), color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium)
            Text(if (picked == null) "${sizeLabel(size)} (default)" else sizeLabel(size), color = c.text2, fontSize = 14.sp)
        }
        Text("Pinch the terminal with two fingers to change it there too. Your phone's font size setting also applies.",
            color = c.text2, fontSize = 13.sp)
        Slider(size, { model.setTerminalTextSize(TerminalText.clamp(it), save = false) },
            valueRange = TerminalText.MIN..TerminalText.MAX,
            onValueChangeFinished = { model.setTerminalTextSize(model.terminalTextSize.value) },
            colors = SliderDefaults.colors(thumbColor = c.accent, activeTrackColor = c.accent))
        Text("$ swift test --filter Supervision", Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).background(TerminalColors.background)
            .padding(horizontal = 12.dp, vertical = 10.dp), color = TerminalColors.foreground, fontFamily = FontFamily.Monospace,
            fontSize = size.sp, lineHeight = (size * 1.25f).sp, maxLines = 1, overflow = TextOverflow.Clip, softWrap = false)
        if (picked != null) {
            TextButton({ model.setTerminalTextSize(null) }, contentPadding = PaddingValues(0.dp)) {
                Text("Reset to default (${sizeLabel(default)})", color = c.accent)
            }
        }
    }
}

private fun sizeLabel(sp: Float) = if (sp % 1f == 0f) "${sp.toInt()} pt" else "$sp pt"

@Composable
private fun Toggle(title: String, detail: String, on: Boolean, set: (Boolean) -> Unit) {
    val c = JC.c
    Row(Modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Column(Modifier.weight(1f)) {
            Text(title, color = c.text, fontSize = 16.sp, fontWeight = FontWeight.Medium)
            Text(detail, color = c.text2, fontSize = 13.sp)
        }
        Switch(on, set, colors = SwitchDefaults.colors(checkedTrackColor = c.accent, checkedThumbColor = c.onAccent))
    }
}

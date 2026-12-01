package com.the356company.sendsnap

import android.app.PendingIntent
import android.content.Intent
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService

/**
 * Android Quick Settings Tile ("SendSnap Air") that appears alongside Wi-Fi,
 * Hotspot, and Bluetooth in the notification shade. Tapping it opens SendSnap
 * directly to the Pairable Devices & Air Share screen.
 */
class SendSnapTileService : TileService() {

    companion object {
        const val EXTRA_OPEN_PAIRING = "com.the356company.sendsnap.EXTRA_OPEN_PAIRING"
    }

    override fun onStartListening() {
        super.onStartListening()
        qsTile?.apply {
            state = if (AirGrabOverlayService.isRunning) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
            label = "SendSnap Air"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                subtitle = if (AirGrabOverlayService.isRunning) "View & Grab ON" else "Pair & Share"
            }
            updateTile()
        }
    }

    override fun onClick() {
        super.onClick()
        val intent = Intent(this, MainActivity::class.java).apply {
            action = Intent.ACTION_MAIN
            addCategory(Intent.CATEGORY_LAUNCHER)
            putExtra(EXTRA_OPEN_PAIRING, true)
            addFlags(
                Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP
            )
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pendingIntent = PendingIntent.getActivity(
                this,
                35601,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pendingIntent)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(intent)
        }
    }
}

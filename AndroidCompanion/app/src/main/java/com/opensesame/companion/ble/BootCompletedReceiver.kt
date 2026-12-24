package com.opensesame.companion.ble

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** Resumes BLE proximity guarding automatically after Android device reboot if computers are paired. */
class BootCompletedReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) {
            SesameGuardService.startIfPermitted(context)
        }
    }
}

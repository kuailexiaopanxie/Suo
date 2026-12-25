package com.opensesame.companion.ble

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import com.opensesame.companion.core.ResponseFlags
import kotlin.math.sqrt

/**
 * Zero-permission ultra-low-power hardware IMU motion monitor (5 Hz batched accelerometer).
 * Distinguishes "physically motionless on desk" vs "picked up / walking" so desktop RSSI filters
 * stay rock-solid while stationary and immediately enter high-responsiveness tracking on movement.
 */
class DeviceMotionMonitor(
    context: Context,
    private val onBecameMoving: (() -> Unit)? = null
) : SensorEventListener {
    private val sensorManager = context.applicationContext.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private val linearSensor: Sensor? = sensorManager?.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION)
    private val accelSensor: Sensor? = sensorManager?.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)

    @Volatile private var running = false
    @Volatile private var usingLinear = false
    @Volatile private var sampleCount = 0
    @Volatile private var lastSampleMs = 0L
    @Volatile private var lastMovementMs = 0L
    @Volatile private var wasStationary = false

    // Gravity low-pass estimate used only when falling back to raw TYPE_ACCELEROMETER
    private var gravityInit = false
    private var gx = 0f
    private var gy = 0f
    private var gz = 0f

    @Synchronized
    fun start() {
        if (running) return
        val mgr = sensorManager ?: return
        val sensor = linearSensor ?: accelSensor ?: return
        usingLinear = (sensor.type == Sensor.TYPE_LINEAR_ACCELERATION)
        gravityInit = false
        sampleCount = 0
        lastSampleMs = 0L
        lastMovementMs = System.currentTimeMillis()
        wasStationary = false

        // 5 Hz sampling with 500ms hardware FIFO batching keeps SoC sensor-hub power negligible
        val registered = mgr.registerListener(this, sensor, 200_000, 500_000)
        running = registered
    }

    @Synchronized
    fun stop() {
        if (!running) return
        running = false
        wasStationary = false
        try {
            sensorManager?.unregisterListener(this)
        } catch (_: Exception) {
        }
    }

    fun isActivelyMoving(nowMs: Long = System.currentTimeMillis()): Boolean {
        if (!running || sampleCount < 4 || (nowMs - lastSampleMs) > STALE_SAMPLE_MS) return false
        return (nowMs - lastMovementMs) < STATIONARY_SETTLE_MS
    }

    /**
     * Returns authenticated `ResponseFlags` motion bits, or `0` when IMU data is unavailable/stale
     * so the desktop never mistakenly treats a background-throttled walking phone as stationary.
     */
    fun currentMotionFlags(nowMs: Long = System.currentTimeMillis()): Int {
        if (!running || sampleCount < 4 || (nowMs - lastSampleMs) > STALE_SAMPLE_MS) {
            return 0
        }
        val stationary = (nowMs - lastMovementMs) >= STATIONARY_SETTLE_MS
        return if (stationary) {
            ResponseFlags.MOTION_KNOWN or ResponseFlags.DEVICE_STATIONARY
        } else {
            ResponseFlags.MOTION_KNOWN
        }
    }

    override fun onSensorChanged(event: SensorEvent?) {
        if (event == null || !running) return
        val now = System.currentTimeMillis()
        val x = event.values[0]
        val y = event.values[1]
        val z = event.values[2]

        val linearMag: Float = if (usingLinear) {
            sqrt(x * x + y * y + z * z)
        } else {
            if (!gravityInit) {
                gx = x
                gy = y
                gz = z
                gravityInit = true
                0f
            } else {
                val alpha = 0.85f
                gx = alpha * gx + (1f - alpha) * x
                gy = alpha * gy + (1f - alpha) * y
                gz = alpha * gz + (1f - alpha) * z
                val lx = x - gx
                val ly = y - gy
                val lz = z - gz
                sqrt(lx * lx + ly * ly + lz * lz)
            }
        }

        sampleCount++
        lastSampleMs = now

        val threshold = if (usingLinear) LINEAR_MOVE_THRESHOLD else RAW_ACCEL_MOVE_THRESHOLD
        if (linearMag >= threshold) {
            val transitionedFromStill = wasStationary
            lastMovementMs = now
            wasStationary = false
            if (transitionedFromStill) {
                onBecameMoving?.invoke()
            }
        } else if (sampleCount >= 4 && (now - lastMovementMs) >= STATIONARY_SETTLE_MS) {
            wasStationary = true
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {
        // No-op
    }

    companion object {
        private const val LINEAR_MOVE_THRESHOLD = 0.32f     // m/s^2 (desk motionless is ~0.02-0.08)
        private const val RAW_ACCEL_MOVE_THRESHOLD = 0.38f  // m/s^2 high-pass filtered
        private const val STATIONARY_SETTLE_MS = 3_000L     // 3.0s continuous stillness -> stationary
        private const val STALE_SAMPLE_MS = 3_500L          // fail-safe if OEM Doze throttles sensor
    }
}

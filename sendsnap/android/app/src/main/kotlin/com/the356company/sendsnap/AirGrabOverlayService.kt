package com.the356company.sendsnap

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Matrix
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.DisplayMetrics
import android.util.Size
import android.view.WindowManager
import android.widget.Toast
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import com.google.mediapipe.framework.image.BitmapImageBuilder
import com.google.mediapipe.tasks.core.BaseOptions
import com.google.mediapipe.tasks.vision.core.RunningMode
import com.google.mediapipe.tasks.vision.handlandmarker.HandLandmarker
import com.google.mediapipe.tasks.vision.handlandmarker.HandLandmarkerResult
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import kotlin.math.hypot

/**
 * Foreground service that enables Huawei-style "View & Grab" outside SendSnap:
 * keeps front-camera hand gesture detection running while the user views
 * images in any app, captures the screen via MediaProjection on an open->fist
 * Grab gesture, and forwards the captured image to MainActivity/Flutter to
 * stage for the paired device.
 */
class AirGrabOverlayService : Service(), LifecycleOwner {

    companion object {
        const val ACTION_START = "com.the356company.sendsnap.ACTION_START_AIR_GRAB"
        const val ACTION_STOP = "com.the356company.sendsnap.ACTION_STOP_AIR_GRAB"
        const val ACTION_AIR_GRAB_CAPTURED = "com.the356company.sendsnap.ACTION_AIR_GRAB_CAPTURED"
        const val ACTION_SERVICE_STATE_CHANGED = "com.the356company.sendsnap.ACTION_AIR_SERVICE_STATE"
        const val EXTRA_RESULT_CODE = "result_code"
        const val EXTRA_RESULT_DATA = "result_data"
        const val EXTRA_FILE_PATH = "file_path"
        const val EXTRA_IS_RUNNING = "is_running"

        private const val CHANNEL_ID = "sendsnap_air_grab"
        private const val NOTIFICATION_ID = 35602

        @Volatile
        var isRunning: Boolean = false
            private set
    }

    private lateinit var lifecycleRegistry: LifecycleRegistry
    private val mainHandler = Handler(Looper.getMainLooper())
    private val lock = Any()
    private val lifecycleExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private var analysisExecutor: ExecutorService? = null

    private var handLandmarker: HandLandmarker? = null
    private var cameraProvider: ProcessCameraProvider? = null
    private var mediaProjection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null

    private var screenWidth = 1080
    private var screenHeight = 1920
    private var screenDensity = 320

    @Volatile
    private var lastProcessedTimeMs = 0L

    @Volatile
    private var lastGrabMs = 0L

    private var confirmedPosture = 0 // 0 = none, 1 = open, 2 = fist
    private var pendingPosture = 0
    private var pendingCount = 0
    private var lastUndetectedMs = 0L

    override val lifecycle: Lifecycle
        get() = lifecycleRegistry

    override fun onCreate() {
        super.onCreate()
        lifecycleRegistry = LifecycleRegistry(this)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_CREATE)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_START)
        lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_RESUME)
        resolveScreenMetrics()
        createNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelfCleanly()
            return START_NOT_STICKY
        }

        val resultCode = intent?.getIntExtra(EXTRA_RESULT_CODE, Activity.RESULT_CANCELED)
            ?: Activity.RESULT_CANCELED
        val resultData = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent?.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent?.getParcelableExtra<Intent>(EXTRA_RESULT_DATA)
        }

        if (resultCode != Activity.RESULT_OK || resultData == null) {
            stopSelfCleanly()
            return START_NOT_STICKY
        }

        startAsForeground()

        val projMgr = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val projection = projMgr.getMediaProjection(resultCode, resultData)
        if (projection == null) {
            stopSelfCleanly()
            return START_NOT_STICKY
        }
        mediaProjection = projection
        projection.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                stopSelfCleanly()
            }
        }, mainHandler)

        setupVirtualDisplay(projection)
        isRunning = true
        broadcastState(true)
        startCameraAndLandmarker()
        return START_NOT_STICKY
    }

    private fun startAsForeground() {
        val notification = buildNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun buildNotification(
        title: String = "SendSnap Air Grab is active",
        text: String = "View any photo and close your fist to grab it for your paired device."
    ): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            putExtra(SendSnapTileService.EXTRA_OPEN_PAIRING, true)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val openPending = PendingIntent.getActivity(
            this,
            35603,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        val stopIntent = Intent(this, AirGrabOverlayService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this,
            35604,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_qs_sendsnap)
            .setContentTitle(title)
            .setContentText(text)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openPending)
            .addAction(0, "Stop", stopPending)
            .build()
    }

    private fun showGrabbedFeedback() {
        Toast.makeText(
            applicationContext,
            "Grabbed! Open your hand at your paired device to drop",
            Toast.LENGTH_SHORT
        ).show()

        val nm = getSystemService(NotificationManager::class.java)
        nm?.notify(
            NOTIFICATION_ID,
            buildNotification(
                title = "Image grabbed! Ready to drop",
                text = "Open your hand at your paired device to send."
            )
        )
        mainHandler.postDelayed({
            if (isRunning) {
                nm?.notify(NOTIFICATION_ID, buildNotification())
            }
        }, 6000L)
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "SendSnap Air Grab",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "Allows grabbing viewed images from any app with a hand gesture"
            }
            val nm = getSystemService(NotificationManager::class.java)
            nm?.createNotificationChannel(channel)
        }
    }

    private fun resolveScreenMetrics() {
        val wm = getSystemService(Context.WINDOW_SERVICE) as WindowManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = wm.currentWindowMetrics.bounds
            screenWidth = bounds.width().coerceAtLeast(360)
            screenHeight = bounds.height().coerceAtLeast(640)
            screenDensity = resources.displayMetrics.densityDpi
        } else {
            val metrics = DisplayMetrics()
            @Suppress("DEPRECATION")
            wm.defaultDisplay.getRealMetrics(metrics)
            screenWidth = metrics.widthPixels.coerceAtLeast(360)
            screenHeight = metrics.heightPixels.coerceAtLeast(640)
            screenDensity = metrics.densityDpi
        }
    }

    private fun setupVirtualDisplay(projection: MediaProjection) {
        val reader = ImageReader.newInstance(
            screenWidth,
            screenHeight,
            PixelFormat.RGBA_8888,
            2
        )
        imageReader = reader
        virtualDisplay = projection.createVirtualDisplay(
            "SendSnapAirGrab",
            screenWidth,
            screenHeight,
            screenDensity,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            reader.surface,
            null,
            mainHandler
        )
    }

    private fun startCameraAndLandmarker() {
        val executor = Executors.newSingleThreadExecutor()
        analysisExecutor = executor
        lifecycleExecutor.execute {
            try {
                val baseOptions = BaseOptions.builder()
                    .setModelAssetPath("hand_landmarker.task")
                    .build()
                val options = HandLandmarker.HandLandmarkerOptions.builder()
                    .setBaseOptions(baseOptions)
                    .setRunningMode(RunningMode.LIVE_STREAM)
                    .setNumHands(1)
                    .setMinHandDetectionConfidence(0.45f)
                    .setMinHandPresenceConfidence(0.45f)
                    .setMinTrackingConfidence(0.45f)
                    .setResultListener { result, _ -> handleResult(result) }
                    .setErrorListener { }
                    .build()

                val created = HandLandmarker.createFromOptions(applicationContext, options)
                synchronized(lock) {
                    handLandmarker?.close()
                    handLandmarker = created
                }

                mainHandler.post {
                    val cameraFuture = ProcessCameraProvider.getInstance(applicationContext)
                    cameraFuture.addListener({
                        try {
                            val provider = cameraFuture.get()
                            cameraProvider = provider
                            val resolutionSelector = ResolutionSelector.Builder()
                                .setResolutionStrategy(
                                    ResolutionStrategy(
                                        Size(480, 360),
                                        ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER
                                    )
                                )
                                .build()
                            val analyzer = ImageAnalysis.Builder()
                                .setResolutionSelector(resolutionSelector)
                                .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                                .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_RGBA_8888)
                                .build()
                                .also { analysis ->
                                    analysis.setAnalyzer(executor) { proxy ->
                                        processImageProxy(proxy)
                                    }
                                }
                            provider.unbindAll()
                            provider.bindToLifecycle(
                                this,
                                CameraSelector.DEFAULT_FRONT_CAMERA,
                                analyzer
                            )
                        } catch (_: Throwable) {
                            mainHandler.post { stopSelfCleanly() }
                        }
                    }, ContextCompat.getMainExecutor(applicationContext))
                }
            } catch (_: Throwable) {
                mainHandler.post { stopSelfCleanly() }
            }
        }
    }

    private fun processImageProxy(imageProxy: ImageProxy) {
        try {
            if (!isRunning) return
            val nowMs = SystemClock.uptimeMillis()
            if (nowMs - lastProcessedTimeMs < 90L) return
            lastProcessedTimeMs = nowMs

            val bitmap = imageProxy.toBitmap()
            val matrix = Matrix().apply {
                val rotation = imageProxy.imageInfo.rotationDegrees.toFloat()
                if (rotation != 0f) postRotate(rotation)
                postScale(-1f, 1f)
            }
            val transformed = Bitmap.createBitmap(
                bitmap, 0, 0, bitmap.width, bitmap.height, matrix, true
            )
            if (transformed !== bitmap) bitmap.recycle()
            val mpImage = BitmapImageBuilder(transformed).build()
            synchronized(lock) {
                if (isRunning) {
                    handLandmarker?.detectAsync(mpImage, nowMs)
                }
            }
        } catch (_: Throwable) {
        } finally {
            imageProxy.close()
        }
    }

    private fun handleResult(result: HandLandmarkerResult) {
        val nowMs = SystemClock.uptimeMillis()
        val hand = result.landmarks().firstOrNull()
        if (hand == null || hand.size < 21) {
            pendingPosture = 0
            pendingCount = 0
            if (lastUndetectedMs == 0L) lastUndetectedMs = nowMs
            if (nowMs - lastUndetectedMs > 500L) confirmedPosture = 0
            return
        }
        lastUndetectedMs = 0L

        val wrist = hand[0]
        val middleMcp = hand[9]
        val palmSize = hypot((wrist.x() - middleMcp.x()).toDouble(), (wrist.y() - middleMcp.y()).toDouble())
        if (palmSize < 0.001) return

        val pairs = arrayOf(8 to 6, 12 to 10, 16 to 14, 20 to 18)
        var extended = 0
        var curled = 0
        for ((tipIdx, pipIdx) in pairs) {
            val dTip = hypot((hand[tipIdx].x() - wrist.x()).toDouble(), (hand[tipIdx].y() - wrist.y()).toDouble())
            val dPip = hypot((hand[pipIdx].x() - wrist.x()).toDouble(), (hand[pipIdx].y() - wrist.y()).toDouble())
            val ratio = dTip / palmSize
            if (dTip > dPip * 1.12 && ratio > 1.45) extended++
            if (dTip < dPip * 1.05 || ratio < 1.15) curled++
        }

        val rawPosture = when {
            extended >= 1 && curled <= 2 -> 1 // open
            curled >= 3 && extended == 0 -> 2 // fist
            else -> 0
        }

        if (rawPosture == 1 || rawPosture == 2) {
            if (pendingPosture == rawPosture) {
                pendingCount++
            } else {
                pendingPosture = rawPosture
                pendingCount = 1
            }

            if (pendingCount >= 2 && confirmedPosture != rawPosture) {
                val prev = confirmedPosture
                confirmedPosture = rawPosture
                if (prev == 1 && rawPosture == 2 && (nowMs - lastGrabMs) >= 1600L) {
                    lastGrabMs = nowMs
                    mainHandler.post { captureScreenAndEmit() }
                }
            }
        } else {
            pendingPosture = 0
            pendingCount = 0
        }
    }

    private fun captureScreenAndEmit() {
        val reader = imageReader ?: return
        val image = try {
            reader.acquireLatestImage()
        } catch (_: Exception) {
            null
        } ?: return

        try {
            val plane = image.planes[0]
            val buffer = plane.buffer
            val pixelStride = plane.pixelStride
            val rowStride = plane.rowStride
            val rowPadding = rowStride - pixelStride * screenWidth

            val rawBitmap = Bitmap.createBitmap(
                screenWidth + rowPadding / pixelStride,
                screenHeight,
                Bitmap.Config.ARGB_8888
            )
            rawBitmap.copyPixelsFromBuffer(buffer)
            val cropped = if (rowPadding > 0) {
                Bitmap.createBitmap(rawBitmap, 0, 0, screenWidth, screenHeight).also {
                    rawBitmap.recycle()
                }
            } else {
                rawBitmap
            }

            val dir = File(cacheDir, "air_grab_captures")
            if (!dir.exists()) dir.mkdirs()
            val outFile = File(dir, "air_grab_${System.currentTimeMillis()}.png")
            FileOutputStream(outFile).use { fos ->
                cropped.compress(Bitmap.CompressFormat.PNG, 95, fos)
            }
            cropped.recycle()

            triggerHapticFeedback()
            showGrabbedFeedback()
            sendBroadcast(
                Intent(ACTION_AIR_GRAB_CAPTURED).apply {
                    setPackage(packageName)
                    putExtra(EXTRA_FILE_PATH, outFile.absolutePath)
                }
            )
        } catch (_: Throwable) {
        } finally {
            image.close()
        }
    }

    private fun triggerHapticFeedback() {
        try {
            val pattern = longArrayOf(0L, 60L, 60L, 90L)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
                vm.defaultVibrator.vibrate(
                    VibrationEffect.createWaveform(pattern, -1)
                )
            } else {
                @Suppress("DEPRECATION")
                val v = getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    v.vibrate(VibrationEffect.createWaveform(pattern, -1))
                } else {
                    @Suppress("DEPRECATION")
                    v.vibrate(pattern, -1)
                }
            }
        } catch (_: Exception) {}
    }

    private fun broadcastState(running: Boolean) {
        try {
            sendBroadcast(
                Intent(ACTION_SERVICE_STATE_CHANGED).apply {
                    setPackage(packageName)
                    putExtra(EXTRA_IS_RUNNING, running)
                }
            )
        } catch (_: Exception) {}
    }

    private fun stopSelfCleanly() {
        isRunning = false
        broadcastState(false)
        try { cameraProvider?.unbindAll() } catch (_: Exception) {}
        cameraProvider = null
        synchronized(lock) {
            try { handLandmarker?.close() } catch (_: Exception) {}
            handLandmarker = null
        }
        try { analysisExecutor?.shutdownNow() } catch (_: Exception) {}
        analysisExecutor = null
        try { virtualDisplay?.release() } catch (_: Exception) {}
        virtualDisplay = null
        try { imageReader?.close() } catch (_: Exception) {}
        imageReader = null
        try { mediaProjection?.stop() } catch (_: Exception) {}
        mediaProjection = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        stopSelf()
    }

    override fun onDestroy() {
        isRunning = false
        try {
            lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_PAUSE)
            lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_STOP)
            lifecycleRegistry.handleLifecycleEvent(Lifecycle.Event.ON_DESTROY)
        } catch (_: Exception) {}
        try { lifecycleExecutor.shutdownNow() } catch (_: Exception) {}
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null
}

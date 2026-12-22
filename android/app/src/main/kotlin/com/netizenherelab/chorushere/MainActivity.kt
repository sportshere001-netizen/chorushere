package com.netizenherelab.chorushere

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.media.projection.MediaProjectionManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import com.google.zxing.integration.android.IntentIntegrator
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlin.math.roundToInt

class MainActivity : FlutterActivity() {
    companion object {
        private const val METHOD_CHANNEL = "com.netizenherelab.chorushere/native"
        private const val AUDIO_EVENT_CHANNEL = "com.netizenherelab.chorushere/system_audio"
        private const val REQ_MEDIA_PROJECTION = 9102
    }

    private var methodChannel: MethodChannel? = null
    private var pendingQrResult: MethodChannel.Result? = null
    private var pendingProjectionResult: MethodChannel.Result? = null
    private var initialDeepLink: String? = null

    private var hotspotReservation: WifiManager.LocalOnlyHotspotReservation? = null
    private var activeWifiCallback: ConnectivityManager.NetworkCallback? = null
    private var audioDeviceCallback: AudioDeviceCallback? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleIncomingIntent(intent, notifyFlutter = false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent, notifyFlutter = true)
    }

    override fun onDestroy() {
        unregisterAudioCallback()
        stopLocalHotspotInternal()
        releaseWifiRequest()
        super.onDestroy()
    }

    private fun handleIncomingIntent(intent: Intent?, notifyFlutter: Boolean) {
        val uri = intent?.data ?: return
        if (uri.scheme == "chorushere") {
            val link = uri.toString()
            initialDeepLink = link
            if (notifyFlutter) {
                methodChannel?.invokeMethod("onDeepLink", link)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, AUDIO_EVENT_CHANNEL)
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    AudioCaptureService.audioSink = events
                }

                override fun onCancel(arguments: Any?) {
                    AudioCaptureService.audioSink = null
                }
            })

        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialDeepLink" -> {
                    result.success(initialDeepLink)
                    initialDeepLink = null
                }
                "scanQrOffline" -> {
                    pendingQrResult = result
                    val integrator = IntentIntegrator(this)
                    integrator.setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
                    integrator.setPrompt("Point camera at ChorusHere Host QR Code")
                    integrator.setBeepEnabled(true)
                    integrator.setOrientationLocked(false)
                    integrator.initiateScan()
                }
                "startSystemAudio" -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                        result.error("UNSUPPORTED", "Requires Android 10 or newer", null)
                    } else {
                        pendingProjectionResult = result
                        val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                        @Suppress("DEPRECATION")
                        startActivityForResult(mpm.createScreenCaptureIntent(), REQ_MEDIA_PROJECTION)
                    }
                }
                "stopSystemAudio" -> {
                    stopService(Intent(this, AudioCaptureService::class.java))
                    result.success(true)
                }
                "bindWifiNetwork" -> {
                    result.success(bindToOfflineWifiNow())
                }
                "startLocalHotspot" -> {
                    startLocalHotspotInternal(result)
                }
                "stopLocalHotspot" -> {
                    stopLocalHotspotInternal()
                    result.success(true)
                }
                "connectToWifi" -> {
                    val ssid = call.argument<String>("ssid") ?: ""
                    val pass = call.argument<String>("pass") ?: ""
                    connectToWifiInternal(ssid, pass, result)
                }
                "getCurrentAudioOutput" -> {
                    result.success(detectCurrentAudioOutputMap())
                }
                "setSystemVolume" -> {
                    val level = call.argument<Double>("level") ?: 0.75
                    setSystemMediaVolume(level)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        registerAudioCallback()
        bindToOfflineWifiNow()
    }

    private fun setSystemMediaVolume(normalized: Double) {
        try {
            val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            val clamped = normalized.coerceIn(0.0, 1.0)
            val maxVol = am.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
            val targetIndex = (clamped * maxVol).roundToInt().coerceIn(0, maxVol)
            am.setStreamVolume(AudioManager.STREAM_MUSIC, targetIndex, 0)
        } catch (_: Exception) {}
    }

    private fun bindToOfflineWifiNow(): Boolean {
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            @Suppress("DEPRECATION")
            for (net in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(net)
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    cm.bindProcessToNetwork(net)
                    return true
                }
            }
            false
        } catch (_: Exception) {
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun startLocalHotspotInternal(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.error("UNSUPPORTED", "Requires Android 8.0 or newer", null)
            return
        }
        stopLocalHotspotInternal()
        try {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            wm.startLocalOnlyHotspot(object : WifiManager.LocalOnlyHotspotCallback() {
                override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                    hotspotReservation = reservation
                    var ssid = ""
                    var pass = ""
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        val cfg = reservation.softApConfiguration
                        @Suppress("DEPRECATION")
                        ssid = cfg.ssid ?: ""
                        pass = cfg.passphrase ?: ""
                    } else {
                        @Suppress("DEPRECATION")
                        val cfg = reservation.wifiConfiguration
                        @Suppress("DEPRECATION")
                        ssid = cfg?.SSID ?: ""
                        @Suppress("DEPRECATION")
                        pass = cfg?.preSharedKey ?: ""
                    }
                    mainHandler.post {
                        result.success(mapOf("ssid" to ssid, "pass" to pass))
                    }
                }

                override fun onFailed(reason: Int) {
                    mainHandler.post {
                        result.error("HOTSPOT_FAILED", "Could not start offline hotspot (code $reason).", null)
                    }
                }
            }, mainHandler)
        } catch (e: Exception) {
            result.error("HOTSPOT_ERROR", e.message, null)
        }
    }

    private fun stopLocalHotspotInternal() {
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                hotspotReservation?.close()
            }
        } catch (_: Exception) {}
        hotspotReservation = null
    }

    private fun connectToWifiInternal(ssid: String, pass: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || ssid.isEmpty()) {
            result.success(false)
            return
        }
        releaseWifiRequest()
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val specBuilder = WifiNetworkSpecifier.Builder().setSsid(ssid)
            if (pass.isNotEmpty()) {
                specBuilder.setWpa2Passphrase(pass)
            }
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .setNetworkSpecifier(specBuilder.build())
                .build()

            var completed = false
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    cm.bindProcessToNetwork(network)
                    if (!completed) {
                        completed = true
                        mainHandler.post { result.success(true) }
                    }
                }

                override fun onUnavailable() {
                    if (!completed) {
                        completed = true
                        mainHandler.post { result.success(false) }
                    }
                }
            }
            activeWifiCallback = cb
            cm.requestNetwork(request, cb)
        } catch (_: Exception) {
            result.success(false)
        }
    }

    private fun releaseWifiRequest() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            activeWifiCallback?.let { cm.unregisterNetworkCallback(it) }
        } catch (_: Exception) {}
        activeWifiCallback = null
    }

    private fun registerAudioCallback() {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val cb = object : AudioDeviceCallback() {
            override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>?) {
                notifyAudioOutputChanged()
            }

            override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>?) {
                notifyAudioOutputChanged()
            }
        }
        audioDeviceCallback = cb
        am.registerAudioDeviceCallback(cb, mainHandler)
    }

    private fun unregisterAudioCallback() {
        try {
            val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
            audioDeviceCallback?.let { am.unregisterAudioDeviceCallback(it) }
        } catch (_: Exception) {}
        audioDeviceCallback = null
    }

    private fun notifyAudioOutputChanged() {
        val info = detectCurrentAudioOutputMap()
        methodChannel?.invokeMethod("onAudioOutputChanged", info)
    }

    /**
     * Probes Android OS driver output latency when accessible and adjusts for
     * older Android pipeline overhead + BT Home Theater / Soundbar DSP delay.
     */
    private fun probeDriverLatencyMs(am: AudioManager): Int {
        return try {
            val method = AudioManager::class.java.getMethod("getOutputLatency", Int::class.javaPrimitiveType)
            val raw = (method.invoke(am, AudioManager.STREAM_MUSIC) as? Int) ?: 0
            if (raw in 10..450) raw else 0
        } catch (_: Exception) {
            0
        }
    }

    private fun detectCurrentAudioOutputMap(): Map<String, Any> {
        val am = getSystemService(Context.AUDIO_SERVICE) as AudioManager
        val outputs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        val driverMs = probeDriverLatencyMs(am)
        // Older Android devices (Android 8-11) have higher native audio pipeline latency
        val ageBiasMs = when {
            Build.VERSION.SDK_INT <= 30 -> 35
            Build.VERSION.SDK_INT <= 32 -> 15
            else -> 0
        }

        val theaterWords = listOf(
            "bar", "soundbar", "theater", "theatre", "home", "avr", "woofer",
            "sony", "lg", "samsung", "jbl", "boat", "bose", "philips", "zeb", "harman", "marshall"
        )

        for (dev in outputs) {
            if (dev.type == AudioDeviceInfo.TYPE_BLUETOOTH_A2DP) {
                val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Bluetooth Speaker"
                val lower = name.lowercase()
                val isHomeTheater = theaterWords.any { lower.contains(it) }
                // BT A2DP + Soundbar/Home Theater DSP adds ~260ms; standard BT ~190ms
                val baseEstimate = (if (isHomeTheater) 260 else 190) + ageBiasMs
                val finalMs = if (driverMs > baseEstimate) driverMs else baseEstimate
                return mapOf("name" to name, "type" to "bluetooth", "latencyMs" to finalMs)
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            for (dev in outputs) {
                if (dev.type == AudioDeviceInfo.TYPE_BLE_HEADSET || dev.type == AudioDeviceInfo.TYPE_BLE_SPEAKER) {
                    val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Wireless Wearable"
                    return mapOf("name" to name, "type" to "wearable", "latencyMs" to (85 + ageBiasMs))
                }
            }
        }
        for (dev in outputs) {
            if (dev.type == AudioDeviceInfo.TYPE_HDMI || dev.type == AudioDeviceInfo.TYPE_HDMI_ARC) {
                val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "HDMI Home Theater"
                return mapOf("name" to name, "type" to "theater", "latencyMs" to (65 + ageBiasMs))
            }
        }
        for (dev in outputs) {
            val isWired = dev.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                dev.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && dev.type == AudioDeviceInfo.TYPE_USB_HEADSET)
            if (isWired) {
                val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Wired Speaker"
                return mapOf("name" to name, "type" to "wired", "latencyMs" to (12 + ageBiasMs))
            }
        }
        val builtinMs = if (driverMs in 15..120) driverMs else (20 + ageBiasMs)
        return mapOf("name" to "Phone Speaker", "type" to "builtin", "latencyMs" to builtinMs)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_MEDIA_PROJECTION) {
            val pending = pendingProjectionResult
            pendingProjectionResult = null
            if (resultCode == Activity.RESULT_OK && data != null) {
                val svcIntent = Intent(this, AudioCaptureService::class.java).apply {
                    putExtra(AudioCaptureService.EXTRA_RESULT_CODE, resultCode)
                    putExtra(AudioCaptureService.EXTRA_RESULT_DATA, data)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    startForegroundService(svcIntent)
                } else {
                    startService(svcIntent)
                }
                pending?.success(true)
            } else {
                pending?.success(false)
            }
            return
        }

        val qrResult = IntentIntegrator.parseActivityResult(requestCode, resultCode, data)
        if (qrResult != null) {
            pendingQrResult?.success(qrResult.contents)
            pendingQrResult = null
            return
        }

        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
    }
}

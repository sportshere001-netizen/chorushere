package com.netizenherelab.chorushere

import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.location.LocationManager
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
import android.provider.Settings
import com.google.zxing.integration.android.IntentIntegrator
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address
import java.net.NetworkInterface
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
    private var isHostingHotspot = false

    private var persistentWifiCallback: ConnectivityManager.NetworkCallback? = null
    private var currentWifiNetwork: Network? = null

    // Dedicated pinned hotspot client network (never overwritten by regular Wi-Fi callbacks)
    private var specifierWifiCallback: ConnectivityManager.NetworkCallback? = null
    private var activeHotspotClientNetwork: Network? = null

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
        unregisterPersistentWifiTracker()
        stopLocalHotspotInternal()
        releaseSpecifierWifiRequest()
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
                    result.success(bindToActiveWifiNow())
                }
                "unbindWifiNetwork" -> {
                    unbindProcessNetwork()
                    result.success(true)
                }
                "releaseHotspotClientWifi" -> {
                    releaseSpecifierWifiRequest()
                    bindToActiveWifiNow()
                    result.success(true)
                }
                "startLocalHotspot" -> {
                    startLocalHotspotInternal(result)
                }
                "stopLocalHotspot" -> {
                    stopLocalHotspotInternal()
                    result.success(true)
                }
                "getHotspotApIp" -> {
                    result.success(findHotspotApIp() ?: "")
                }
                "openHotspotSettings" -> {
                    openSystemHotspotSettings()
                    result.success(true)
                }
                "openLocationSettings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS).apply {
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        })
                    } catch (_: Exception) {}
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
                    val level = call.argument<Double>("level") ?: 0.72
                    setSystemMediaVolume(level)
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        registerAudioCallback()
        registerPersistentWifiTracker()
    }

    private fun openSystemHotspotSettings() {
        try {
            val intent = Intent(Intent.ACTION_MAIN).apply {
                setClassName("com.android.settings", "com.android.settings.TetherSettings")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
        } catch (_: Exception) {
            try {
                startActivity(Intent(Settings.ACTION_WIRELESS_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                })
            } catch (_: Exception) {
                startActivity(Intent(Settings.ACTION_WIFI_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                })
            }
        }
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

    private fun findHotspotApIp(): String? {
        return try {
            val interfaces = NetworkInterface.getNetworkInterfaces()?.toList() ?: return null
            var fallbackIp: String? = null
            for (iface in interfaces) {
                if (!iface.isUp || iface.isLoopback) continue
                val name = iface.name.lowercase()
                val isApIface = name.contains("ap") || name.contains("swlan") ||
                    name.contains("softap") || name == "wlan1" || name == "wlan2"
                for (addr in iface.inetAddresses.toList()) {
                    if (addr is Inet4Address && !addr.isLoopbackAddress) {
                        val ip = addr.hostAddress ?: continue
                        if (isApIface && (ip.startsWith("192.168.") || ip.startsWith("10."))) {
                            return ip
                        }
                        if (ip.startsWith("192.168.49.") || ip.startsWith("192.168.43.") ||
                            ip.startsWith("192.168.137.")) {
                            fallbackIp = ip
                        }
                    }
                }
            }
            fallbackIp
        } catch (_: Exception) {
            null
        }
    }

    private fun registerPersistentWifiTracker() {
        unregisterPersistentWifiTracker()
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val req = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()

            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    currentWifiNetwork = network
                    // NEVER override an active hotspot host or pinned hotspot guest connection!
                    if (!isHostingHotspot && activeHotspotClientNetwork == null) {
                        try {
                            cm.bindProcessToNetwork(network)
                        } catch (_: Exception) {}
                    }
                    mainHandler.post {
                        methodChannel?.invokeMethod("onNetworkChanged", "wifi_available")
                    }
                }

                override fun onLost(network: Network) {
                    if (currentWifiNetwork == network) {
                        currentWifiNetwork = null
                        if (activeHotspotClientNetwork == null) {
                            try {
                                cm.bindProcessToNetwork(null)
                            } catch (_: Exception) {}
                        }
                    }
                    if (activeHotspotClientNetwork == null) {
                        mainHandler.post {
                            methodChannel?.invokeMethod("onNetworkChanged", "wifi_lost")
                        }
                    }
                }
            }
            persistentWifiCallback = cb
            cm.registerNetworkCallback(req, cb)
        } catch (_: Exception) {}
    }

    private fun unregisterPersistentWifiTracker() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            persistentWifiCallback?.let { cm.unregisterNetworkCallback(it) }
            cm.bindProcessToNetwork(null)
        } catch (_: Exception) {}
        persistentWifiCallback = null
        currentWifiNetwork = null
    }

    private fun unbindProcessNetwork() {
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            cm.bindProcessToNetwork(null)
        } catch (_: Exception) {}
    }

    private fun bindToActiveWifiNow(): Boolean {
        if (isHostingHotspot) {
            unbindProcessNetwork()
            return true
        }
        return try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            // Priority 1: Keep pinned hotspot client network if active
            val hotspotNet = activeHotspotClientNetwork
            if (hotspotNet != null) {
                val caps = cm.getNetworkCapabilities(hotspotNet)
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    cm.bindProcessToNetwork(hotspotNet)
                    return true
                }
                activeHotspotClientNetwork = null
            }
            // Priority 2: Active regular Wi-Fi
            val live = currentWifiNetwork
            if (live != null) {
                val caps = cm.getNetworkCapabilities(live)
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    cm.bindProcessToNetwork(live)
                    return true
                }
            }
            @Suppress("DEPRECATION")
            for (net in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(net)
                if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    currentWifiNetwork = net
                    cm.bindProcessToNetwork(net)
                    return true
                }
            }
            cm.bindProcessToNetwork(null)
            false
        } catch (_: Exception) {
            false
        }
    }

    private fun isLocationServicesEnabled(): Boolean {
        return try {
            val lm = getSystemService(Context.LOCATION_SERVICE) as LocationManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                lm.isLocationEnabled
            } else {
                @Suppress("DEPRECATION")
                Settings.Secure.getInt(contentResolver, Settings.Secure.LOCATION_MODE, 0) !=
                    Settings.Secure.LOCATION_MODE_OFF
            }
        } catch (_: Exception) {
            true
        }
    }

    @SuppressLint("MissingPermission")
    private fun startLocalHotspotInternal(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            result.success(mapOf("ok" to false, "error" to "Requires Android 8.0 or newer."))
            return
        }

        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        if (!wm.isWifiEnabled) {
            result.success(mapOf(
                "ok" to false,
                "needsWifiOn" to true,
                "error" to "Wi-Fi is OFF. Turn ON Wi-Fi first, or tap 'Open Phone Hotspot Settings' to use your phone's regular Mobile Hotspot."
            ))
            return
        }
        if (!isLocationServicesEnabled()) {
            result.success(mapOf(
                "ok" to false,
                "needsLocationService" to true,
                "error" to "Location (GPS) is OFF. Android requires Location to be switched ON before creating an in-app Local Hotspot."
            ))
            return
        }

        stopLocalHotspotInternal()
        releaseSpecifierWifiRequest()
        isHostingHotspot = true
        unbindProcessNetwork()

        try {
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
                    // Give the AP interface a brief moment to assign its IP before returning
                    mainHandler.postDelayed({
                        val apIp = findHotspotApIp() ?: ""
                        result.success(mapOf(
                            "ok" to true,
                            "ssid" to ssid,
                            "pass" to pass,
                            "apIp" to apIp
                        ))
                    }, 900)
                }

                override fun onStopped() {
                    isHostingHotspot = false
                    hotspotReservation = null
                }

                override fun onFailed(reason: Int) {
                    isHostingHotspot = false
                    val msg = when (reason) {
                        ERROR_INCOMPATIBLE_MODE ->
                            "Your phone's regular Mobile Hotspot is already ON! Just tap 'Start Room on Current Wi-Fi' instead."
                        ERROR_NO_CHANNEL ->
                            "Wi-Fi chip is busy. Toggle Wi-Fi off/on or tap 'Open Phone Hotspot Settings'."
                        ERROR_TETHERING_DISALLOWED ->
                            "This Android device blocks in-app hotspots. Tap 'Open Phone Hotspot Settings' to turn on Mobile Hotspot manually."
                        else ->
                            "Phone OS declined in-app hotspot (code $reason). Tap 'Open Phone Hotspot Settings', turn on Mobile Hotspot, then tap 'Start Room on Current Wi-Fi'."
                    }
                    mainHandler.post {
                        result.success(mapOf("ok" to false, "error" to msg))
                    }
                }
            }, mainHandler)
        } catch (e: SecurityException) {
            isHostingHotspot = false
            result.success(mapOf(
                "ok" to false,
                "error" to "Missing Location or Nearby Wi-Fi permission. Allow both permissions in App Settings, or tap 'Open Phone Hotspot Settings'."
            ))
        } catch (e: Exception) {
            isHostingHotspot = false
            result.success(mapOf(
                "ok" to false,
                "error" to "Could not start in-app hotspot (${e.message}). Tap 'Open Phone Hotspot Settings' instead."
            ))
        }
    }

    private fun stopLocalHotspotInternal() {
        isHostingHotspot = false
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                hotspotReservation?.close()
            }
        } catch (_: Exception) {}
        hotspotReservation = null
    }

    private fun connectToWifiInternal(ssid: String, pass: String, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q || ssid.isEmpty()) {
            result.success(mapOf(
                "ok" to false,
                "error" to "Auto Wi-Fi join requires Android 10+. Connect to '$ssid' in Wi-Fi settings manually."
            ))
            return
        }
        releaseSpecifierWifiRequest()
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
            val timeoutRunnable = Runnable {
                if (!completed) {
                    completed = true
                    releaseSpecifierWifiRequest()
                    result.success(mapOf(
                        "ok" to false,
                        "error" to "Wi-Fi connection timed out (25s). Tap 'Connect' on the Android Wi-Fi popup or join '$ssid' manually."
                    ))
                }
            }
            mainHandler.postDelayed(timeoutRunnable, 25000)

            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    activeHotspotClientNetwork = network
                    try {
                        cm.bindProcessToNetwork(network)
                    } catch (_: Exception) {}
                    if (!completed) {
                        completed = true
                        mainHandler.removeCallbacks(timeoutRunnable)
                        mainHandler.post {
                            result.success(mapOf("ok" to true))
                        }
                    }
                }

                override fun onLost(network: Network) {
                    if (activeHotspotClientNetwork == network) {
                        activeHotspotClientNetwork = null
                        try {
                            cm.bindProcessToNetwork(null)
                        } catch (_: Exception) {}
                        mainHandler.post {
                            methodChannel?.invokeMethod("onNetworkChanged", "wifi_lost")
                        }
                    }
                }

                override fun onUnavailable() {
                    if (!completed) {
                        completed = true
                        mainHandler.removeCallbacks(timeoutRunnable)
                        releaseSpecifierWifiRequest()
                        mainHandler.post {
                            result.success(mapOf(
                                "ok" to false,
                                "error" to "Could not join Hotspot '$ssid'. Ensure the Host Hotspot is active and tap 'Connect' on the system popup."
                            ))
                        }
                    }
                }
            }
            specifierWifiCallback = cb
            cm.requestNetwork(request, cb)
        } catch (e: SecurityException) {
            result.success(mapOf(
                "ok" to false,
                "error" to "Missing CHANGE_NETWORK_STATE / Wi-Fi permission ($e). Connect to '$ssid' in Wi-Fi settings manually."
            ))
        } catch (e: Exception) {
            result.success(mapOf(
                "ok" to false,
                "error" to "Wi-Fi join failed (${e.message}). Connect to '$ssid' in Wi-Fi settings manually."
            ))
        }
    }

    private fun releaseSpecifierWifiRequest() {
        activeHotspotClientNetwork = null
        try {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            specifierWifiCallback?.let { cm.unregisterNetworkCallback(it) }
        } catch (_: Exception) {}
        specifierWifiCallback = null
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
        val ageBiasMs = when {
            Build.VERSION.SDK_INT <= 30 -> 30
            Build.VERSION.SDK_INT <= 32 -> 12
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
                val baseEstimate = (if (isHomeTheater) 250 else 185) + ageBiasMs
                val finalMs = if (driverMs > baseEstimate) driverMs else baseEstimate
                return mapOf("name" to name, "type" to "bluetooth", "latencyMs" to finalMs)
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            for (dev in outputs) {
                if (dev.type == AudioDeviceInfo.TYPE_BLE_HEADSET || dev.type == AudioDeviceInfo.TYPE_BLE_SPEAKER) {
                    val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "Wireless Wearable"
                    return mapOf("name" to name, "type" to "wearable", "latencyMs" to (80 + ageBiasMs))
                }
            }
        }
        for (dev in outputs) {
            if (dev.type == AudioDeviceInfo.TYPE_HDMI || dev.type == AudioDeviceInfo.TYPE_HDMI_ARC) {
                val name = dev.productName?.toString()?.takeIf { it.isNotBlank() } ?: "HDMI Home Theater"
                return mapOf("name" to name, "type" to "theater", "latencyMs" to (60 + ageBiasMs))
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
        val builtinMs = if (driverMs in 15..100) driverMs else (20 + ageBiasMs)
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

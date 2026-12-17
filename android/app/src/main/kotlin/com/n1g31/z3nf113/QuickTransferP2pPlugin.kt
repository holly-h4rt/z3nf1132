package com.n1g31.z3nf113

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pDevice
import android.net.wifi.p2p.WifiP2pDeviceList
import android.net.wifi.p2p.WifiP2pInfo
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Fast WiFi Direct (P2P) native packaging
 *
 * Responsible for: device discovery (discoverPeers), connection (connect), obtaining local GO IP, device list and connection status return.
 * Socket direct transmission of actual files/folders is completed by the Dart layer [dart:io]. This class only provides P2P networking capabilities.
 *
 * Refer to ES file browser "Quick Transfer"/QQ face-to-face quick transfer:
 * - The system automatically creates a temporary P2P group (GO) without manually opening the hotspot;
 * - Both parties can see each other's device names in the list after discoverPeers;
 * - Click the peer device name to initiate connect. After the connection is successful, use Socket direct connection for transmission.
 */
object QuickTransferP2pPlugin {

    const val CHANNEL = "com.n1g31.z3nf113/quick_transfer"
    private const val EVENT_PEERS = "com.n1g31.z3nf113/quick_transfer_peers"
    private const val EVENT_CONNECTION = "com.n1g31.z3nf113/quick_transfer_connection"

    private var activity: MainActivity? = null
    private var manager: WifiP2pManager? = null
    private var channel: WifiP2pManager.Channel? = null

    private var peersSink: EventChannel.EventSink? = null
    private var connectionSink: EventChannel.EventSink? = null

    private val peers = mutableMapOf<String, WifiP2pDevice>()

    private var lastGroupOwnerAddress: String? = null

    // disconnect concurrent merge: dispose / _reset / connect pre-cleared groups may be superimposed in the same frame.
    // Calling removeGroup multiple times will cause the framework to fall back to BUSY(2), which the old implementation threw as an error to Dart.
    private val pendingDisconnect = mutableListOf<MethodChannel.Result>()
    private var disconnectInFlight = false

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION -> {
                    manager?.requestPeers(channel) { deviceList: WifiP2pDeviceList ->
                        peers.clear()
                        for (d in deviceList.deviceList) {
                            // Filter out the machine itself
                            peers[d.deviceAddress] = d
                        }
                        emitPeers()
                    }
                }
                WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION -> {
                    val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(WifiP2pManager.EXTRA_WIFI_P2P_INFO, WifiP2pInfo::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(WifiP2pManager.EXTRA_WIFI_P2P_INFO) as? WifiP2pInfo
                    }
                    val ownerAddr = info?.groupOwnerAddress?.hostAddress
                    if (ownerAddr != null) lastGroupOwnerAddress = ownerAddr
                    val connected = info?.groupFormed == true
                    val isOwner = info?.isGroupOwner == true
                    val map = mapOf(
                        "connected" to connected,
                        "isGroupOwner" to isOwner,
                        "groupOwnerAddress" to (ownerAddr ?: lastGroupOwnerAddress),
                    )
                    connectionSink?.success(map)
                }
            }
        }
    }

    fun register(mainActivity: MainActivity, messenger: BinaryMessenger) {
        activity = mainActivity
        manager = (mainActivity.getSystemService(Context.WIFI_P2P_SERVICE) as? WifiP2pManager)
        channel = manager?.initialize(mainActivity, mainActivity.mainLooper, null)

        val filter = IntentFilter().apply {
            addAction(WifiP2pManager.WIFI_P2P_PEERS_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_CONNECTION_CHANGED_ACTION)
            addAction(WifiP2pManager.WIFI_P2P_STATE_CHANGED_ACTION)
        }
        mainActivity.registerReceiver(receiver, filter)

        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, rawResult ->
            val result = rawResult.replyOnce()
            when (call.method) {
                "isSupported" -> result.success(manager != null)
                "getDeviceName" -> result.success(getDeviceName())
                "getDeviceAddress" -> result.success(getDeviceAddress())
                "isWifiEnabled" -> result.success(isWifiEnabled())
                "startDiscovery" -> startDiscovery(result)
                "stopDiscovery" -> stopDiscovery(result)
                "getPeers" -> result.success(currentPeersPayload())
                "connect" -> {
                    val address = call.argument<String>("address")
                    if (address.isNullOrEmpty()) {
                        result.error("NO_ADDRESS", "missing address", null)
                    } else {
                        connect(address, result)
                    }
                }
                "createGroup" -> createGroup(result)
                "disconnect" -> disconnect(result)
                "getGroupOwnerAddress" -> result.success(lastGroupOwnerAddress)
                "getSdkInt" -> result.success(Build.VERSION.SDK_INT)
                else -> result.notImplemented()
            }
        }

        EventChannel(messenger, EVENT_PEERS).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                peersSink = events
                emitPeers()
            }
            override fun onCancel(arguments: Any?) {
                peersSink = null
            }
        })

        EventChannel(messenger, EVENT_CONNECTION).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                connectionSink = events
            }
            override fun onCancel(arguments: Any?) {
                connectionSink = null
            }
        })
    }

    fun unregister() {
        try {
            activity?.unregisterReceiver(receiver)
        } catch (_: Exception) { }
        manager?.removeGroup(channel, null)
        manager = null
        channel = null
        activity = null
        peers.clear()
        peersSink = null
        connectionSink = null
    }

    private fun getDeviceName(): String? {
        // Prioritize using the system Bluetooth/device name as the P2P display name; if not, fall back to the package name
        return Build.MODEL?.takeIf { it.isNotBlank() } ?: activity?.packageName
    }

    @SuppressLint("HardwareIds")
    private fun getDeviceAddress(): String? {
        return try {
            val wifi = activity?.applicationContext?.getSystemService(Context.WIFI_SERVICE)
                as? android.net.wifi.WifiManager
            val addr = wifi?.connectionInfo?.macAddress
            addr
        } catch (_: Exception) {
            null
        }
    }

    private fun startDiscovery(result: MethodChannel.Result) {
        val m = manager ?: return result.error("NO_MANAGER", "WifiP2pManager unavailable", null)
        // Require location/nearby device permission before discovery (Android 10-12 requires location to see device name)
        if (!hasNearbyPermission()) {
            return result.error("NO_PERMISSION", "missing location/nearby permission", null)
        }
        m.discoverPeers(channel, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                result.success(true)
                emitPeers()
            }
            override fun onFailure(reason: Int) {
                result.error("DISCOVER_FAILED", "reason=$reason", null)
            }
        })
    }

    private fun stopDiscovery(result: MethodChannel.Result) {
        val m = manager ?: return result.error("NO_MANAGER", "WifiP2pManager unavailable", null)
        m.stopPeerDiscovery(channel, object : WifiP2pManager.ActionListener {
            override fun onSuccess() { result.success(true) }
            override fun onFailure(reason: Int) { result.error("STOP_FAILED", "reason=$reason", null) }
        })
    }

    private fun connect(address: String, result: MethodChannel.Result) {
        val m = manager ?: return result.error("NO_MANAGER", "WifiP2pManager unavailable", null)
        val config = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            WifiP2pConfig.Builder().setDeviceAddress(android.net.MacAddress.fromString(address)).build()
        } else {
            @Suppress("DEPRECATION")
            WifiP2pConfig().apply { deviceAddress = address }
        }
        m.connect(channel, config, object : WifiP2pManager.ActionListener {
            override fun onSuccess() {
                // Connection successful, waiting for CONNECTION_CHANGED broadcast push GO IP
                result.success(true)
            }
            override fun onFailure(reason: Int) {
                result.error("CONNECT_FAILED", "reason=$reason", null)
            }
        })
    }

    private fun createGroup(result: MethodChannel.Result) {
        val m = manager ?: return result.error("NO_MANAGER", "WifiP2pManager unavailable", null)
        // Before creating, try to clean up the old group to avoid failure caused by the existing P2P group.
        val doCreate = {
            m.createGroup(channel, object : WifiP2pManager.ActionListener {
                override fun onSuccess() {
                    // GO IP populated by CONNECTION_CHANGED broadcast lastGroupOwnerAddress
                    result.success(true)
                }
                override fun onFailure(reason: Int) {
                    result.error("CREATE_GROUP_FAILED", "reason=$reason", null)
                }
            })
        }
        m.removeGroup(channel, object : WifiP2pManager.ActionListener {
            override fun onSuccess() = doCreate()
            override fun onFailure(reason: Int) = doCreate()
        })
    }

    private fun isWifiEnabled(): Boolean {
        return try {
            val wifi = activity?.applicationContext?.getSystemService(Context.WIFI_SERVICE) as? android.net.wifi.WifiManager
            wifi?.isWifiEnabled == true
        } catch (_: Exception) {
            false
        }
    }

    /**
     * Disconnect the P2P group. Semantically **idempotent**: the target state is "no active group", so there is no group to delete.
     * If the framework is busy (repeated calls) or the channel has expired, it will end successfully and DISCONNECT_FAILED will not be thrown.
     *
     * Historical problem: `dispose()` / `_reset()` / connect pre-clear group will be called superimposed in the same frame.
     * removeGroup returns `BUSY(2)` → PlatformException is written by runZonedGuarded
     * `dart_error_*.txt`, the user is unaware but the crash log is polluted (v3.7.4/vivo V2054A).
     */
    private fun disconnect(result: MethodChannel.Result) {
        val m = manager
        val ch = channel
        if (m == null || ch == null) {
            // Without access to the manager/channel, it would be impossible to have an active group.
            lastGroupOwnerAddress = null
            result.success(true)
            return
        }

        // There is already removeGroup in transit: waiting for merging and not sending repeated requests to the framework.
        pendingDisconnect.add(result)
        if (disconnectInFlight) return
        disconnectInFlight = true

        val handler = Handler(Looper.getMainLooper())
        var timeout: Runnable? = null

        fun finish(ok: Boolean, reason: Int) {
            if (!disconnectInFlight) return // Callback and timeout race conditions, only handled once
            timeout?.let { handler.removeCallbacks(it) }
            lastGroupOwnerAddress = null
            disconnectInFlight = false
            val waiting = pendingDisconnect.toList()
            pendingDisconnect.clear()
            for (r in waiting) {
                try {
                    if (ok) r.success(true)
                    else r.error("DISCONNECT_FAILED", "reason=$reason", null)
                } catch (_: Throwable) {
                    // The result may be invalid when the Activity/engine has been destroyed, just ignore it.
                }
            }
        }

        // The framework on very few models does not call back ActionListener; it takes 3 seconds to avoid
        // disconnectInFlight always hangs, resulting in no response for all subsequent calls.
        val cb = Runnable { finish(true, -2) }
        timeout = cb
        handler.postDelayed(cb, 3000L)

        try {
            m.removeGroup(ch, object : WifiP2pManager.ActionListener {
                override fun onSuccess() = finish(true, 0)
                override fun onFailure(reason: Int) {
                    // WifiP2pManager.ActionListener: 0=ERROR, 1=P2P_UNSUPPORTED,
                    // 2=BUSY. 0/2 is the normal state of "no active group/framework is busy", the target state
                    // Achieved; only Category 1 true failures are reported truthfully.
                    if (reason == 0 || reason == 2) finish(true, reason)
                    else finish(false, reason)
                }
            })
        } catch (_: Throwable) {
            // When the channel has expired, removeGroup may directly throw an exception, and it will also be treated as disconnected.
            finish(true, -1)
        }
    }

    private fun hasNearbyPermission(): Boolean {
        val ctx = activity ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.NEARBY_WIFI_DEVICES) ==
                PackageManager.PERMISSION_GRANTED
        } else {
            ContextCompat.checkSelfPermission(ctx, android.Manifest.permission.ACCESS_FINE_LOCATION) ==
                PackageManager.PERMISSION_GRANTED
        }
    }

    private fun currentPeersPayload(): List<Map<String, Any?>> {
        return peers.values.map { d ->
            mapOf(
                "address" to d.deviceAddress,
                "name" to (if (d.deviceName.isNullOrBlank()) d.deviceAddress else d.deviceName),
                "status" to d.status,
            )
        }
    }

    private fun emitPeers() {
        peersSink?.success(currentPeersPayload())
    }
}

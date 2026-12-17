package com.n1g31.z3nf113

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Proxy
import java.net.Socket
import java.net.URL
import java.util.concurrent.Executors

object NativeTransferHelper {
    private const val CHANNEL = "com.n1g31.z3nf113/native_transfer"
    private val executor = Executors.newCachedThreadPool()

    /// MethodChannel.Result must be invoked on the **platform main thread**
    /// (official constraint; behaviour on a background thread is undefined).
    /// The probe runs on a worker thread; the result is posted back to the
    /// main thread via mainHandler before replying.
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    fun register(context: Context, flutterEngine: FlutterEngine) {
        val appContext = context.applicationContext
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "pingHttpUrl" -> {
                    val urlStr = call.argument<String>("url") ?: ""
                    val proxyHost = call.argument<String>("proxyHost")
                    val proxyPort = call.argument<Int>("proxyPort") ?: 1080
                    val timeoutMs = call.argument<Int>("timeoutMs") ?: 1600
                    executor.execute {
                        val ok = pingUrl(urlStr, proxyHost, proxyPort, timeoutMs)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "isVpnActive" -> {
                    result.success(checkVpnActive(appContext))
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun checkVpnActive(context: Context): Boolean {
        return try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                for (net in cm.allNetworks) {
                    val caps = cm.getNetworkCapabilities(net)
                    if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                        return true
                    }
                }
            }
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return false
            for (iface in ifaces) {
                if (!iface.isUp || iface.isLoopback) continue
                val name = iface.name.lowercase()
                if (name.startsWith("tun") || name.startsWith("ppp") || name.startsWith("wg")) {
                    return true
                }
            }
            false
        } catch (_: Exception) {
            false
        }
    }

    /// Route reachability probe: a successful TCP connect is treated as reachable.
    ///
    /// No protocol-level "write OPTIONS then wait for read" verification —
    /// servers such as SMB (445) are "wait for the client to speak first";
    /// a write followed by a read would hang until soTimeout, causing LAN
    /// probes on dual-route SMB to always false-negative and permanently
    /// fall back to the secondary path.
    /// A completed TCP three-way handshake already proves "host is up +
    /// port is open", which is sufficient for route selection.
    private fun pingUrl(urlStr: String, proxyHost: String?, proxyPort: Int, timeoutMs: Int): Boolean {
        if (urlStr.isEmpty()) return false
        var socket: Socket? = null
        return try {
            val url = URL(urlStr)
            val host = url.host
            val port = if (url.port != -1) url.port else if (url.protocol == "https") 443 else 80
            val proxy = if (!proxyHost.isNullOrEmpty()) {
                Proxy(Proxy.Type.SOCKS, InetSocketAddress(proxyHost, proxyPort))
            } else {
                Proxy.NO_PROXY
            }
            socket = Socket(proxy)
            socket.connect(InetSocketAddress(host, port), timeoutMs)
            true
        } catch (_: Exception) {
            false
        } finally {
            try { socket?.close() } catch (_: Exception) {}
        }
    }
}

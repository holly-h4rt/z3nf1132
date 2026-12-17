package com.n1g31.z3nf113

import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import javax.net.SocketFactory

/**
 * Custom SOCKS5 [SocketFactory] that lets the native SMB client (smbj) exit
 * through a SOCKS5 proxy so it can reach SMB servers that are only reachable
 * inside a virtual network via the proxy.
 *
 * Why not the built-in [java.net.Proxy] + `Socket(proxy)`: the JDK SOCKS
 * client only negotiates the "no authentication (0x00)" method; proxies that
 * require username/password (RFC 1929, 0x02) fail immediately. This class
 * implements the handshake itself (same logic as the Dart-side
 * [com.n1g31.z3nf113.Socks5Socket]), supporting both no-auth and
 * username/password modes, and lets the proxy resolve the target hostname
 * (needed when internal hosts are only resolvable on the proxy side).
 *
 * Only [createSocket(host, port)] is used by smbj for real connections; the
 * other overloads simply delegate to it.
 */
class Socks5SocketFactory(
    private val proxyHost: String,
    private val proxyPort: Int,
    private val proxyUser: String? = null,
    private val proxyPass: String? = null,
    private val connectTimeoutMs: Int = 15000,
) : SocketFactory() {

    override fun createSocket(): Socket {
        // smbj never uses the no-arg overload for a real connection (it goes
        // through createSocket(host, port)); returning a plain socket as a
        // placeholder is fine.
        return Socket()
    }

    override fun createSocket(host: String?, port: Int): Socket {
        val proxy = Socket()
        try {
            proxy.connect(InetSocketAddress(proxyHost, proxyPort), connectTimeoutMs)
            doHandshake(proxy, host, port)
            return proxy
        } catch (e: Throwable) {
            try { proxy.close() } catch (_: Throwable) {}
            throw IOException("SOCKS5 proxy connect failed: ${e.message}", e)
        }
    }

    override fun createSocket(host: String?, port: Int, localHost: InetAddress?, localPort: Int): Socket =
        createSocket(host, port)

    override fun createSocket(address: InetAddress?, port: Int): Socket =
        createSocket(address?.hostAddress, port)

    override fun createSocket(address: InetAddress?, port: Int, localAddress: InetAddress?, localPort: Int): Socket =
        createSocket(address?.hostAddress, port)

    /** Complete the SOCKS5 handshake on an already-connected [proxy] socket so
     *  it becomes a transparent tunnel to (targetHost, targetPort). */
    private fun doHandshake(proxy: Socket, targetHost: String?, targetPort: Int) {
        val out: OutputStream = proxy.getOutputStream()
        val `in`: InputStream = proxy.getInputStream()
        val useAuth = !proxyUser.isNullOrEmpty()

        // 1) Greeting: VER + method count + method list
        val methods = if (useAuth) byteArrayOf(0x00, 0x02) else byteArrayOf(0x00)
        out.write(byteArrayOf(0x05, methods.size.toByte()))
        out.write(methods)
        out.flush()

        val greet = readExact(`in`, 2)
        if (greet[0] != 0x05.toByte()) throw IOException("SOCKS5 proxy returned unsupported version")
        val selected = greet[1].toInt() and 0xFF
        if (useAuth && selected == 0x02) {
            // 2) Username/password authentication (RFC 1929)
            val u = proxyUser!!.toByteArray(Charsets.UTF_8)
            val p = (proxyPass ?: "").toByteArray(Charsets.UTF_8)
            if (u.size > 255 || p.size > 255) throw IOException("SOCKS5 proxy auth too long")
            out.write(0x01)
            out.write(u.size); out.write(u)
            out.write(p.size); out.write(p)
            out.flush()
            val auth = readExact(`in`, 2)
            if (auth[0] != 0x01.toByte() || auth[1] != 0x00.toByte()) {
                throw IOException("SOCKS5 proxy authentication failed")
            }
        } else if (selected != 0x00) {
            throw IOException("SOCKS5 proxy requires unsupported method 0x${selected.toString(16)}")
        }

        // 3) CONNECT request (domain form; proxy resolves the name)
        val h = (targetHost ?: "").toByteArray(Charsets.UTF_8)
        if (h.size > 255) throw IOException("SOCKS5 target host too long")
        out.write(0x05); out.write(0x01); out.write(0x00); out.write(0x03)
        out.write(h.size); out.write(h)
        out.write((targetPort shr 8) and 0xFF); out.write(targetPort and 0xFF)
        out.flush()

        // 4) Read reply (VER REP RSV ATYP)
        val rep = readExact(`in`, 4)
        if (rep[0] != 0x05.toByte()) throw IOException("SOCKS5 proxy returned malformed reply")
        if (rep[1].toInt() and 0xFF != 0x00) {
            throw IOException("SOCKS5 proxy CONNECT failed (code 0x${(rep[1].toInt() and 0xFF).toString(16)})")
        }

        // 5) Discard bound address + port
        val atyp = rep[3].toInt() and 0xFF
        val addrLen = when (atyp) {
            0x01 -> 4
            0x04 -> 16
            0x03 -> { val lenByte = readExact(`in`, 1); lenByte[0].toInt() and 0xFF }
            else -> throw IOException("SOCKS5 proxy returned unsupported ATYP 0x${atyp.toString(16)}")
        }
        readExact(`in`, addrLen + 2)
    }

    /** Read exactly [n] bytes from [in], bounded by [connectTimeoutMs]. */
    private fun readExact(`in`: InputStream, n: Int): ByteArray {
        val buf = ByteArray(n)
        var off = 0
        val deadline = System.currentTimeMillis() + connectTimeoutMs
        while (off < n) {
            val r = `in`.read(buf, off, n - off)
            if (r < 0) throw IOException("SOCKS5 handshake read EOF")
            off += r
            if (System.currentTimeMillis() > deadline) throw IOException("SOCKS5 handshake timeout")
        }
        return buf
    }
}

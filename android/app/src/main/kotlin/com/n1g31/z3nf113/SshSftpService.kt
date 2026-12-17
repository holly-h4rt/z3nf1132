package com.n1g31.z3nf113

import android.util.Log
import com.jcraft.jsch.ChannelSftp
import com.jcraft.jsch.JSch
import com.jcraft.jsch.JSchException
import com.jcraft.jsch.ProxySOCKS5
import com.jcraft.jsch.Session
import com.jcraft.jsch.SftpATTRS
import com.jcraft.jsch.SftpProgressMonitor
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.util.Properties
import java.util.UUID
import java.util.Vector
import java.util.concurrent.ConcurrentHashMap

/**
 * Native SSH/SFTP transport service (pure Dart encryption and decryption that replaces dartssh2).
 *
 * Why it can speed up: dartssh2 uses pointycastle to implement pure Dart AES, and all SSH encryption and decryption are squeezed in
 * When Dart runs serially on a single-threaded event loop, it reaches about 2MB/s under a local area network, which reaches the ceiling of single-core computing power. This service uses
 * JSch (com.jcraft:jsch), its encryption and decryption follow Android's javax.crypto (JCE), on Android
 * Falling to the **Hardware AES directive (ARMv8 Cryptography Extensions)** via the AndroidOpenSSL provider,
 * Really run full Gigabit/10G links (level 50–100MB/s).
 *
 * Threading model: The methods of this class are only called on the executor thread of MainActivity (consistent with SmbService).
 * Therefore, the UI thread is never touched in the method body; long-time transmission is blocked on the calling thread, and the result is processed by MainActivity
 * runOnUiThread return. All states are saved in a concurrent container, supporting multi-session concurrency such as "main connection + independent seek connection".
 */
class SshSftpService {

    companion object {
        val instance = SshSftpService()

        private const val TAG = "SshSftpService"

        /**
         * Host key algorithm: modern algorithms are preferred, **ssh-rsa covers all**.
         *
         * Must be explicitly listed after migrating to mwiede/jsch: this branch is disabled by default for security reasons
         * ssh-rsa(SHA-1), while a large number of old NAS/old servers only provide ssh-rsa without explicitly releasing it.
         * This will cause these devices to be unable to connect after the upgrade (functional regression). The new server will negotiate
         * rsa-sha2-* and ed25519, the old server can still fall to ssh-rsa, both ends are connected.
         */
        private const val HOST_KEY_ALGOS =
            "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521," +
                "rsa-sha2-512,rsa-sha2-256,ssh-rsa,ssh-dss"

        /** Public key authentication algorithm: Same as [HOST_KEY_ALGOS], retain ssh-rsa. */
        private const val PUB_KEY_ALGOS =
            "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521," +
                "rsa-sha2-512,rsa-sha2-256,ssh-rsa,ssh-dss"

        /**
         * SFTP Number of requests in transit (pipelining).
         *
         * JSch defaults to 16. SFTP is a "request-reply" protocol: the fewer requests in transit, the longer each batch of data has to wait
         * A complete RTT, the throughput on the high-latency link ≈ bytes in transit / RTT, is stuck (exactly
         * Typical form of "Upload only 2MB/s"). Increasing the number of requests in transit allows multiple packets to be on the link at the same time,
         * Exhaust bandwidth and delay product. Taking 128 as the empirical value is beneficial to both local area network and large file transfer;
         * When the server does not accept it, setBulkRequests will throw an exception and has been try/catch downgraded to the default value.
         */
        private const val BULK_REQUESTS = 128
    }

    private data class SessionHolder(
        val session: Session,
        var sftp: ChannelSftp?,
    )

    /** sessionId -> session holder (a SSH connection + reused sftp sub-channel) */
    private val sessions = ConcurrentHashMap<String, SessionHolder>()

    /** Transfer progress (bytes/total size), currently active transfer distinguished by sessionId */
    private val progressBytes = ConcurrentHashMap<String, Long>()
    private val progressTotal = ConcurrentHashMap<String, Long>()

    /** Cancel the sentinel: After setting true, the ongoing transmission is immediately terminated through the monitor. */
    private val cancelFlags = ConcurrentHashMap<String, Boolean>()

    /** Application private directory (injected by MainActivity when registering the channel), TOFU known_hosts repository */
    @Volatile
    var appFilesDir: File? = null

    // ── Connection management ──────────────────────────────────────────────────────

    /** Establish SSH connection and return sessionId.
     * - Pass [sshKeyPath] (non-empty) private key authentication (JSch addIdentity, hardware accelerated encryption and decryption);
     * - Otherwise, use password authentication. */
    fun connect(
        host: String,
        port: Int,
        username: String,
        password: String,
        sshKeyPath: String? = null,
        sshKeyPassword: String? = null,
        proxyHost: String? = null,
        proxyPort: Int? = null,
        proxyUsername: String? = null,
        proxyPassword: String? = null,
    ): String {
        val jsch = JSch()
        val useKey = !sshKeyPath.isNullOrEmpty()
        if (useKey) {
            try {
                // The single-parameter overload is called when passphrase is empty (JSch's String overload does not accept null)
                if (sshKeyPassword.isNullOrEmpty()) {
                    jsch.addIdentity(sshKeyPath)
                } else {
                    jsch.addIdentity(sshKeyPath, sshKeyPassword)
                }
            } catch (e: Throwable) {
                throw JSchException("Failed to load SSH private key: ${e.message}", e)
            }
        }
        val session = jsch.getSession(username, host, if (port > 0) port else 22)
        if (!useKey) {
            session.setPassword(password)
        }
        // Per-connection SOCKS5 proxy (access SFTP server in the virtual intranet).
        // ProxySOCKS5 allows JSch to first connect TCP to the proxy, and then the proxy builds a tunnel to the target.
        // Exit host name resolution is completed by the proxy (adapted to the scenario where "internal network hosts can only be resolved on the proxy side").
        // It is only enabled when the proxy host is not empty and the port is valid; in other scenarios, direct connection is used (consistent with the old behavior).
        if (!proxyHost.isNullOrEmpty() && proxyPort != null && proxyPort > 0) {
            val proxy = ProxySOCKS5(proxyHost, proxyPort)
            if (!proxyUsername.isNullOrEmpty()) {
                proxy.setUserPasswd(proxyUsername, proxyPassword ?: "")
            }
            session.setProxy(proxy)
        }
        val config = Properties().apply {
            // TOFU Host key verification (2026-10-02): Fingerprints are recorded and trusted for the first connection, and thereafter
            // Reject if not matched (MITM guard). known_hosts is stored in the application private directory;
            // Fallback to the old no-check behavior when filesDir is not injected (theoretically impossible),
            // Avoid locking out all old users.
            if (appFilesDir != null) {
                jsch.hostKeyRepository = TofuHostKeyRepository(File(appFilesDir, "sftp_known_hosts"))
                put("StrictHostKeyChecking", "yes")
            } else {
                put("StrictHostKeyChecking", "no")
            }
            // Enable keepalive to prevent long transmissions from being interrupted by intermediate devices
            put("ServerAliveInterval", "30")
            put("ServerAliveCountMax", "3")
            // Algorithm compatibility: modern algorithms are given priority + ssh-rsa backs up to ensure that both old and new servers can successfully negotiate.
            // See the HOST_KEY_ALGOS / PUB_KEY_ALGOS comments for details.
            put("server_host_key", HOST_KEY_ALGOS)
            put("client_pubkey", PUB_KEY_ALGOS)
            // Some versions read the client public key algorithm according to the OpenSSH style key name and set it together (no side effects)
            put("PubkeyAcceptedAlgorithms", PUB_KEY_ALGOS)
        }
        session.setConfig(config)
        try {
            session.connect(15000)
        } catch (e: Throwable) {
            // Clearly document the reasons for failure. Failure of the native channel will cause the Dart side to [silently] fall back to dartssh2
            // (Pure Dart encryption, about 2MB/s ceiling), this line of logs is the key basis for locating this problem:
            // Common reasons are Algorithm negotiation fail / Auth fail / invalid privatekey.
            Log.e(
                TAG,
                "SSH native connect failed: host=$host:$port user=$username " +
                    "keyAuth=$useKey reason=${e.javaClass.simpleName}: ${e.message}"
            )
            throw e
        }
        val id = UUID.randomUUID().toString()
        sessions[id] = SessionHolder(session, null)
        return id
    }

    /** Get (or lazily open) the sftp subchannel for the specified session. */
    private fun sftp(id: String): ChannelSftp {
        val holder = sessions[id] ?: throw JSchException("SFTP session not found: $id")
        var ch = holder.sftp
        if (ch == null || !ch.isConnected) {
            ch = holder.session.openChannel("sftp") as ChannelSftp
            // Increase the number of in-transit requests to reduce round-trip waits on high RTT links (see BULK_REQUESTS description for details).
            // Different implementations/versions have inconsistent requirements for "setting before or after connect", so try both;
            // If both fail, it will be downgraded to the default 16, which only loses throughput and does not affect connectivity.
            var bulkApplied = false
            try {
                ch.setBulkRequests(BULK_REQUESTS)
                bulkApplied = true
            } catch (_: Throwable) {
                // Some implementations require connecting first, then try again after connecting.
            }
            ch.connect(15000)
            if (!bulkApplied) {
                try {
                    ch.setBulkRequests(BULK_REQUESTS)
                } catch (t: Throwable) {
                    Log.w(TAG, "setBulkRequests($BULK_REQUESTS) unsupported, fallback to default: ${t.message}")
                }
            }
            holder.sftp = ch
        }
        return ch
    }

    fun disconnect(id: String) {
        val holder = sessions.remove(id) ?: return
        try { holder.sftp?.disconnect() } catch (_: Throwable) {}
        try { holder.session.disconnect() } catch (_: Throwable) {}
        progressBytes.remove(id)
        progressTotal.remove(id)
        cancelFlags.remove(id)
    }

    /**
     * Whether the session is still available (for Dart side `SftpRemoteClient.checkAlive` to call).
     *
     * JSch has been configured ServerAlive/ServerAliveCountMax (see [connect]), by the server or system
     * After pinching off, `Session.isConnected()` will turn false - this is where it is exposed.
     * Reason why it is needed: The Dart side only holds its own "connected" mark. After the application is switched to the background, the socket is
     * When the system recycles, the mark is still true (fake connection), and the user's next operation will inevitably fail and can only exit.
     * Connection reentry (shown as "must log in again").
     */
    fun isAlive(id: String): Boolean {
        val holder = sessions[id] ?: return false
        return try {
            holder.session.isConnected
        } catch (_: Throwable) {
            false
        }
    }

    // ── Directory/file operations ──────────────────────────────────────────────────

    /** Column directory, returns a RemoteFileItem style Map list (corresponding to the RemoteFileItem field on the Dart side). */
    fun listDirectory(id: String, path: String, forceRefresh: Boolean): List<Map<String, Any?>> {
        val ch = sftp(id)
        val target = if (path.isEmpty()) "/" else path
        val entries = try {
            ch.ls(target) as Vector<ChannelSftp.LsEntry>
        } catch (e: Throwable) {
            if (target == "/") ch.ls(".") as Vector<ChannelSftp.LsEntry> else throw e
        }
        val result = mutableListOf<Map<String, Any?>>()
        for (entry in entries) {
            val name = entry.filename
            if (name == "." || name == "..") continue
            val attrs: SftpATTRS = entry.attrs
            val fullPath = if (path == "/" || path.isEmpty()) {
                "/$name"
            } else {
                val base = if (path.endsWith("/")) path.substring(0, path.length - 1) else path
                "$base/$name"
            }
            // Following parsing of symbolic links: SFTP List of directories returns lstat attributes, links such as /sdcard
            // will be displayed as a normal file. Follow the link with stat() to get the actual target type and size.
            val resolvedAttrs = if (attrs.isLink) {
                try { ch.stat(fullPath) } catch (e: Throwable) { null }
            } else null
            val isDir = resolvedAttrs?.isDir ?: attrs.isDir
            val size = if (isDir) 0 else (resolvedAttrs?.size ?: attrs.size)
            // attrs.mTime: modification time (seconds). The first character of longname can also help determine the type, but attrs is already reliable.
            val modified = (attrs.mTime.toLong()) * 1000L
            result.add(
                mapOf(
                    "name" to name,
                    "path" to fullPath,
                    "isDirectory" to isDir,
                    "size" to size,
                    "modified" to modified,
                )
            )
        }
        return result
    }

    fun createDirectory(id: String, path: String) {
        sftp(id).mkdir(path)
    }

    /** Create an empty file (truncated put). */
    fun createFile(id: String, path: String) {
        val ch = sftp(id)
        ch.put(path).close() // An empty file is created when the output stream is opened and dropped to disk when closed.
    }

    fun delete(id: String, path: String, isDir: Boolean) {
        val ch = sftp(id)
        if (isDir) ch.rmdir(path) else ch.rm(path)
    }

    fun rename(id: String, oldPath: String, newPath: String) {
        sftp(id).rename(oldPath, newPath)
    }

    fun getFileSize(id: String, remotePath: String): Long {
        return try {
            val attrs = sftp(id).stat(remotePath)
            attrs.size
        } catch (_: Throwable) {
            -1L
        }
    }

    // ──Transmission (download/upload/range) ─────────────────────────────────────────

    /** Progress monitor: Accumulate bytes transferred to the concurrent container; return false when cancelFlags is set and terminate immediately. */
    private fun makeMonitor(id: String): SftpProgressMonitor {
        return object : SftpProgressMonitor {
            private var transferred: Long = 0
            override fun init(op: Int, src: String?, dst: String?, max: Long) {
                transferred = 0
                if (max > 0) progressTotal[id] = max
            }
            override fun count(c: Long): Boolean {
                transferred += c
                progressBytes[id] = transferred
                return !(cancelFlags[id] ?: false)
            }
            override fun end() {}
        }
    }

    /**
     * Download the entire remote file to the local path (directly to disk, without passing bytes through MethodChannel).
     * Return false to indicate canceled.
     */
    fun downloadFile(id: String, remotePath: String, localPath: String): Boolean {
        val ch = sftp(id)
        File(localPath).parentFile?.mkdirs()
        val size = try { ch.stat(remotePath).size } catch (_: Throwable) { -1L }
        progressTotal[id] = size
        progressBytes[id] = 0L
        cancelFlags[id] = false
        val monitor = makeMonitor(id)
        try {
            // Fix D (Issue 2): Abandon overall transfer of ch.get(remotePath, fos, monitor) inside JSch
            // (There is no explicit flush internally, the timing of data placement is opaque, and the growth seen by lengthSync is different from the real
            // Readable bytes are out of sync, causing the streaming agent to periodically starve and freeze). Change to explicit read loop + periodic
            // flush, consistent with the downloadRange style: each batch of data can be read immediately by the agent.
            ch.get(remotePath).use { remote ->
                FileOutputStream(localPath).use { fos ->
                    val buf = ByteArray(256 * 1024)
                    var sinceFlush: Long = 0
                    while (true) {
                        if (cancelFlags[id] ?: false) break
                        val n = remote.read(buf, 0, buf.size)
                        if (n < 0) break
                        fos.write(buf, 0, n)
                        sinceFlush += n
                        // Forcefully flush the disk every approximately 1MB to shorten the window of "downloaded but still in OS page cache".
                        // 256KB buffer + 1MB flush balances throughput and data visibility: larger read buffer
                        // Reduce the number of system calls and improve SFTP throughput (especially high-latency links); 1MB flash disk
                        // Ensure that the proxy lengthSync can see the newly written bytes in time to avoid player starvation.
                        if (sinceFlush >= 1024 * 1024) {
                            fos.flush()
                            sinceFlush = 0
                        }
                        // The progress is accumulated uniformly by monitor.count; returning false means it is canceled and terminated immediately.
                        if (!(monitor.count(n.toLong()))) break
                    }
                    fos.flush()
                }
            }
        } finally {
            // After the transmission is completed, the sftp subchannel is rebuilt to ensure that subsequent listDirectory/stat is performed on a clean channel.
            // Otherwise, JSch single channel may have unconsumed responses remaining after get/put, causing ls to return empty/exception next time.
            // (Performed as "After the upload/download is completed, the remote directory is empty and will be restored after restarting the application").
            resetChannelAfterTransfer(id)
        }
        return !(cancelFlags[id] ?: false)
    }

    /**
     * Download the specified byte range [startByte, startByte+length) of the remote file to the local path (used for thumbnail header,
     * Streaming on-demand seek).
     *
     * Fix (SFTP streaming failure root cause): Old implementation used `ch.get(src, dst, monitor, OVERWRITE, offset)`
     * It is expected that JSch will do server-side offset random reading according to offset. But check mwiede/jsch source code confirmation: the 5 parameters are overloaded [only
     * Consumption offset] when mode==RESUME (`offset += skip` is used as the first READ request position), OVERWRITE
     * The next offset is [ignored directly and always read from the file header] - so all intervals except the first segment (bytes=0-) are returned
     * File header content, the player reads the ftyp header in the middle of the file → massive "Error decoding audio", or directly determines that it is empty
     * File jumps to end (no traffic). This is the only reason why SFTP blows up compared to WebDAV/FTP/SMB.
     *
     * At the same time: the InputStream returned by `ch.get(src)` [skip()] is not overwritten, and the default skip is "read and discard".
     * If you use it as a logical seek, the entire section [0, startByte) will be re-downloaded every time the range is read - large files will be dragged to the middle/end
     * It will degenerate into "drag stuck", which is also undesirable.
     *
     * Correct approach: Use `get(src, fos, monitor, RESUME, startByte)` instead. RESUME mode sets offset=startByte
     * As the starting position of the first READ request, achieve [real server-side random read] (seek) and never download skipped bytes;
     * The OutputStream version RESUME has no guard for "offset > local file size" (the target file of this method is created as empty),
     * So safe. Note that RESUME will first "expect" skip(=startByte) bytes in monitor.count, so the termination condition
     * Use (counted - startByte) <= length (not length), write exactly length bytes to disk; deducted from progress report
     * This estimate shows the actual download volume in this range.
     */
    fun downloadRange(id: String, remotePath: String, localPath: String, startByte: Long, length: Long) {
        val ch = sftp(id)
        File(localPath).parentFile?.mkdirs()
        progressTotal[id] = length
        progressBytes[id] = 0L
        cancelFlags[id] = false
        Log.d(TAG, "downloadRange id=$id src=$remotePath start=$startByte len=$length")
        try {
            FileOutputStream(localPath).use { fos ->
                // Real server-side random reading: RESUME pattern consumption offset=startByte for the first READ position (server-side seek);
                // The offset under OVERWRITE is ignored, so RESUME must be used. The new target file is empty, RESUME has no offset>size guard, and is safe.
                val bounded = object : SftpProgressMonitor {
                    var counted = 0L
                    override fun count(c: Long): Boolean {
                        if (cancelFlags[id] ?: false) return false
                        counted += c
                        // Deduct the RESUME expected skip(=startByte) to display the actual download volume in this interval.
                        progressBytes[id] = (counted - startByte).coerceAtLeast(0L)
                        // Termination condition: (actual bytes read) <= length. Equivalent to OVERWRITE when startByte==0.
                        return (counted - startByte) <= length
                    }
                    override fun init(op: Int, src: String?, dst: String?, max: Long) {}
                    override fun end() {}
                }
                ch.get(remotePath, fos, bounded, ChannelSftp.RESUME, startByte)
            }
            // Extremely safe: in case of reading a little more, it will be truncated to the precise range.
            if (length > 0) {
                java.io.RandomAccessFile(localPath, "rw").use { raf ->
                    if (raf.length() > length) raf.setLength(length)
                }
            }
        } finally {
            // Same as downloadFile: reconstruct the channel after interval reading to avoid polluting the ls of the browsing session.
            resetChannelAfterTransfer(id)
        }
    }

    /**
     * Upload local files to a remote path (streaming read, issued with hardware accelerated encryption).
     * Return false to indicate canceled.
     */
    fun uploadFile(id: String, localPath: String, remotePath: String): Boolean {
        val total = File(localPath).length()
        progressTotal[id] = total
        progressBytes[id] = 0L
        cancelFlags[id] = false
        val monitor = makeMonitor(id)
        var cancelled = false
        try {
            FileInputStream(localPath).use { fis ->
                sftp(id).put(fis, remotePath, monitor, ChannelSftp.OVERWRITE)
            }
        } catch (e: Throwable) {
            // Only some files remaining on the remote end will be cleaned up when "cancelled"; other exceptions (network/permissions) will not be deleted.
            // Leave it to the top to decide.
            cancelled = cancelFlags[id] ?: false
            if (cancelled) cleanupPartialRemoteFile(id, remotePath)
            throw e
        }
        cancelled = cancelFlags[id] ?: false
        if (cancelled) {
            // Cancel upload: JSch OVERWRITE has written some data to remotePath, delete the remaining
            // Half/temporary files to avoid "partial files remaining after cancellation" and temporary entries in the directory.
            cleanupPartialRemoteFile(id, remotePath)
        } else {
            // Transfer successful: Rebuild the sftp sub-channel to ensure that subsequent listDirectory operations are performed on a clean channel.
            // Fixed the problem of "the remote directory is empty after the upload is completed and needs to be restarted to restore".
            resetChannelAfterTransfer(id)
        }
        return !cancelled
    }

    /** Delete the remaining partial/temporary files uploaded remotely. put may put the current channel in an abnormal state, reset it first and then delete it. */
    private fun cleanupPartialRemoteFile(id: String, remotePath: String) {
        try {
            val holder = sessions[id] ?: return
            try { holder.sftp?.disconnect() } catch (_: Throwable) {}
            holder.sftp = null
            sftp(id).rm(remotePath)
        } catch (_: Throwable) {
            // The file may not have actually been created yet (some servers write the temporary name first and then rename it), and the deletion failure can be ignored.
        }
    }

    /** Rebuild the sftp subchannel after the transfer (get/put/downloadRange) ends so that subsequent control commands are executed on the clean channel. */
    private fun resetChannelAfterTransfer(id: String) {
        val holder = sessions[id] ?: return
        try { holder.sftp?.disconnect() } catch (_: Throwable) {}
        holder.sftp = null
    }

    // ── Progress / Cancel Query ──────────────────────────────────────────────────

    /** The progress of the currently active transfer (in bytes). */
    fun getProgress(id: String): Map<String, Any?> {
        return mapOf(
            "downloaded" to (progressBytes[id] ?: 0L),
            "total" to (progressTotal[id] ?: 0L),
        )
    }

    fun cancelTransfer(id: String) {
        cancelFlags[id] = true
    }

    fun resetCancel(id: String) {
        cancelFlags[id] = false
    }
}

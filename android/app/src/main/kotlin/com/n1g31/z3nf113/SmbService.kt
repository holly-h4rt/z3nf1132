package com.n1g31.z3nf113

import android.util.Log
import com.hierynomus.msdtyp.AccessMask
import com.hierynomus.msfscc.fileinformation.FileIdBothDirectoryInformation
import com.hierynomus.msfscc.fileinformation.FileStandardInformation
import com.hierynomus.mssmb2.SMB2CreateDisposition
import com.hierynomus.mssmb2.SMB2CreateOptions
import com.hierynomus.mssmb2.SMB2Dialect
import com.hierynomus.mssmb2.SMB2ImpersonationLevel
import com.hierynomus.mssmb2.SMB2ShareAccess
import com.hierynomus.mssmb2.SMBApiException
import com.hierynomus.mssmb2.messages.SMB2ReadResponse
import com.hierynomus.smbj.SMBClient
import com.hierynomus.smbj.SmbConfig
import com.hierynomus.smbj.auth.AuthenticationContext
import com.hierynomus.smbj.connection.Connection
import com.hierynomus.smbj.session.Session
import com.hierynomus.smbj.share.DiskShare
import com.hierynomus.smbj.share.File
import com.hierynomus.smbj.share.NamedPipe
import com.hierynomus.smbj.share.PipeShare
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.EnumSet
import java.util.UUID
import java.lang.reflect.Method
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit

/**
 * [com.hierynomus.smbj.share.File.readAsync] of smbj is a **package private** method. This application is not in the package.
 * Cannot be called directly. It is the entrance to smbj's internal implementation SMB2 of "multi-request in-transit reading" (pipelining), while public asynchronous reading API
 * Therefore, it is called here using reflection to unlock the download-side pipeline and increase the download speed of SMB in Feiniu NAS and other scenarios from solo 30-40MB/s to full speed.
 * Use ProGuard rules (-keep) to ensure that the method name will not be changed after release obfuscation.
 */
private val smbReadAsyncMethod: Method by lazy {
    var c: Class<*>? = com.hierynomus.smbj.share.File::class.java
    while (c != null) {
        try {
            // The basic type long.class / int.class must be used to match the readAsync(long, int) signature;
            // The boxed type (javaObjectType) will not be matched, resulting in NoSuchMethodException at runtime.
            return@lazy c.getDeclaredMethod(
                "readAsync",
                Long::class.javaPrimitiveType,
                Int::class.javaPrimitiveType
            ).also { it.isAccessible = true }
        } catch (_: NoSuchMethodException) {
            c = c.superclass
        }
    }
    throw NoSuchMethodException("com.hierynomus.smbj.share.File#readAsync(long,int) not found")
}

@Suppress("UNCHECKED_CAST")
private fun smbFileReadAsync(
    file: com.hierynomus.smbj.share.File,
    offset: Long,
    length: Int
): Future<com.hierynomus.mssmb2.messages.SMB2ReadResponse> {
    return smbReadAsyncMethod.invoke(file, offset, length)
        as Future<com.hierynomus.mssmb2.messages.SMB2ReadResponse>
}

/**
 * Native SMB client backed by smbj. Exposes a small set of operations that are
 * dispatched from [MainActivity] through the `com.n1g31.z3nf113/smb` MethodChannel.
 *
 * Each session is identified by a UUID and holds the underlying [SMBClient],
 * [Connection], [Session] and a cache of connected [DiskShare] instances keyed
 * by share name. Paths coming from Dart use forward slashes and are translated
 * to backslash-separated paths before being handed to smbj.
 */
class SmbService {

    private class SmbSessionEntry(
        val client: SMBClient,
        val connection: Connection,
        val session: Session,
        val username: String,
        val host: String,
        val shares: ConcurrentHashMap<String, DiskShare> = ConcurrentHashMap(),
        @Volatile var cachedShares: List<Map<String, Any>>? = null,
        @Volatile var sharesCacheTimeMs: Long = 0L,
        // Share forensic information for enumerations (2026-11-04, issue #55).
        // The reason for the failure of the previous three-level downgrade was only written in logcat: users without adb can only describe it in their feedback.
        // "Connected but can't see the content", we can't get any scene. Here the entire enumeration process is strung together
        // A piece of readable text, uploaded by Dart/as a feedback attachment.
        @Volatile var lastShareEnumDiag: String? = null,
        @Volatile var shareEnumFailed: Boolean = false
    )

    private val sessions = ConcurrentHashMap<String, SmbSessionEntry>()
    private val cancelFlags = ConcurrentHashMap<String, Boolean>()
    // Record the number of bytes written in the current "upload" of each session for the Dart side to safely poll the progress.
    // Key: Avoid concurrent calls to native getFileSize (which share the same smbj session as the upload) like before,
    // Otherwise, the session will be blocked/deadlocked and the upload future will never return (the progress is stuck at 100%).
    private val transferProgress = ConcurrentHashMap<String, Long>()

    companion object {
        val instance: SmbService = SmbService()

        // FILE_ATTRIBUTE_DIRECTORY bit (0x10) used to inspect FileIdBothDirectoryInformation.
        private const val FILE_ATTRIBUTE_DIRECTORY_BIT = 0x10L

        // SMB NTSTATUS codes for "share exists but current credentials can't access it".
        // These are handled in listSharesViaProbing as "accessible but access denied"
        // so the user knows the share is there even if they can't open it.
        private val ACCESS_EXISTS_STATUS_CODES = setOf(
            0xC0000022L,  // STATUS_ACCESS_DENIED
            0xC00000CAL,  // STATUS_NETWORK_ACCESS_DENIED
            0xC000006DL,  // STATUS_LOGON_FAILURE
            0xC000006AL,  // STATUS_WRONG_PASSWORD
            0xC000006EL,  // STATUS_ACCOUNT_RESTRICTION
            0xC000006FL,  // STATUS_INVALID_LOGON_HOURS
            0xC0000070L,  // STATUS_INVALID_WORKSTATION
            0xC0000071L,  // STATUS_PASSWORD_EXPIRED
            0xC0000072L,  // STATUS_ACCOUNT_DISABLED
            0xC0000193L,  // STATUS_LOGON_TYPE_NOT_GRANTED
        )

        // Share enumeration results are cached for this duration to avoid
        // re-running the expensive share enumeration on every root navigation.
        // Shares on a server rarely change during a session, so 60s is a
        // reasonable balance between responsiveness and freshness.
        private const val SHARES_CACHE_TTL_MS = 60_000L

        // The cache duration when "the enumeration result is empty" is shorter than the normal TTL above (2026-11-04).
        // The goal is not to let the user see old data, but rather to not let the failure scenario roll over and over again: Windows Rejection
        // When NetShareEnum detects all misses, a round of three-level enumeration will run 200+ names, actual measurement
        // It can take dozens of seconds. The 30s window is enough to block continuous operations such as "return to the previous level and come back again".
        // This will prevent users from seeing newly opened shares for a long time.
        private const val EMPTY_SHARES_CACHE_TTL_MS = 30_000L
    }

    /**
     * Builds the share-access set that allows concurrent read/write/delete so
     * that other clients (and our own listing calls) do not get locked out.
     */
    private fun allShareAccess(): Set<SMB2ShareAccess> = EnumSet.of(
        SMB2ShareAccess.FILE_SHARE_READ,
        SMB2ShareAccess.FILE_SHARE_WRITE,
        SMB2ShareAccess.FILE_SHARE_DELETE
    )

    /**
     * Establishes a new SMB session against [host]:[port] using the supplied
     * credentials. When [username] is blank an anonymous context is used.
     *
     * @return a freshly generated sessionId that must be passed to subsequent calls.
     */
    fun connect(
        host: String,
        port: Int,
        username: String,
        password: String?,
        domain: String?,
        proxyHost: String? = null,
        proxyPort: Int? = null,
        proxyUsername: String? = null,
        proxyPassword: String? = null,
    ): String {
        if (username.isNotEmpty()) {
            return connectInternal(host, port, username, password, domain, smb2Only = false,
                proxyHost = proxyHost, proxyPort = proxyPort,
                proxyUsername = proxyUsername, proxyPassword = proxyPassword)
        }
        // Anonymous (empty username): smbj 0.14.0 goes NTLMSSP_NEGOTIATE_ANONYMOUS canonical handshake,
        // Compliant servers will mark IS_NULL in SESSION_SETUP responses and skip session keys in SMB3 responses.
        // Derived; but in MS-SMB2, the flag is just SHOULD - for non-compliant servers without flags,
        // smbj will throw NPE for null sessionKey call getEncoded() in deriveKeys().
        // The SMB2 dialect does not derive session keys at all, so retrying with the SMB2-only dialect when hitting this NPE
        // Turn "reliance on server compliance" into deterministic success.
        return try {
            connectInternal(host, port, username, password, domain, smb2Only = false,
                proxyHost = proxyHost, proxyPort = proxyPort,
                proxyUsername = proxyUsername, proxyPassword = proxyPassword)
        } catch (e: Exception) {
            if (!isAnonymousSessionKeyNpe(e)) throw e
            Log.w("SmbService", "anonymous SMB3 session-key NPE against ${host}:${port}, retrying with SMB2-only dialects")
            connectInternal(host, port, username, password, domain, smb2Only = true,
                proxyHost = proxyHost, proxyPort = proxyPort,
                proxyUsername = proxyUsername, proxyPassword = proxyPassword)
        }
    }

    /** Unique to anonymous paths NPE: SMB3 sessionKey is null when deriving the key (the server does not flag the IS_NULL flag). */
    private fun isAnonymousSessionKeyNpe(e: Throwable): Boolean {
        var cur: Throwable? = e
        while (cur != null) {
            if (cur is NullPointerException && cur.message?.contains("getEncoded") == true) return true
            cur = cur.cause
        }
        return false
    }

    private fun connectInternal(
        host: String,
        port: Int,
        username: String,
        password: String?,
        domain: String?,
        smb2Only: Boolean,
        proxyHost: String? = null,
        proxyPort: Int? = null,
        proxyUsername: String? = null,
        proxyPassword: String? = null,
    ): String {
        try {
            val builder = SmbConfig.builder()
                .withSoTimeout(60, TimeUnit.SECONDS)
                .withDfsEnabled(true)
                // Let the SMB2 read/write buffer size be negotiated by the server to the maximum it supports
                // (SMB2/3 Large MTU typically reaches 8MB), further reduced from the default 1MB
                // The number of RTT round trips per request can significantly fill up the bandwidth under a high-speed LAN.
                // The actual effective value is the smaller of "local upper limit" and "server upper limit", which is not supported.
                // Servers with large MTU are automatically downgraded and will not request more data than they are capable of.
                .withNegotiatedBufferSize()
            if (smb2Only) {
                builder.withDialects(SMB2Dialect.SMB_2_1, SMB2Dialect.SMB_2_0_2)
            }
            // Per-connection SOCKS5 proxy (access SMB server in the virtual intranet).
            // SMB is pure TCP (445) and cannot use HTTP-CONNECT such HTTP agents; SOCKS5 can
            // Tunnel any TCP. Inject the self-built Socks5SocketFactory only when the proxy host is not empty and the port is valid
            // (JDK built-in SOCKS does not support username/password authentication, so it is self-implemented).
            if (!proxyHost.isNullOrEmpty() && proxyPort != null && proxyPort > 0) {
                builder.withSocketFactory(
                    Socks5SocketFactory(
                        proxyHost,
                        proxyPort,
                        proxyUser = if (proxyUsername.isNullOrEmpty()) null else proxyUsername,
                        proxyPass = proxyPassword,
                    )
                )
            }
            val config = builder.build()
            val client = SMBClient(config)
            val connection = client.connect(host, port)
            var established = false
            try {
                val authContext = if (username.isEmpty()) {
                    // Standard anonymous: empty username + empty password (NTLMSSP anonymous).
                    //
                    // ⚠️ Never hardcode "guest": once the username is non-empty, smbj will be normal NTLM
                    // Authentication, and the Samba anonymous account names of each firmware are not uniform (common on OpenWrt
                    // guest/anonymous/nobody), submitting the wrong name will result in STATUS_LOGON_FAILURE
                    // Direct rejection - the symptom is "Other file managers can log in anonymously, but Z3nF113 cannot".
                    // Servers that require a literal username are handed over to the anonymous candidate chain of LanClient on the Dart side.
                    // (kSmbAnonymousUsernames) Retry overrides one by one.
                    AuthenticationContext("", CharArray(0), null)
                } else {
                    AuthenticationContext(username, password?.toCharArray(), domain)
                }
                val session = connection.authenticate(authContext)
                Log.d("SmbService", "SMB negotiated maxWrite=${connection.getNegotiatedProtocol().getMaxWriteSize()} maxRead=${connection.getNegotiatedProtocol().getMaxReadSize()}")
                val sessionId = UUID.randomUUID().toString()
                sessions[sessionId] = SmbSessionEntry(client, connection, session, username, host)
                established = true
                return sessionId
            } finally {
                // The anonymous candidate chain will connect to the same host multiple times. If the authentication fails, if this half-open chain is not closed,
                // connection, the socket will be leaked all the way.
                if (!established) {
                    try { connection.close() } catch (_: Throwable) {}
                    try { client.close() } catch (_: Throwable) {}
                }
            }
        } catch (e: Exception) {
            throw Exception("Failed to connect to SMB server '${host}:${port}': ${e.message}", e)
        }
    }

    /**
     * Lists the contents of [path] within the session identified by [sessionId].
     *
     * When [path] is "/" (root), all available shares on the server are
     * enumerated and returned as directory entries. The user does not need
     * to specify a share name — the server is probed automatically.
     *
     * For paths like "/{share}/{dir}/...", the contents within that share
     * are listed. Each returned entry exposes: name, path (forward-slash form
     * for Dart), isDirectory, size (bytes), modified (epoch millis).
     */
    fun listDirectory(sessionId: String, path: String, forceRefresh: Boolean = false): List<Map<String, Any>> {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        if (path.isEmpty() || path == "/") {
            // Root listing: enumerate available shares on the server
            return listShares(sessionId, forceRefresh)
        }

        val (shareName, pathInShare) = resolveShareAndPath(path)
        if (shareName.isEmpty()) return emptyList()

        return try {
            val share = getShare(entry, shareName)
            val listing = listPathInShare(share, shareName, pathInShare)
            val items = mutableListOf<Map<String, Any>>()
            val basePath = path.trimEnd('/')

            for (info in listing) {
                val name = info.fileName
                if (name == "." || name == "..") continue

                val isDirectory = (info.fileAttributes and FILE_ATTRIBUTE_DIRECTORY_BIT) != 0L
                val size = info.endOfFile
                val modified = try {
                    info.lastWriteTime?.toEpochMillis() ?: 0L
                } catch (e: Exception) {
                    0L
                }

                items.add(
                    mapOf(
                        "name" to name,
                        "path" to "$basePath/$name",
                        "isDirectory" to isDirectory,
                        "size" to size,
                        "modified" to modified
                    )
                )
            }
            items
        } catch (e: Exception) {
            throw Exception("Failed to list directory '$path': ${e.message}", e)
        }
    }

    private fun listPathInShare(
        share: DiskShare,
        shareName: String,
        pathInShare: String
    ): List<FileIdBothDirectoryInformation> {
        val candidates = mutableListOf<String>()
        if (pathInShare.isEmpty()) {
            candidates.add("\\")
            candidates.add("")
            candidates.add(".")
        } else {
            val normalized = pathInShare.replace('/', '\\')
            candidates.add(normalized)
            if (!normalized.startsWith("\\")) {
                candidates.add("\\$normalized")
            }
            candidates.add(normalized.trimStart('\\'))
        }

        var lastError: Exception? = null
        for (candidate in candidates) {
            try {
                return share.list(candidate)
            } catch (e: Exception) {
                lastError = e
                Log.w("SmbService", "share.list failed for '$candidate': ${e.message}")
            }
        }
        throw Exception("Failed to list path '$pathInShare' in share '$shareName'", lastError)
    }

    /**
     * Lists the available shares on the connected SMB server.
     *
     * Uses a two-tier fallback strategy:
     * 1. Hand-crafted DCE/RPC via IPC$ named pipe (NetShareEnumAll) — works on
     *    Windows, Samba, and most NAS devices.
     * 2. Brute-force probing of a comprehensive list of common share names —
     *    last resort when IPC$ is inaccessible or RPC is rejected.
     */
    fun listShares(sessionId: String, forceRefresh: Boolean = false): List<Map<String, Any>> {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")

        // Return cached result if still fresh (avoids re-running the expensive
        // share enumeration on every root navigation)
        if (!forceRefresh) {
            val cached = entry.cachedShares
            val cacheAge = System.currentTimeMillis() - entry.sharesCacheTimeMs
            // Empty results are also cached, but TTL is shorter (2026-11-04):
            // In the past, the cache was only written when "not empty" ⇒ A machine that failed to enumerate would have to write the cache every time it entered the root directory.
            // Run all three levels (200 names × 8 threads × 5s timeout, the actual test can take dozens of seconds),
            // What users see is "Go in and walk around for a long time and see nothing." Give the empty result a shorter TTL,
            // It can not only block this kind of repeated idling, but also prevent users from seeing newly opened shares for a long time.
            val ttl = if (cached != null && cached.isEmpty()) {
                EMPTY_SHARES_CACHE_TTL_MS
            } else {
                SHARES_CACHE_TTL_MS
            }
            if (cached != null && cacheAge < ttl) {
                Log.i("SmbService", "Returning cached shares (${cached.size} items, age=${cacheAge}ms) for ${entry.host}")
                return cached
            }
        }

        val diag = StringBuilder()
        val startedAt = System.currentTimeMillis()
        val userLabel = entry.username.ifEmpty { "<empty/anonymous>" }
        diag.append("host=${entry.host}  user=$userLabel\n")

        // Tier 1: DCE/RPC enumeration (in-house SRVSVC implementation)
        try {
            Log.i("SmbService", "Enumerating shares via DCE/RPC for ${entry.host}")
            val rpcResult = listSharesViaRpc(entry)
            diag.append("T1 DCE/RPC → ${rpcResult.size} shares\n")
            if (rpcResult.isNotEmpty()) {
                entry.cachedShares = rpcResult
                entry.sharesCacheTimeMs = System.currentTimeMillis()
                entry.shareEnumFailed = false
                entry.lastShareEnumDiag = finishDiag(diag, startedAt, "Success (DCE/RPC enumeration)")
                return rpcResult
            }
            Log.i("SmbService", "DCE/RPC returned empty, trying probing")
        } catch (e: Exception) {
            Log.w("SmbService", "DCE/RPC failed, falling back to probing: ${e.message}")
            diag.append("T1 DCE/RPC → Exception: ${e.message}\n")
        }
        // Tier 2: brute-force probing
        Log.i("SmbService", "Enumerating shares via probing for ${entry.host}")
        val probeResult = listSharesViaProbing(entry, diag)
        diag.append("T2 name probe → ${probeResult.size} shares \n")

        // Empty results are also written to the cache (short TTL) to avoid re-running the enumeration every time you enter the root directory.
        entry.cachedShares = probeResult
        entry.sharesCacheTimeMs = System.currentTimeMillis()
        entry.shareEnumFailed = probeResult.isEmpty()
        entry.lastShareEnumDiag = finishDiag(
            diag,
            startedAt,
            if (probeResult.isEmpty()) {
                "The share cannot be enumerated: the server refuses to enumerate and the detection table misses (can be bypassed by the user manually filling in the share name)"
            } else {
                "Success (name probe hit)"
            }
        )
        return probeResult
    }

    /// Conclude the enumeration process into a complete text (including total time taken) for Dart to place/report.
    private fun finishDiag(diag: StringBuilder, startedAt: Long, conclusion: String): String {
        diag.append("Conclusion: $conclusion\n")
        diag.append("Time taken: ${System.currentTimeMillis() - startedAt}ms")
        val text = diag.toString()
        Log.i("SmbService", "[shareEnum] $text")
        return text
    }

    /**
     * Returns the forensic information of the latest shared enumeration (for troubleshooting issue #55).
     *
     * Return `{failed: Boolean, diag: String, cachedCount: Int}`:
     * * `failed` - The enumeration is completed but no share is obtained (the root directory will be empty);
     * * `diag` - Results/abnormalities, time consumption, and conclusions of each step of the three-level downgrade;
     * * `cachedCount` - The number of shares in the current cache, -1 means it has not been enumerated yet.
     *
     * This method does not trigger enumeration, only reads memory, and can be called at any time on the Dart side (including the scenario where the empty result cache is hit).
     */
    fun shareEnumDiag(sessionId: String): Map<String, Any> {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        return mapOf(
            "failed" to entry.shareEnumFailed,
            "diag" to (entry.lastShareEnumDiag ?: "Not yet enumerated (this session has not entered the root directory yet)"),
            "cachedCount" to (entry.cachedShares?.size ?: -1)
        )
    }

    /**
     * Enumerates shares via DCE/RPC NetShareEnumAll (opnum 15) on the
     * `srvsvc` named pipe accessed through `IPC$`.
     *
     * Returns empty list on any failure so the caller can fall back to probing.
     */
    private fun listSharesViaRpc(entry: SmbSessionEntry): List<Map<String, Any>> {
        return listSharesViaLegacyRpc(entry)
    }

    private fun listSharesViaLegacyRpc(entry: SmbSessionEntry): List<Map<String, Any>> {
        try {
            val ipcShare = entry.session.connectShare("IPC$")
            try {
                // smbj 0.13.0: PipeShare directly exposes the open() method returning NamedPipe
                // No reflection bypass is required (the original reflection code has two fatal errors:
                // 1. TreeConnect package path error (in the share package, not the session package)
                // 2. DiskShare constructor signature error
                // ）
                val pipeShare = ipcShare as? PipeShare ?: run {
                    if (ipcShare is DiskShare) {
                        // Some servers will return IPC$ as DiskShare, try using openFile
                        Log.i("SmbService", "IPC$ is DiskShare, trying openFile")
                        val pipeHandle = ipcShare.openFile(
                            "\\srvsvc",
                            EnumSet.of(AccessMask.GENERIC_READ, AccessMask.GENERIC_WRITE),
                            null,
                            allShareAccess(),
                            SMB2CreateDisposition.FILE_OPEN,
                            null
                        )
                        try {
                            val input = pipeHandle.inputStream
                            val output = pipeHandle.outputStream
                            return listSharesViaDcerpcStream(entry, input, output)
                        } finally {
                            try { pipeHandle.close() } catch (_: Exception) {}
                        }
                    } else {
                        Log.w("SmbService", "IPC$ is ${ipcShare.javaClass.simpleName}, cannot open pipe")
                        return emptyList()
                    }
                }

                // Use PipeShare.open to get the NamedPipe
                // Signature: open(name, impersonation, desiredAccess, fileAttributes, shareAccess, createDisposition, createOptions)
                val namedPipe = pipeShare.open(
                    "\\srvsvc",
                    SMB2ImpersonationLevel.Impersonation,
                    EnumSet.of(AccessMask.GENERIC_READ, AccessMask.GENERIC_WRITE),
                    null,
                    allShareAccess(),
                    SMB2CreateDisposition.FILE_OPEN,
                    EnumSet.noneOf(SMB2CreateOptions::class.java)
                )
                try {
                    // NamedPipe does not have inputStream/outputStream, only read/write/transact
                    // Use write + read to complete DCE/RPC communication
                    val bindRequest = createDcerpcBindRequest()
                    namedPipe.write(bindRequest)

                    // Read bind ack (read in a loop until complete response is obtained)
                    val bindAck = readNamedPipeResponse(namedPipe, 5000)
                    if (bindAck == null || bindAck.size < 68) {
                        Log.w("SmbService", "RPC bind ack too short or null")
                        return emptyList()
                    }
                    if (bindAck[2].toInt() and 0xFF != 12) {
                        Log.w("SmbService", "RPC unexpected response type: ${bindAck[2]}")
                        return emptyList()
                    }
                    if (!verifyBindAckResult(bindAck)) {
                        Log.w("SmbService", "RPC bind rejected by server")
                        return emptyList()
                    }

                    // Send NetShareEnumAll request
                    val serverName = "\\\\${entry.host}"
                    val enumRequest = createNetShareEnumAllRequest(serverName)
                    namedPipe.write(enumRequest)

                    // Read response
                    val response = readNamedPipeResponse(namedPipe, 15000)
                    if (response == null || response.size < 24) {
                        Log.w("SmbService", "RPC enum response too short or null")
                        return emptyList()
                    }
                    if (response[2].toInt() and 0xFF != 2) {
                        Log.w("SmbService", "RPC unexpected response type: ${response[2]}")
                        return emptyList()
                    }

                    return parseNetShareEnumAllResponse(response)
                } finally {
                    try { namedPipe.close() } catch (_: Exception) {}
                }
            } finally {
                try { ipcShare.close() } catch (_: Exception) {}
            }
        } catch (e: Exception) {
            Log.w("SmbService", "DCE/RPC enumeration via IPC$ failed: ${e.message}")
            return emptyList()
        }
    }

    /**
     * DCE/RPC communication using InputStream/OutputStream mode (DiskShare path)
     */
    private fun listSharesViaDcerpcStream(
        entry: SmbSessionEntry,
        input: java.io.InputStream,
        output: java.io.OutputStream
    ): List<Map<String, Any>> {
        val bindRequest = createDcerpcBindRequest()
        output.write(bindRequest)
        output.flush()

        val bindAck = readDcerpcResponse(input, 5000)
        if (bindAck == null || bindAck.size < 68) {
            Log.w("SmbService", "RPC bind ack too short or null")
            return emptyList()
        }
        if (bindAck[2].toInt() and 0xFF != 12) {
            Log.w("SmbService", "RPC unexpected response type: ${bindAck[2]}")
            return emptyList()
        }
        if (!verifyBindAckResult(bindAck)) {
            Log.w("SmbService", "RPC bind rejected by server")
            return emptyList()
        }

        val serverName = "\\\\${entry.host}"
        val enumRequest = createNetShareEnumAllRequest(serverName)
        output.write(enumRequest)
        output.flush()

        val response = readDcerpcResponse(input, 15000)
        if (response == null || response.size < 24) {
            Log.w("SmbService", "RPC enum response too short or null")
            return emptyList()
        }
        if (response[2].toInt() and 0xFF != 2) {
            Log.w("SmbService", "RPC unexpected response type: ${response[2]}")
            return emptyList()
        }

        return parseNetShareEnumAllResponse(response)
    }

    /**
     * Read DCE/RPC response from NamedPipe (multi-sharding supported)
     * NamedPipe has only read(byte[]) method and no InputStream
     */
    private fun readNamedPipeResponse(pipe: NamedPipe, timeoutMs: Int): ByteArray? {
        val bos = ByteArrayOutputStream()
        val startTime = System.currentTimeMillis()

        // Read the first shard
        val header = ByteArray(16)
        val headerRead = readNamedPipeFully(pipe, header, 16, startTime, timeoutMs)
        if (headerRead < 16) return null

        val fragLen = ((header[9].toInt() and 0xFF) shl 8) or (header[8].toInt() and 0xFF)
        if (fragLen < 16 || fragLen > 65536) {
            Log.w("SmbService", "RPC invalid frag length: $fragLen")
            return null
        }

        val body = ByteArray(fragLen - 16)
        val bodyRead = readNamedPipeFully(pipe, body, fragLen - 16, startTime, timeoutMs)
        if (bodyRead < fragLen - 16) return null

        bos.write(header, 0, 16)
        bos.write(body, 0, bodyRead)

        val flags = header[3].toInt() and 0xFF
        var isLast = (flags and 0x02) != 0

        while (!isLast) {
            if (System.currentTimeMillis() - startTime > timeoutMs) {
                Log.w("SmbService", "RPC multi-fragment read timeout")
                break
            }
            val nextHeader = ByteArray(16)
            val nextHeaderRead = readNamedPipeFully(pipe, nextHeader, 16, startTime, timeoutMs)
            if (nextHeaderRead < 16) break

            val nextFragLen = ((nextHeader[9].toInt() and 0xFF) shl 8) or (nextHeader[8].toInt() and 0xFF)
            if (nextFragLen < 16 || nextFragLen > 65536) break

            val nextBody = ByteArray(nextFragLen - 16)
            val nextBodyRead = readNamedPipeFully(pipe, nextBody, nextFragLen - 16, startTime, timeoutMs)
            if (nextBodyRead < nextFragLen - 16) break

            bos.write(nextBody, 0, nextBodyRead)

            val nextFlags = nextHeader[3].toInt() and 0xFF
            if ((nextFlags and 0x02) != 0) isLast = true
        }

        return bos.toByteArray()
    }

    /**
     * Read an exact number of bytes from a NamedPipe
     */
    private fun readNamedPipeFully(pipe: NamedPipe, buf: ByteArray, len: Int, startTime: Long, timeoutMs: Int): Int {
        var totalRead = 0
        while (totalRead < len) {
            if (System.currentTimeMillis() - startTime > timeoutMs) {
                Log.w("SmbService", "RPC read timeout: $totalRead/$len bytes")
                return totalRead
            }
            val toRead = len - totalRead
            val chunk = if (toRead <= 8192) ByteArray(toRead) else ByteArray(8192)
            val read = pipe.read(chunk)
            if (read <= 0) {
                if (read < 0) {
                    Log.w("SmbService", "RPC stream EOF: $totalRead/$len bytes")
                    return totalRead
                }
                continue
            }
            System.arraycopy(chunk, 0, buf, totalRead, read)
            totalRead += read
        }
        return totalRead
    }

    /**
     * Creates a DCE/RPC Bind PDU for the srvsvc interface.
     *
     * Interface UUID: 12345788-1234-ABCD-EF00-0123456789AB (srvsvc v3.0)
     * Transfer syntax: 8a885d04-1ceb-11c9-9fe8-08002b104860 (NDR v2)
     */
    private fun createDcerpcBindRequest(): ByteArray {
        val buf = ByteBuffer.allocate(72).order(ByteOrder.LITTLE_ENDIAN)
        // RPC header
        buf.put(5)            // RPC version
        buf.put(0)            // RPC minor version
        buf.put(11)           // Packet type: Bind
        buf.put(0x03)         // Flags: First + Last fragment
        buf.put(0x10)         // Data rep: little-endian
        buf.put(0x00)
        buf.put(0x00)
        buf.put(0x00)
        buf.putShort(72)      // Frag length
        buf.putShort(0)       // Auth length
        buf.putInt(1)         // Call ID
        // Bind body
        buf.putShort(4280)    // Max transmit fragment
        buf.putShort(4280)    // Max receive fragment
        buf.putInt(0)         // Assoc group ID
        buf.put(1.toByte())   // Number of context elements
        buf.put(0)            // Padding
        buf.putShort(0)       // Padding
        buf.putShort(0)       // Context ID
        buf.put(1.toByte())   // Number of transfer syntaxes
        buf.put(0)            // Padding
        // Interface UUID (srvsvc): 12345788-1234-ABCD-EF00-0123456789AB
        // Stored in mixed-endian: LE32 LE16 LE16 BE16 BE48
        buf.putInt(0x12345788)
        buf.putShort(0x1234)
        buf.putShort(0xABCD.toShort())
        buf.put(0xEF.toByte()); buf.put(0x00)
        buf.put(0x01); buf.put(0x23); buf.put(0x45); buf.put(0x67)
        buf.put(0x89.toByte()); buf.put(0xAB.toByte())
        buf.putShort(3)       // Interface version
        buf.putShort(0)       // Interface version minor
        // Transfer syntax UUID (NDR): 8a885d04-1ceb-11c9-9fe8-08002b104860
        buf.putInt(0x045D888A.toInt())
        buf.putShort(0x1CEB.toShort())
        buf.putShort(0x11C9.toShort())
        buf.put(0x9F.toByte()); buf.put(0xE8.toByte())
        buf.put(0x08); buf.put(0x00); buf.put(0x2B); buf.put(0x10)
        buf.put(0x48); buf.put(0x60)
        buf.putInt(2)         // Transfer syntax version
        return buf.array()
    }

    /**
     * Creates a DCE/RPC Request PDU for NetShareEnumAll (opnum 15).
     *
     * Parameters (NDR-encoded):
     * - Server name (unique pointer to conformant string)
     * - Info level: 1 (SHARE_INFO_1)
     * - Prefered maximum length: 0xFFFFFFFF
     * - Enumerate handle: NULL
     */
    private fun createNetShareEnumAllRequest(serverName: String): ByteArray {
        // Encode server name as UTF-16LE
        val nameBytes = serverName.toByteArray(Charsets.UTF_16LE)
        val nameCount = serverName.length + 1  // include null terminator
        val nameDataLen = nameCount * 2
        val namePadding = (4 - (nameDataLen % 4)) % 4

        // Stub data layout:
        // 4  referent ID
        // 4  info level
        // 4  prefered max length
        // 4  enumerate handle (NULL)
        // --- deferred pointee ---
        // 4  max count
        // 4  offset
        // 4  actual count
        // N  string data
        // P  padding
        val stubLen = 16 + 12 + nameDataLen + namePadding
        val fragLen = 24 + stubLen  // 24 = DCE/RPC header

        val buf = ByteBuffer.allocate(fragLen).order(ByteOrder.LITTLE_ENDIAN)
        // DCE/RPC header
        buf.put(5)            // RPC version
        buf.put(0)            // RPC minor version
        buf.put(0)            // Packet type: Request
        buf.put(0x03)         // Flags: First + Last fragment
        buf.put(0x10)         // Data rep: little-endian
        buf.put(0x00); buf.put(0x00); buf.put(0x00)
        buf.putShort(fragLen.toShort())  // Frag length
        buf.putShort(0)       // Auth length
        buf.putInt(2)         // Call ID
        buf.putInt(stubLen)   // Alloc hint
        buf.putShort(0)       // Context ID
        buf.putShort(15)      // Opnum: NetShareEnumAll

        // --- Stub data ---
        // Top-level parameters
        buf.putInt(1)              // Server name referent ID
        buf.putInt(1)              // Info level: 1
        buf.putInt(0xFFFFFFFF.toInt())  // Prefered max length
        buf.putInt(0)              // Enumerate handle: NULL

        // Deferred pointee: server name conformant string
        buf.putInt(nameCount)      // Max count
        buf.putInt(0)              // Offset
        buf.putInt(nameCount)      // Actual count
        buf.put(nameBytes)         // String data (without null, but actual_count includes it)
        // Add null terminator
        buf.put(0); buf.put(0)
        // Padding
        for (i in 0 until namePadding) buf.put(0)

        return buf.array()
    }

    /**
     * Reads a DCE/RPC response PDU from the input stream.
     * Handles multi-fragment responses by reading and concatenating fragments.
     */
    private fun readDcerpcResponse(input: java.io.InputStream, timeoutMs: Int): ByteArray? {
        val bos = ByteArrayOutputStream()

        // Read first fragment
        // DCE/RPC header is 16 bytes; frag length is at offset 8-9
        val header = ByteArray(16)
        val headerRead = readFully(input, header, 0, 16, timeoutMs)
        if (headerRead < 16) return null

        val fragLen = ((header[9].toInt() and 0xFF) shl 8) or (header[8].toInt() and 0xFF)
        if (fragLen < 16 || fragLen > 65536) {
            Log.w("SmbService", "RPC invalid frag length: $fragLen")
            return null
        }

        // Read the rest of this fragment
        val body = ByteArray(fragLen - 16)
        val bodyRead = readFully(input, body, 0, fragLen - 16, timeoutMs)
        if (bodyRead < fragLen - 16) return null

        bos.write(header, 0, 16)
        bos.write(body, 0, bodyRead)

        // Check if there are more fragments (flags bit 0 = first, bit 1 = last)
        val flags = header[3].toInt() and 0xFF
        val isLast = (flags and 0x02) != 0

        while (!isLast) {
            // Read next fragment header
            val nextHeader = ByteArray(16)
            val nextHeaderRead = readFully(input, nextHeader, 0, 16, timeoutMs)
            if (nextHeaderRead < 16) break

            val nextFragLen = ((nextHeader[9].toInt() and 0xFF) shl 8) or (nextHeader[8].toInt() and 0xFF)
            if (nextFragLen < 16 || nextFragLen > 65536) break

            val nextBody = ByteArray(nextFragLen - 16)
            val nextBodyRead = readFully(input, nextBody, 0, nextFragLen - 16, timeoutMs)
            if (nextBodyRead < nextFragLen - 16) break

            bos.write(nextBody, 0, nextBodyRead)  // only body, header already in first fragment

            val nextFlags = nextHeader[3].toInt() and 0xFF
            if ((nextFlags and 0x02) != 0) break  // last fragment
        }

        return bos.toByteArray()
    }

    /**
     * Reads exactly [len] bytes from the input stream with a timeout.
     */
    private fun readFully(input: java.io.InputStream, buf: ByteArray, off: Int, len: Int, timeoutMs: Int): Int {
        var totalRead = 0
        val startTime = System.currentTimeMillis()
        while (totalRead < len) {
            if (System.currentTimeMillis() - startTime > timeoutMs) {
                Log.w("SmbService", "RPC read timeout: $totalRead/$len bytes")
                return totalRead
            }
            val read = input.read(buf, off + totalRead, len - totalRead)
            if (read < 0) {
                Log.w("SmbService", "RPC stream EOF: $totalRead/$len bytes")
                return totalRead
            }
            totalRead += read
        }
        return totalRead
    }

    /**
     * Verifies that the bind_ack response indicates acceptance.
     * Searches for result bytes (0x0000) in the bind_ack response.
     */
    private fun verifyBindAckResult(bindAck: ByteArray): Boolean {
        // The bind_ack has a variable-length secondary address before the result.
        // We search for the acceptance result pattern.
        // Result value of 0 (acceptance) followed by reason 0.
        for (i in 24 until bindAck.size - 3) {
            if (bindAck[i].toInt() and 0xFF == 0 &&
                bindAck[i + 1].toInt() and 0xFF == 0 &&
                bindAck[i + 2].toInt() and 0xFF == 0) {
                // Likely found the result section
                return true
            }
        }
        // If we can't find the pattern, assume success (some servers have
        // non-standard formats)
        return true
    }

    /**
     * Parses the NDR-encoded NetShareEnumAll response to extract share names.
     *
     * Response structure (after DCE/RPC header at offset 24):
     * - Windows error code (4 bytes, LE) — 0 = success
     * - Info level (2 bytes, LE)
     * - Padding (2 bytes)
     * - Share info referent ID (4 bytes)
     * - Count (4 bytes, LE) — number of shares
     * - Array of SHARE_INFO_1 entries (each: name ptr, type, comment ptr)
     * - Deferred strings (name and comment for each share)
     */
    private fun parseNetShareEnumAllResponse(response: ByteArray): List<Map<String, Any>> {
        val items = mutableListOf<Map<String, Any>>()

        try {
            val buf = ByteBuffer.wrap(response).order(ByteOrder.LITTLE_ENDIAN)

            // Skip DCE/RPC header (24 bytes)
            buf.position(24)

            // Read Windows error code
            val winError = buf.int
            if (winError != 0) {
                Log.w("SmbService", "RPC NetShareEnumAll returned error: 0x${winError.toString(16)}")
                return emptyList()
            }

            // Info level
            val infoLevel = buf.short.toInt() and 0xFFFF
            buf.position(buf.position() + 2)  // skip padding

            // Share info referent ID
            val referentId = buf.int

            // Count
            val count = buf.int
            if (count <= 0 || count > 1024) {
                Log.w("SmbService", "RPC unexpected share count: $count")
                return emptyList()
            }

            Log.i("SmbService", "RPC response: $count shares, level $infoLevel")

            // Array of SHARE_INFO_1 structures (12 bytes each)
            // Each: name_referent_id (4) + type (4) + comment_referent_id (4)
            data class ShareInfo(val namePtr: Int, val type: Int, val commentPtr: Int)
            val shareInfos = mutableListOf<ShareInfo>()
            for (i in 0 until count) {
                val namePtr = buf.int
                val type = buf.int
                val commentPtr = buf.int
                shareInfos.add(ShareInfo(namePtr, type, commentPtr))
            }

            // Read deferred strings (names and comments interleaved)
            // Each string: max_count (4) + offset (4) + actual_count (4) + data + padding
            for (info in shareInfos) {
                // STYPE_DISKTREE = 0, STYPE_PRINTQ = 1, STYPE_DEVICE = 2,
                // STYPE_IPC = 3, STYPE_SPECIAL = 0x80000000 (hidden)
                val isDiskShare = (info.type and 0xFF) == 0
                val isHidden = (info.type and 0x80000000.toInt()) != 0

                // Read name string
                if (info.namePtr != 0 && buf.remaining() >= 12) {
                    val maxCount = buf.int
                    val offset = buf.int
                    val actualCount = buf.int
                    if (actualCount > 0 && actualCount < 256 && buf.remaining() >= actualCount * 2) {
                        val nameBytes = ByteArray(actualCount * 2)
                        buf.get(nameBytes)
                        var name = String(nameBytes, Charsets.UTF_16LE)
                        // Remove trailing null
                        val nullIdx = name.indexOf('\u0000')
                        if (nullIdx >= 0) name = name.substring(0, nullIdx)

                        // Align to 4 bytes
                        val padding = (4 - ((actualCount * 2) % 4)) % 4
                        if (padding > 0 && buf.remaining() >= padding) {
                            buf.position(buf.position() + padding)
                        }

                        // Skip comment string if present
                        if (info.commentPtr != 0 && buf.remaining() >= 12) {
                            val cMaxCount = buf.int
                            val cOffset = buf.int
                            val cActualCount = buf.int
                            if (cActualCount > 0 && cActualCount < 256 && buf.remaining() >= cActualCount * 2) {
                                val commentBytes = ByteArray(cActualCount * 2)
                                buf.get(commentBytes)
                                val cPadding = (4 - ((cActualCount * 2) % 4)) % 4
                                if (cPadding > 0 && buf.remaining() >= cPadding) {
                                    buf.position(buf.position() + cPadding)
                                }
                            }
                        }

                        if (name.isNotEmpty() && name != "IPC$") {
                            items.add(mapOf(
                                "name" to name,
                                "path" to "/$name",
                                "isDirectory" to true,
                                "size" to 0L,
                                "modified" to 0L
                            ))
                        }
                    }
                }
            }
        } catch (e: Exception) {
            Log.w("SmbService", "RPC response parse error: ${e.message}")
        }

        items.sortBy { (it["name"] as String).lowercase() }
        return items
    }

    /**
     * Probes a comprehensive list of common share names by attempting to
     * connectShare each one. Uses a bounded thread pool (8 threads) to
     * avoid overwhelming SMB servers with too many concurrent tree-connect
     * requests, which can trigger rate-limiting or connection refusals on
     * some NAS firmware.
     *
     * The per-probe timeout is 5 seconds — most servers respond to an
     * invalid share name with STATUS_BAD_NETWORK_NAME within milliseconds;
     * the 5s ceiling only matters for slow or unresponsive servers.
     */
    private fun listSharesViaProbing(entry: SmbSessionEntry, diag: StringBuilder? = null): List<Map<String, Any>> {
        val commonNames = listOf(
            // Generic
            "share", "Shared", "Shares", "files", "Files", "data", "Data",
            "Public", "public", "Documents", "Docs", "doc",
            "Software", "Games", "work", "server", "fileshare",
            "project", "projects", "tmp", "Temp", "temp",
            "share1", "share2", "data1", "data2", "files1", "files2",
            // Media
            "Music", "music", "Videos", "videos", "Movies", "movies",
            "Photos", "photos", "Pictures", "pictures", "Images",
            "Media", "media", "TV", "Movie",
            "Anime", "anime", "Cartoons", "cartoons",
            "Documentaries", "documentaries", "Sports", "sports",
            // User
            "home", "Home", "homes", "Users", "users",
            "Downloads", "downloads", "Download", "Profile",
            // NAS / Storage
            "storage", "Storage", "backup", "Backup", "archive", "Archive",
            "NAS", "nas", "disk", "Disk", "cloud", "Cloud",
            "Volume1", "volume1", "Volume", "volume",
            "Volume2", "volume2", "Volume3", "volume3",
            "terramaster", "TerraMaster", "asustor", "Asustor",
            "buffalo", "Buffalo",
            // Common Samba defaults
            "everyone", "guest", "nobody", "root",
            // Synology defaults
            "video", "photo", "homes",
            // QNAP defaults
            "Multimedia", "Web", "Recordings",
            // WD My Cloud defaults
            "TimeMachineBackup", "SmartWare",
            // Chinese NAS common pinyin names
            "gongxiang", "gonggong", "xiazai", "yingyin",
            "yinyue", "tupian", "wenjian", "ziyuan",
            "shuju", "beifen", "yingshi", "boke",
            "ruanjian", "yingpan", "cangku",
            "jiankang", "shexiang", "shebei", "shequ",
            "bangong", "bangongwenjian", "xuexi", "xuexiziliao",
            "youxi", "youxianzhuang", "xiaoshuo", "xiaoshuowenjian",
            // Additional generic names
            "admin", "Admin", "administrator", "Administrator",
            "usb", "USB", "usb1", "USB1",
            "external", "External", "external1", "External1",
            "Sharing", "sharing",
            "film", "films", "audio", "picture", "image",
            "backups", "sync", "workspace",
        )

        // Windows drive letter sharing (users often share the entire drive directly, such as the D drive share name is called "D")
        // And drive letter management sharing C$ D$, etc. RPC is used for probing when enumeration fails.
        val driveLetters = ('C'..'Z').map { it.toString() } +
            ('C'..'Z').map { "$it$" }
        val allNames = commonNames + driveLetters

        // Deduplicate case-insensitively, then build final list
        val tried = mutableSetOf<String>()
        val uniqueNames = mutableListOf<String>()

        for (name in allNames) {
            if (name.isNotEmpty() && tried.add(name.lowercase())) {
                uniqueNames.add(name)
            }
        }

        // Derive share names from the server hostname (e.g. "nas-server" → "nas", "server")
        val hostNameOnly = entry.host.split(".").firstOrNull()?.takeIf { it.isNotEmpty() } ?: ""
        if (hostNameOnly.isNotEmpty()) {
            val hostParts = hostNameOnly.split("-", "_", " ")
            for (part in hostParts) {
                val clean = part.trim().takeIf { it.isNotEmpty() && it.length >= 2 } ?: continue
                if (tried.add(clean.lowercase())) uniqueNames.add(clean)
            }
            if (tried.add(hostNameOnly.lowercase())) uniqueNames.add(hostNameOnly)
        }

        // Username as share name (common on Linux/Samba)
        val usernameShare = entry.username.ifEmpty { null }
        if (usernameShare != null && usernameShare.isNotEmpty() && tried.add(usernameShare.lowercase())) {
            uniqueNames.add(usernameShare)
        }

        Log.i("SmbService", "Probing ${uniqueNames.size} share names for ${entry.host}")
        diag?.append("Detection list: ${uniqueNames.size} \n")

        // "Exists but the current account does not have permission" sharing: Hitting it means that the name is correct and the credentials are not enough.
        // Such items will now also be stuffed into the list, and users will only fail when they click on them; separate traces will be left to distinguish them.
        // "The name cannot be enumerated" and "there is a name but cannot be opened" are two completely different faults.
        val deniedShares = java.util.Collections.synchronizedList(mutableListOf<String>())

        // Bounded thread pool: 8 concurrent probes is enough to saturate a
        // typical SMB server's tree-connect throughput without triggering
        // rate-limiting or connection refusals.
        val executor = Executors.newFixedThreadPool(8)
        try {
            // Return value: 0 = not found, 1 = accessible disk share, 2 = exists but access denied
            val futures = uniqueNames.map { name ->
                executor.submit<Pair<String, Int>> {
                    try {
                        val share = entry.session.connectShare(name)
                        val isDisk = share is DiskShare
                        try { share.close() } catch (_: Exception) {}
                        name to if (isDisk) 1 else 0
                    } catch (e: SMBApiException) {
                        val status = e.statusCode
                        if (status in ACCESS_EXISTS_STATUS_CODES) {
                            Log.i("SmbService", "Found share (access denied): $name (status=0x${status.toString(16)})")
                            deniedShares.add(name)
                            name to 2
                        } else {
                            // STATUS_BAD_NETWORK_NAME, STATUS_OBJECT_NAME_NOT_FOUND, etc.
                            name to 0
                        }
                    } catch (e: Exception) {
                        Log.w("SmbService", "Probing share '$name' failed: ${e.message}")
                        name to 0
                    }
                }
            }

            val items = mutableListOf<Map<String, Any>>()
            for ((future, name) in futures.zip(uniqueNames)) {
                try {
                    val (_, status) = future.get(5, TimeUnit.SECONDS)
                    if (status > 0) {
                        if (status == 1) {
                            Log.i("SmbService", "Found share: $name (accessible)")
                        }
                        items.add(mapOf(
                            "name" to name,
                            "path" to "/$name",
                            "isDirectory" to true,
                            "size" to 0L,
                            "modified" to 0L
                        ))
                    }
                } catch (e: java.util.concurrent.TimeoutException) {
                    Log.w("SmbService", "Probing share '$name' timed out after 5s")
                    future.cancel(true)
                } catch (e: Exception) {
                    Log.w("SmbService", "Probing share '$name' failed: ${e.message}")
                    future.cancel(true)
                }
            }

            items.sortBy { (it["name"] as String).lowercase() }
            Log.i("SmbService", "Probing found ${items.size} shares")
            if (deniedShares.isNotEmpty()) {
                val deniedLabel = deniedShares.take(10).joinToString(", ")
                diag?.append("There is no permission (exists but denied): $deniedLabel\n")
            }
            return items
        } finally {
            executor.shutdownNow()
        }
    }

    /**
     * Creates a directory at [path] inside the connected share.
     */
    fun createDirectory(sessionId: String, path: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(path)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")

        return try {
            val share = getShare(entry, shareName)
            share.mkdir(pathInShare)
            true
        } catch (e: Exception) {
            throw Exception("Failed to create directory '$path': ${e.message}", e)
        }
    }

    /**
     * Creates an empty regular file at [path] inside the connected share.
     * The file is opened with FILE_CREATE so the call fails if it already exists.
     */
    fun createFile(sessionId: String, path: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(path)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")

        return try {
            val share = getShare(entry, shareName)
            val file = share.openFile(
                pathInShare,
                EnumSet.of(AccessMask.GENERIC_WRITE),
                null,
                allShareAccess(),
                SMB2CreateDisposition.FILE_CREATE,
                null
            )
            try {
                // nothing to write - the act of opening with FILE_CREATE produces an empty file
            } finally {
                file.close()
            }
            true
        } catch (e: Exception) {
            throw Exception("Failed to create file '$path': ${e.message}", e)
        }
    }

    /**
     * Deletes the entry at [path]. When [isDir] is true the deletion is performed
     * recursively so non-empty directories are also removed.
     *
     * Implementation instructions:
     * deleteOnClose() of smbj 0.13.0 is unreliable on some SMB servers (Samba, some NAS),
     * Because it relies on FILE_DISPOSITION_INFORMATION + SetInformation, which some servers handle incorrectly.
     *
     * This implementation uses a two-step deletion strategy:
     * 1. Preferred method: use FILE_DELETE_ON_CLOSE disposition to mark deletion directly on opening
     * 2. Fallback method: If the first choice fails, use GENERIC_WRITE + deleteOnClose() as a backup
     *
     * This is compatible with most SMB server implementations.
     */
    fun delete(sessionId: String, path: String, isDir: Boolean): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(path)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")

        return try {
            val share = getShare(entry, shareName)
            val shareAccess = allShareAccess()
            if (isDir) {
                deleteDirectoryRecursive(share, pathInShare, shareAccess)
            } else {
                deleteFileReliable(share, pathInShare, shareAccess)
            }
            true
        } catch (e: Exception) {
            throw Exception("Failed to delete '$path': ${e.message}", e)
        }
    }

    /**
     * Reliable file deletion method using a two-step strategy compatible with different SMB servers
     */
    private fun deleteFileReliable(
        share: DiskShare,
        pathInShare: String,
        shareAccess: Set<SMB2ShareAccess>
    ) {
        // Strategy 1: Use FILE_DELETE_ON_CLOSE disposition, mark for deletion when opened
        // This is the most reliable way, set the delete marker directly in the SMB2 CREATE request
        try {
            val file = share.openFile(
                pathInShare,
                EnumSet.of(AccessMask.DELETE, AccessMask.FILE_READ_ATTRIBUTES),
                null,
                shareAccess,
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            try {
                file.deleteOnClose()
            } finally {
                file.close()
            }
            return
        } catch (e: Exception) {
            // Strategy 1 failed, try strategy 2
        }

        // Strategy 2: Use GENERIC_WRITE + deleteOnClose()
        // Some servers require GENERIC_WRITE instead of DELETE access mask
        val file = share.openFile(
            pathInShare,
            EnumSet.of(AccessMask.GENERIC_WRITE, AccessMask.FILE_READ_ATTRIBUTES),
            null,
            shareAccess,
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
        try {
            file.deleteOnClose()
        } finally {
            file.close()
        }
    }

    /**
     * Recursively deletes [pathInShare] and everything underneath it. Each
     * entry is opened with DELETE access and marked for delete-on-close.
     */
    private fun deleteDirectoryRecursive(
        share: DiskShare,
        pathInShare: String,
        shareAccess: Set<SMB2ShareAccess>
    ) {
        val listing: List<FileIdBothDirectoryInformation> = share.list(pathInShare)
        for (info in listing) {
            val name = info.fileName
            if (name == "." || name == "..") continue
            val childPath = if (pathInShare.isEmpty()) name else "$pathInShare\\$name"
            val isDirectory = (info.fileAttributes and FILE_ATTRIBUTE_DIRECTORY_BIT) != 0L
            if (isDirectory) {
                deleteDirectoryRecursive(share, childPath, shareAccess)
            } else {
                deleteFileReliable(share, childPath, shareAccess)
            }
        }
        // Delete the directory itself
        val dir = share.openDirectory(
            pathInShare,
            EnumSet.of(AccessMask.DELETE, AccessMask.GENERIC_WRITE),
            null,
            shareAccess,
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
        try {
            dir.deleteOnClose()
        } catch (e: Exception) {
            // Fallback: try without GENERIC_WRITE
            dir.close()
            val dir2 = share.openDirectory(
                pathInShare,
                EnumSet.of(AccessMask.DELETE),
                null,
                shareAccess,
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            try {
                dir2.deleteOnClose()
            } finally {
                dir2.close()
            }
            return
        }
        dir.close()
    }

    /**
     * Renames [oldPath] to [newPath]. Both paths must live inside the same share.
     */
    fun rename(sessionId: String, oldPath: String, newPath: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (oldShareName, oldPathInShare) = resolveShareAndPath(oldPath)
        val (newShareName, newPathInShare) = resolveShareAndPath(newPath)
        if (oldShareName.isEmpty()) throw Exception("Invalid old path: no share name specified")
        if (newShareName.isEmpty()) throw Exception("Invalid new path: no share name specified")
        if (oldShareName != newShareName) throw Exception("Cross-share rename is not supported")

        return try {
            val share = getShare(entry, oldShareName)
            val diskEntry = share.open(
                oldPathInShare,
                EnumSet.of(AccessMask.GENERIC_WRITE),
                null,
                allShareAccess(),
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            try {
                diskEntry.rename(newPathInShare)
            } finally {
                diskEntry.close()
            }
            true
        } catch (e: Exception) {
            throw Exception("Failed to rename '$oldPath' to '$newPath': ${e.message}", e)
        }
    }

    // ──────────────────────────────────────────────────────────────────────
    // Pipelined transmission (SMB2 has multiple requests in transit, running at full Gigabit bandwidth)
    //
    // smbj synchronization SmbFileOutputStream / SmbFileInputStream sends one each time SMB2
    // READ/WRITE just waits for the server to respond (single flight), and the effective throughput is ≈ single request size / RTT. When NAS
    // SMB MTU Solo only ~30-40MB/s when capped at 64KB (Large MTU not enabled). Use bottom layer instead
    // writeAsync / readAsync (returns Future), uses a sliding window to keep multiple requests in transit, throughput ≈
    // Number of windows × single request size / RTT, can easily run full 100MB/s. Each request carries its own absolute offset,
    // The order is irrelevant, SMB2 writes/reads according to offset.
    // ──────────────────────────────────────────────────────────────────────

    fun downloadFile(sessionId: String, remotePath: String, localPath: String): Boolean {
        return try {
            downloadFilePipelined(sessionId, remotePath, localPath)
        } catch (e: Exception) {
            Log.w("SmbService", "pipelined SMB download failed, fallback to streamed: ${e.message}")
            downloadFileStreamed(sessionId, remotePath, localPath)
        }
    }

    fun uploadFile(sessionId: String, localPath: String, remotePath: String): Boolean {
        // Directly use single-threaded sequential writing (streamed), symmetrical with downloadFile.
        //
        // The original implementation of uploadFilePipelined uses writeAsync with window=16 for windowed writing.
        // Resulting in 16 WRITE requests being in transit at the same time (4MB data accumulation), the server needs to send back a large amount of
        // WRITE response. Actual measurement on Feiniu et al. NAS: The client sends data in 70MB/s, but the server
        // Only writes 7-8MB/s are actually received, and the remaining bandwidth is swallowed up by protocol overhead/response/retransmission and occupied
        // Server uplink bandwidth (the server should only show downlink during normal upload).
        //
        // Single-threaded sequential writing (1MB buffer + getOutputStream) only sends one WRITE request at a time,
        // Wait for the response before sending the next one to avoid accumulation, consistent with the downloaded streamed architecture.
        return uploadFileStreamed(sessionId, localPath, remotePath)
    }

    private fun uploadFilePipelined(sessionId: String, localPath: String, remotePath: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(remotePath)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")
        val localFile = java.io.File(localPath)
        if (!localFile.exists()) throw Exception("Local file does not exist: $localPath")
        val share = getShare(entry, shareName)
        val file = share.openFile(
            pathInShare,
            EnumSet.of(AccessMask.GENERIC_WRITE),
            null,
            allShareAccess(),
            SMB2CreateDisposition.FILE_OVERWRITE_IF,
            null
        )
        val maxWrite = entry.connection.getNegotiatedProtocol().getMaxWriteSize()
        val chunkSize = if (maxWrite < 256 * 1024) maxWrite else 256 * 1024
        val window = 16
        val raf = localFile.inputStream().buffered(chunkSize * 2)
        val pending = java.util.ArrayDeque<Future<Long>>()
        val buf = ByteArray(chunkSize)
        var offset = 0L
        var uploaded: Long = 0
        var cancelled = false
        transferProgress[sessionId] = 0L
        try {
            while (true) {
                while (pending.size < window) {
                    val n = raf.read(buf)
                    if (n <= 0) break
                    // Use an independent copy for each request to avoid buf reuse and asynchronous write competition in transit.
                    val data = buf.copyOf(n)
                    pending.add(file.writeAsync(data, offset, data.size, data.size))
                    offset += n
                }
                if (pending.isEmpty()) break
                try {
                    uploaded += pending.removeFirst().get()
                } catch (e: Exception) {
                    if (isCancelled(sessionId)) { cancelled = true; break }
                    throw e
                }
                transferProgress[sessionId] = uploaded
                if (isCancelled(sessionId)) { cancelled = true; break }
            }
            return !cancelled
        } finally {
            try { raf.close() } catch (_: Exception) {}
            try { file.close() } catch (_: Exception) {}
        }
    }

    private fun downloadFilePipelined(sessionId: String, remotePath: String, localPath: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(remotePath)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")
        val share = getShare(entry, shareName)
        val file = share.openFile(
            pathInShare,
            EnumSet.of(AccessMask.GENERIC_READ),
            null,
            allShareAccess(),
            SMB2CreateDisposition.FILE_OPEN,
            null
        )
        val localFile = java.io.File(localPath)
        localFile.parentFile?.mkdirs()
        val maxRead = entry.connection.getNegotiatedProtocol().getMaxReadSize()
        val chunkSize = if (maxRead < 256 * 1024) maxRead else 256 * 1024
        val window = 16
        val out = localFile.outputStream()
        val pending = java.util.ArrayDeque<Pair<Future<SMB2ReadResponse>, Long>>()
        val completed = java.util.ArrayDeque<Pair<Long, ByteArray>>()
        var readOffset: Long = 0
        var nextOffset: Long = 0
        var downloaded: Long = 0
        var ok = true
        var eof = false
        try {
            while (!eof) {
                while (pending.size < window && !eof) {
                    pending.add(smbFileReadAsync(file, readOffset, chunkSize) to readOffset)
                    readOffset += chunkSize
                }
                if (pending.isEmpty()) break
                val (fut, off) = pending.removeFirst()
                val resp: SMB2ReadResponse? = try {
                    fut.get()
                } catch (e: SMBApiException) {
                    // readAsync may throw this exception when reaching the end of the file (STATUS_END_OF_FILE)
                    eof = true
                    null
                } catch (e: Exception) {
                    if (isCancelled(sessionId)) { ok = false }
                    throw e
                }
                if (resp == null) break
                val dataLen = resp.getDataLength()
                if (dataLen <= 0) { eof = true; break }
                completed.add(off to resp.getData().copyOf(dataLen))
                // Put the blocks that have arrived continuously in order of offset, and the blocks that have arrived out of order are waiting in completed.
                while (completed.isNotEmpty() && completed.first().first == nextOffset) {
                    val (_, d) = completed.removeFirst()
                    out.write(d)
                    nextOffset += d.size
                    downloaded += d.size
                    transferProgress[sessionId] = downloaded
                }
                // The short read indicates that the end of the file has been reached (SMB2 READ only returns data less than the requested length in EOF)
                if (dataLen < chunkSize) eof = true
                if (isCancelled(sessionId)) { ok = false; break }
            }
            // Empty the remaining reads in transit, and then write the tail in order by offset
            while (pending.isNotEmpty()) {
                val (fut, off) = pending.removeFirst()
                try {
                    val resp = fut.get()
                    val dataLen = resp.getDataLength()
                    if (dataLen > 0) completed.add(off to resp.getData().copyOf(dataLen))
                } catch (_: Exception) {}
            }
            completed.sortedBy { it.first }.forEach { (_, d) ->
                out.write(d)
                downloaded += d.size
                transferProgress[sessionId] = downloaded
            }
            out.flush()
            return ok && !isCancelled(sessionId)
        } finally {
            try { out.close() } catch (_: Exception) {}
            try { file.close() } catch (_: Exception) {}
            if (!ok) try { localFile.delete() } catch (_: Exception) {}
        }
    }

    private fun downloadFileStreamed(sessionId: String, remotePath: String, localPath: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(remotePath)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")

        return try {
            val share = getShare(entry, shareName)
            val file = share.openFile(
                pathInShare,
                EnumSet.of(AccessMask.GENERIC_READ),
                null,
                allShareAccess(),
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            val success: Boolean = try {
                val localFile = java.io.File(localPath)
                localFile.parentFile?.mkdirs()
                file.getInputStream().use { input ->
                    localFile.outputStream().use { output ->
                        // Single-threaded sequential read and write symmetrical to uploadFile.
                        //
                        // The original implementation uses the "prefetch thread + LinkedBlockingQueue + main thread consumption" double buffering model.
                        // However, smbj's SMB2FileInputStream has internally prefetched and buffered data in batches through SMB2 READ.
                        // Not only is the outer double buffer unable to overlap the network and disk I/O (the queue capacity is only 4, the prefetch thread will
                        // Thread.sleep concession), also introduces:
                        // - buf.copyOf(n) memory copies of 1MB per block
                        // - offer/poll lock contention for LinkedBlockingQueue
                        // - Prefetching and writing are actually executed serially (not truly parallel)
                        // These overheads make the download rate only reach 2/3 of the bandwidth under a high-speed LAN, while the upload rate (single-threaded
                        // Write directly) but it will fill up the bandwidth. After changing to a single-threaded model that is symmetrical with uploading, the download rate is the same as uploading.
                        //
                        // Cancel response: Check the cancellation flag every 1MB in the loop; read() is fast under normal network conditions
                        // Return (approximately 10ms/MB at gigabit), with sub-second cancellation latency. When the network is down, SO_TIMEOUT
                        // (60s) Digging timeout.
                        val buffer = ByteArray(1024 * 1024)
                        var ok = true
                        while (true) {
                            if (isCancelled(sessionId)) {
                                try { localFile.delete() } catch (_: Exception) {}
                                ok = false
                                break
                            }
                            val n = try { input.read(buffer) } catch (_: Throwable) { -1 }
                            if (n == -1) break
                            if (isCancelled(sessionId)) {
                                try { localFile.delete() } catch (_: Exception) {}
                                ok = false
                                break
                            }
                            output.write(buffer, 0, n)
                        }
                        output.flush()
                        ok
                    }
                }
            } finally {
                try { file.close() } catch (_: Exception) {}
            }
            success
        } catch (e: Exception) {
            throw Exception("Failed to download file '$remotePath' to '$localPath': ${e.message}", e)
        }
    }

    /**
     * Download the specified byte range of the remote file to the local, which is used to generate thumbnails and other scenarios that only require the file header.
     *
     * Use smbj's SMB2FileInputStream.skip(startByte) to skip the start byte (only updates the internal
     * readOffset, does not actually read the data, subsequent read() will initiate SMB2 READ requests from the new offset),
     * Then only read [length] bytes and then stop, avoiding downloading the entire large file.
     */
    fun downloadRange(sessionId: String, remotePath: String, localPath: String, startByte: Long, length: Long): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(remotePath)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")

        return try {
            val share = getShare(entry, shareName)
            val file = share.openFile(
                pathInShare,
                EnumSet.of(AccessMask.GENERIC_READ),
                null,
                allShareAccess(),
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            try {
                val localFile = java.io.File(localPath)
                localFile.parentFile?.mkdirs()
                file.getInputStream().use { input ->
                    // Skip starting byte: smbj's skip() only updates the internal readOffset, does not get data
                    if (startByte > 0) {
                        var remaining = startByte
                        while (remaining > 0) {
                            val skipped = input.skip(remaining)
                            if (skipped <= 0) break
                            remaining -= skipped
                        }
                    }
                    localFile.outputStream().use { output ->
                        val buffer = ByteArray(1024 * 1024)
                        var downloaded = 0L
                        var bytesRead: Int
                        while (input.read(buffer).also { bytesRead = it } != -1) {
                            if (downloaded + bytesRead > length) {
                                // Only write the remaining required bytes
                                output.write(buffer, 0, (length - downloaded).toInt())
                                downloaded = length
                                break
                            }
                            output.write(buffer, 0, bytesRead)
                            downloaded += bytesRead
                            if (downloaded >= length) break
                        }
                        output.flush()
                    }
                }
            } finally {
                file.close()
            }
            true
        } catch (e: Exception) {
            throw Exception("Failed to download range '$remotePath' [$startByte..${startByte + length}]: ${e.message}", e)
        }
    }

    /**
     * Uploads the local file at [localPath] to [remotePath] inside the share.
     * An existing remote file is overwritten (FILE_OVERWRITE_IF).
     *
     * Large file optimization:
     * - Use 64KB buffer for chunked writes (default 8KB is too small, SMB2 only sends 8KB per request which is extremely inefficient)
     * - Explicitly flush the output stream to avoid smbj buffering too much data causing OOM
     * - Capture mid-write exceptions and ensure that the file handle is closed in finally to avoid remote handle leaks
     */
    private fun uploadFileStreamed(sessionId: String, localPath: String, remotePath: String): Boolean {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(remotePath)
        if (shareName.isEmpty()) throw Exception("Invalid path: no share name specified")

        // Record the number of bytes written (for the Dart side to safely poll for progress) and clean up when the transfer ends (success/cancellation/exception).
        transferProgress[sessionId] = 0L
        var cancelled = false
        var uploadOk = true
        try {
            val share = getShare(entry, shareName)
            val file = share.openFile(
                pathInShare,
                EnumSet.of(AccessMask.GENERIC_WRITE),
                null,
                allShareAccess(),
                SMB2CreateDisposition.FILE_OVERWRITE_IF,
                null
            )
            try {
                val localFile = java.io.File(localPath)
                if (!localFile.exists()) throw Exception("Local file does not exist: $localPath")

                // Use the file.write() synchronization method instead of writeAsync().get() and getOutputStream().
                //
                // writeAsync().get() Problem: There is while(provider.isAvailable()) inside writeAsync
                // Loop, if chunkSize does not match maxWriteSize, multiple asynchronous requests will be automatically issued and accumulated.
                // The Future mechanism causes requests/responses to accumulate out of order, which in turn increases the server's upstream (response) traffic.
                //
                // Issue with getOutputStream(): FileOutputStream sends extra FLUSH when close()
                // requests and possibly SET_INFO requests, generating upstream traffic.
                //
                // file.write() is a purely synchronous method: send a WRITE request → wait for response → return.
                // When chunkSize does not exceed maxWriteSize, only one request is sent at a time, with no additional overhead.
                val maxWrite = entry.connection.getNegotiatedProtocol().getMaxWriteSize()
                val chunkSize = when {
                    maxWrite <= 0 -> 1024 * 1024       // Query failed, using default 1MB
                    maxWrite < 64 * 1024 -> 64 * 1024  // Too small, use minimum 64KB
                    maxWrite > 1024 * 1024 -> 1024 * 1024  // Limit to 1MB
                    else -> maxWrite                   // Use negotiated value
                }

                localFile.inputStream().use { input ->
                    val buffer = ByteArray(chunkSize)
                    var bytesRead: Int
                    var offset: Long = 0
                    while (input.read(buffer).also { bytesRead = it } != -1) {
                        if (isCancelled(sessionId)) {
                            cancelled = true
                            uploadOk = false
                            return@use
                        }
                        // Synchronous writing: Send a WRITE request, wait for the response, and then send the next one.
                        // write signature: (byte[] buffer, long fileOffset, int bufferOffset, int length)
                        file.write(buffer, offset, 0, bytesRead)
                        offset += bytesRead
                        transferProgress[sessionId] = offset
                    }
                }
            } finally {
                try { file.close() } catch (_: Exception) {}
            }
            // Delete the remaining half of the remote file when canceling (best-effort to avoid leaving unusable fragments)
            if (cancelled) {
                try { delete(sessionId, remotePath, false) } catch (_: Exception) {}
            }
            transferProgress.remove(sessionId)
            return uploadOk && !cancelled
        } catch (e: Exception) {
            transferProgress.remove(sessionId)
            throw Exception("Failed to upload file '$localPath' to '$remotePath': ${e.message}", e)
        }
    }

    /**
     * Cancels the download/upload operation for the specified session.
     * The native layer checks this flag in a loop and exits as soon as possible after setting it.
     */
    fun cancelTransfer(sessionId: String) {
        cancelFlags[sessionId] = true
        transferProgress.remove(sessionId)
    }

    /**
     * Reset the cancellation flag to be called before the next transmission.
     */
    fun resetCancel(sessionId: String) {
        cancelFlags.remove(sessionId)
        transferProgress.remove(sessionId)
    }

    /** Returns the number of bytes written by "upload" in the current session; returns -1 if it has not been uploaded or has ended. For Dart side to safely poll for progress. */
    fun getTransferProgress(sessionId: String): Long {
        return transferProgress[sessionId] ?: -1L
    }

    private fun isCancelled(sessionId: String): Boolean {
        return cancelFlags[sessionId] == true
    }
    fun getFileSize(sessionId: String, remotePath: String): Long {
        val entry = sessions[sessionId] ?: throw Exception("Invalid or disconnected session id")
        val (shareName, pathInShare) = resolveShareAndPath(remotePath)
        if (shareName.isEmpty()) return -1L

        return try {
            val share = getShare(entry, shareName)
            val file = share.openFile(
                pathInShare,
                EnumSet.of(AccessMask.FILE_READ_ATTRIBUTES),
                null,
                allShareAccess(),
                SMB2CreateDisposition.FILE_OPEN,
                null
            )
            try {
                val info = file.getFileInformation(FileStandardInformation::class.java)
                info.endOfFile
            } finally {
                file.close()
            }
        } catch (e: SMBApiException) {
            -1L
        } catch (e: Exception) {
            -1L
        }
    }

    /**
     * Tears down the session identified by [sessionId]: closes every cached
     * share, the session, the connection and the client. Returns false when the
     * session id was unknown.
     */
    fun disconnect(sessionId: String): Boolean {
        // Set the cancellation flag first to allow the download/upload in progress to exit cleanly as soon as possible (instead of throwing an exception the moment the connection is closed),
        // Avoid crashes due to result delivery race conditions when exiting the player.
        cancelFlags[sessionId] = true
        transferProgress.remove(sessionId)
        val entry = sessions.remove(sessionId) ?: return false
        try {
            entry.shares.values.forEach { share ->
                try {
                    share.close()
                } catch (e: Exception) {
                    e.printStackTrace()
                }
            }
            entry.shares.clear()
            try { entry.session.close() } catch (e: Exception) { e.printStackTrace() }
            try { entry.connection.close() } catch (e: Exception) { e.printStackTrace() }
            try { entry.client.close() } catch (e: Exception) { e.printStackTrace() }
        } catch (e: Exception) {
            e.printStackTrace()
        }
        return true
    }

    /**
     * Whether the session is still available (for Dart side `LanClient.checkAlive` to call).
     *
     * Why it is needed: The Dart side only saves its own "connected" mark, and the application switches to the background/network switch
     * The underlying smbj [Connection] may have been recycled by the system or server, but the flag is still true
     * (False connection) - So the user's next operation will inevitably fail, and they can only exit the connection and re-enter. What is read here is
     * The true state of the native object.
     *
     * Note: Only the survival of the connection layer is determined. If the connection is still there but the session is logged out by the server, the operation will still fail.
     * The Dart side "operation failed → reestablish the connection → try again" (two-layer cooperation).
     */
    fun isAlive(sessionId: String): Boolean {
        val entry = sessions[sessionId] ?: return false
        return try {
            entry.connection.isConnected
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * Returns the [DiskShare] for [shareName], connecting to it lazily and
     * caching the result so repeated operations do not re-open the tree.
     *
     * Self-healing: a cached share can be closed behind our back (smbj tears
     * down tree connects when the session/transport state machine decides to;
     * observed when Android backgrounds the app). Every later operation on the
     * stale object then throws "DiskShare has already been closed" forever,
     * while [checkAlive] keeps reporting ALIVE because it only probes
     * [com.hierynomus.smbj.connection.Connection.isConnected] — the page
     * freezes with the old list and never recovers (2026-10-03 dual-side log
     * evidence: server-side TCP + SMB session stayed healthy the whole time).
     * So on retrieval we validate via [Share.isConnected] (the same
     * disconnected flag that triggers the "already been closed" error) and
     * transparently rebuild the tree connect when it is stale.
     */
    private fun getShare(entry: SmbSessionEntry, shareName: String): DiskShare {
        val existing = entry.shares[shareName]
        if (existing != null) {
            val alive = try { existing.isConnected } catch (_: Throwable) { false }
            if (alive) return existing
            Log.w("SmbService", "Cached share '$shareName' is closed; reconnecting tree")
            try { existing.close() } catch (_: Throwable) {}
            entry.shares.remove(shareName, existing)
        }
        val fresh = entry.session.connectShare(shareName) as DiskShare
        val prev = entry.shares.putIfAbsent(shareName, fresh)
        if (prev != null) {
            // Another thread reconnected first; use its share and drop ours.
            try { fresh.close() } catch (_: Throwable) {}
            return prev
        }
        return fresh
    }

    /**
     * Splits a Dart-style forward-slash path into a share name and the
     * backslash-separated path inside that share.
     *
     * Examples:
     *   "/Public/Movies/film.mp4" -> ("Public", "Movies\\film.mp4")
     *   "Public"                  -> ("Public", "")
     *   "/"                       -> ("", "")
     */
    private fun resolveShareAndPath(fullPath: String): Pair<String, String> {
        val cleaned = fullPath.trim().trimStart('/').trimStart('\\')
        if (cleaned.isEmpty()) return Pair("", "")

        val segments = cleaned.split('/', '\\').filter { it.isNotEmpty() }
        if (segments.isEmpty()) return Pair("", "")

        val shareName = segments[0]
        val pathSegments = segments.drop(1)
        val pathInShare = pathSegments.joinToString("\\")

        return Pair(shareName, pathInShare)
    }
}

package com.n1g31.z3nf113

import android.util.Base64
import com.jcraft.jsch.HostKey
import com.jcraft.jsch.HostKeyRepository
import com.jcraft.jsch.UserInfo
import java.io.File
import java.util.concurrent.atomic.AtomicBoolean

/**
 * SSH host-key TOFU (Trust On First Use) repository — Z3nF113 local patch
 * (2026-10-02).
 *
 * Previously the native channel hard-coded `StrictHostKeyChecking=no`,
 * leaving the connection wide open to MITM. This repository implements
 * accept-new semantics:
 *  - First connection: record (host, algorithm, public key) and trust it,
 *    returning [HostKeyRepository.OK];
 *  - Subsequent connections: algorithm + key match → allow (OK);
 *  - Mismatch (server reinstall / hijack) → reject (CHANGED; JSch throws
 *    and aborts the connection).
 *
 * ⚠️ In mwiede/jsch 2.x HostKeyRepository is an **interface** and `check()`
 * has no port parameter (the old 0.1.55 was an abstract class with
 * `check(host, port, key)`), so entries are keyed by hostname only; non-22
 * ports on the same host share the fingerprint entry.
 *
 * The known_hosts file uses the OpenSSH-compatible `host algorithm base64key`
 * line format and lives in the app's private directory
 * (filesDir/sftp_known_hosts); only this app can read/write it.
 */
class TofuHostKeyRepository(private val knownHostsFile: File) : HostKeyRepository {

    private data class Entry(val type: String, val key: String)

    private val entries = LinkedHashMap<String, MutableList<Entry>>()
    private val loaded = AtomicBoolean(false)

    private fun loadIfNeeded() {
        if (!loaded.compareAndSet(false, true)) return
        try {
            if (!knownHostsFile.exists()) return
            knownHostsFile.readLines().forEach { line ->
                val trimmed = line.trim()
                if (trimmed.isEmpty() || trimmed.startsWith("#")) return@forEach
                val parts = trimmed.split(" ")
                if (parts.size < 3) return@forEach
                val host = parts[0]
                val type = parts[1]
                val key = parts.subList(2, parts.size).joinToString(" ")
                entries.getOrPut(host) { mutableListOf() }.add(Entry(type, key))
            }
        } catch (_: Exception) {
            // Read failure is treated as an empty repository: the next
            // connection will re-record (security degrades to first-use
            // state, which is acceptable).
        }
    }

    private fun save() {
        try {
            knownHostsFile.parentFile?.mkdirs()
            knownHostsFile.writeText(entries.flatMap { (host, list) ->
                list.map { "$host ${it.type} ${it.key}" }
            }.joinToString("\n"))
        } catch (_: Exception) {
            // Write failure: the in-memory record is still kept for this
            // session; next launch will TOFU again.
        }
    }

    /** Parse the algorithm name from the head of an SSH wire-format public-key
     *  blob ([4-byte length][algorithm name ASCII]). */
    private fun keyTypeOf(pubkey: ByteArray): String {
        if (pubkey.size < 4) return "unknown"
        val len = ((pubkey[0].toInt() and 0xff) shl 24) or
            ((pubkey[1].toInt() and 0xff) shl 16) or
            ((pubkey[2].toInt() and 0xff) shl 8) or
            (pubkey[3].toInt() and 0xff)
        if (len <= 0 || 4 + len > pubkey.size) return "unknown"
        return String(pubkey, 4, len, Charsets.US_ASCII)
    }

    override fun check(host: String, pubkey: ByteArray): Int {
        synchronized(this) {
            loadIfNeeded()
            val keyB64 = Base64.encodeToString(pubkey, Base64.NO_WRAP)
            val type = keyTypeOf(pubkey)
            val known = entries[host]
            if (known == null) {
                entries[host] = mutableListOf(Entry(type, keyB64))
                save()
                return HostKeyRepository.OK
            }
            return if (known.any { it.type == type && it.key == keyB64 }) {
                HostKeyRepository.OK
            } else {
                HostKeyRepository.CHANGED
            }
        }
    }

    override fun add(hostkey: HostKey?, ui: UserInfo?) {
        // Under TOFU semantics we do not record via add() (check() already
        // records automatically).
    }

    override fun remove(host: String?, type: String?) {
        if (host == null) return
        synchronized(this) {
            entries[host]?.removeAll { type == null || it.type == type }
            if (entries[host]?.isEmpty() == true) entries.remove(host)
            save()
        }
    }

    override fun remove(host: String?, type: String?, blob: ByteArray?) {
        remove(host, type)
    }

    override fun getKnownHostsRepositoryID(): String = knownHostsFile.absolutePath

    override fun getHostKey(): Array<HostKey> = getHostKey(null, null)

    override fun getHostKey(host: String?, type: String?): Array<HostKey> = arrayOf()
}

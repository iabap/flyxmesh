package io.flyxmesh.android.core

import org.junit.After
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.ByteArrayInputStream
import java.io.File
import java.security.MessageDigest
import java.util.concurrent.CancellationException

class UpdatePackageTest {
    @get:Rule val files = TemporaryFolder()

    private val data = ByteArray(150_000) { it.toByte() }
    private val info = AppUpdateInfo(
        version = "v2.0.0", versionCode = 20, releaseUrl = UpdateManifestParser.DEFAULT_RELEASES_PAGE,
        downloadUrl = "https://github.com/test/release.apk", assetName = ".",
        size = data.size.toLong(),
        sha256 = MessageDigest.getInstance("SHA-256").digest(data).joinToString("") { "%02x".format(it) }
    )

    @After
    fun noPartialFiles() {
        assertTrue(files.root.listFiles().orEmpty().none { it.extension == "part" })
    }

    private fun receive(
        item: AppUpdateInfo = info,
        length: Long = item.size,
        input: ByteArray = data,
        transfer: HttpCancellation = HttpCancellation(),
        progress: (Long, Long, Boolean) -> Unit = { _, _, _ -> },
        inspect: (File) -> Unit = {}
    ) = UpdatePackage.receive(files.root, item, ByteArrayInputStream(input), length, transfer, progress, inspect)

    @Test
    fun validatesPackageBeforeDeliveryAndDoesNotUseRemoteFilenames() {
        val progress = mutableListOf<Triple<Long, Long, Boolean>>()
        val target = receive(info.copy(size = 0L, assetName = "../other.apk"), -1,
            progress = { count, total, verifying -> progress += Triple(count, total, verifying) },
            inspect = {
                assertEquals("apk", it.extension)
                assertArrayEquals(data, it.readBytes())
            }
        )
        assertEquals(files.root.canonicalFile, target.parentFile.canonicalFile)
        assertFalse(target.name.contains("other"))
        assertEquals(Triple(0L, 0L, false), progress.first())
        assertEquals(Triple(info.size, info.size, true), progress.last())
        val next = receive()
        assertTrue(target.isFile)
        assertNotEquals(target, next)
    }

    @Test
    fun rejectsMissingOrInvalidDigestAndInconsistentOrOversizedDownloads() {
        val prior = receive()
        val bad = listOf<() -> File>(
            { receive(info.copy(sha256 = null)) },
            { receive(info.copy(sha256 = "g".repeat(64))) },
            { receive(info.copy(sha256 = "0".repeat(64))) },
            { receive(info.copy(size = -1)) },
            { receive(length = 0) },
            { receive(length = UpdatePackage.MAX_BYTES + 1) },
            { receive(length = info.size - 1) },
            { receive(input = data.copyOf(3)) },
            { receive(input = data + byteArrayOf(91)) },
            { receive(info.copy(size = 0), -1, ByteArray(0)) },
            { receive { throw UpdateFailure("wrong signer") } }
        )
        bad.forEach { transfer ->
            assertThrows(UpdateFailure::class.java) { transfer() }
            assertEquals(listOf(prior), files.root.listFiles()!!.toList())
        }
        assertNotNull(UpdatePackage.blockedReason(info, 21))
        assertNotNull(UpdatePackage.blockedReason(info.copy(downloadUrl = null), 8))
        assertNotNull(UpdatePackage.blockedReason(info.copy(sha256 = null), 8))
        assertNull(UpdatePackage.blockedReason(info, 8))
    }

    @Test
    fun cancellationDuringReadOrArchiveInspectionRemovesOnlyCurrentAttempt() {
        val prior = receive()
        for (stage in 0..2) {
            val transfer = HttpCancellation()
            fun stop() = transfer.cancel { it.run() }
            assertThrows(CancellationException::class.java) {
                receive(transfer = transfer, progress = { _, _, verifying ->
                    if ((stage == 0 && !verifying) || (stage == 1 && verifying)) stop()
                }) { if (stage == 2) stop() }
            }
            assertEquals(listOf(prior), files.root.listFiles()!!.toList())
        }
    }

    @Test
    fun oldManifestIsNotProofOfFreshnessAndCannotSwallowCancellation() {
        val manifest = """{"android":{"version":"1.0.0"}}"""
        var stale = false
        val fallback = UpdateManifestParser.resolveAndroidUpdate(manifest, false, "https-only", onStale = { stale = true }) { "[]" }
        assertEquals("1.0.0", fallback?.version)
        assertTrue(stale)
        assertThrows(CancellationException::class.java) {
            UpdateManifestParser.resolveAndroidUpdate(manifest, false, "https-only") { throw CancellationException() }
        }
    }
}

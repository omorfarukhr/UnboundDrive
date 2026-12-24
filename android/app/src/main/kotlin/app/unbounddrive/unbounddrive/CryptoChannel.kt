package app.unbounddrive.unbounddrive

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * The envelope of ZeroKnowledgeCrypto ("UBD1", IV, HMAC-SHA256, AES-256-CBC), but computed with
 * the AES and SHA instructions of the processor, and from file to file to keep the memory free.
 */
class CryptoChannel : MethodChannel.MethodCallHandler {
    companion object {
        const val NAME = "app.unbounddrive/crypto"
        private val MAGIC = "UBD1".toByteArray()
        private const val HEADER = 4 + 16 + 32
    }

    private val workers = Executors.newFixedThreadPool(2)
    private val main = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val source = File(call.argument<String>("path") ?: "")
        val action: () -> Any = when (call.method) {
            "sha256" -> ({ sha256(source) })
            "verify" -> ({ verify(source, call.argument<ByteArray>("key")!!) })
            "decryptBlocks" -> ({
                Cipher.getInstance("AES/CBC/NoPadding").run {
                    init(
                        Cipher.DECRYPT_MODE,
                        SecretKeySpec(call.argument<ByteArray>("key")!!, "AES"),
                        IvParameterSpec(call.argument<ByteArray>("iv")!!),
                    )
                    doFinal(call.argument<ByteArray>("data")!!)
                }
            })
            "seal" -> ({
                seal(
                    source,
                    call.argument<Number>("start")!!.toLong(),
                    call.argument<Number>("end")!!.toLong(),
                    call.argument<ByteArray>("key")!!,
                    File(call.argument<String>("target")!!),
                )
            })
            "open" -> ({ open(source, call.argument<ByteArray>("key")!!, File(call.argument<String>("target")!!)) })
            else -> {
                result.notImplemented()
                return
            }
        }
        workers.execute {
            try {
                val value = action()
                main.post { result.success(value) }
            } catch (e: Throwable) {
                main.post { result.error("FAILED", e.message ?: e.javaClass.simpleName, null) }
            }
        }
    }

    fun close() = workers.shutdown()

    private fun sha256(source: File): String {
        val digest = MessageDigest.getInstance("SHA-256")
        source.inputStream().use { input ->
            val buffer = ByteArray(1 shl 18)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                digest.update(buffer, 0, read)
            }
        }
        return digest.digest().toHex()
    }

    /** Encrypts the bytes from [start] to [end] and returns their SHA-256. */
    private fun seal(source: File, start: Long, end: Long, key: ByteArray, target: File): String {
        val iv = ByteArray(16).also { SecureRandom().nextBytes(it) }
        val cipher = cipher(Cipher.ENCRYPT_MODE, key, iv)
        val mac = mac(key, iv)
        val digest = MessageDigest.getInstance("SHA-256")
        return replacing(target) { output ->
            output.seek(HEADER.toLong())
            RandomAccessFile(source, "r").use { input ->
                input.seek(start)
                input.forEachBlock(end - start) { buffer, size ->
                    digest.update(buffer, 0, size)
                    cipher.update(buffer, 0, size)?.let { mac.update(it); output.write(it) }
                }
            }
            cipher.doFinal().let { mac.update(it); output.write(it) }
            output.seek(0)
            output.write(MAGIC + iv + mac.doFinal())
            digest.digest().toHex()
        }
    }

    private fun verify(source: File, key: ByteArray): Boolean = RandomAccessFile(source, "r").use { verifiedIv(it, key) != null }

    /** The IV, or null if the key is wrong or the data was changed. */
    private fun verifiedIv(input: RandomAccessFile, key: ByteArray): ByteArray? {
        val header = ByteArray(HEADER)
        input.readFully(header)
        if (!header.copyOf(4).contentEquals(MAGIC)) throw IOException("Not an UnboundDrive file")
        val iv = header.copyOfRange(4, 20)
        val mac = mac(key, iv)
        input.forEachBlock(input.length() - HEADER) { buffer, size -> mac.update(buffer, 0, size) }
        return iv.takeIf { MessageDigest.isEqual(mac.doFinal(), header.copyOfRange(20, HEADER)) }
    }

    /** Returns false, without decrypting anything, if the key is wrong or the data was changed. */
    private fun open(source: File, key: ByteArray, target: File): Boolean {
        RandomAccessFile(source, "r").use { input ->
            val iv = verifiedIv(input, key) ?: return false
            val length = input.length() - HEADER
            val cipher = cipher(Cipher.DECRYPT_MODE, key, iv)
            input.seek(HEADER.toLong())
            replacing(target) { output ->
                input.forEachBlock(length) { buffer, size -> cipher.update(buffer, 0, size)?.let { output.write(it) } }
                output.write(cipher.doFinal())
            }
            return true
        }
    }

    private fun cipher(mode: Int, key: ByteArray, iv: ByteArray): Cipher =
        Cipher.getInstance("AES/CBC/PKCS5Padding").apply { init(mode, SecretKeySpec(key, "AES"), IvParameterSpec(iv)) }

    private fun mac(key: ByteArray, iv: ByteArray): Mac =
        Mac.getInstance("HmacSHA256").apply {
            init(SecretKeySpec(key, "HmacSHA256"))
            update(iv)
        }

    private fun RandomAccessFile.forEachBlock(length: Long, use: (ByteArray, Int) -> Unit) {
        val buffer = ByteArray(1 shl 18)
        var left = length
        while (left > 0) {
            val read = read(buffer, 0, minOf(left, buffer.size.toLong()).toInt())
            if (read < 0) throw IOException("The file changed while it was read.")
            use(buffer, read)
            left -= read
        }
    }

    /** Leaves no half written file behind. */
    private fun <T> replacing(target: File, write: (RandomAccessFile) -> T): T {
        try {
            return RandomAccessFile(target, "rw").use {
                it.setLength(0)
                write(it)
            }
        } catch (e: Throwable) {
            target.delete()
            throw e
        }
    }

    private fun ByteArray.toHex(): String = joinToString("") { "%02x".format(it) }
}

package app.unbounddrive.unbounddrive

import android.app.Activity
import com.yubico.yubikit.android.YubiKitManager
import com.yubico.yubikit.android.transport.nfc.NfcConfiguration
import com.yubico.yubikit.android.transport.nfc.NfcNotAvailable
import com.yubico.yubikit.android.transport.usb.UsbConfiguration
import com.yubico.yubikit.core.YubiKeyDevice
import com.yubico.yubikit.yubiotp.Slot
import com.yubico.yubikit.yubiotp.YubiOtpSession
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Asks a YubiKey, over NFC or USB, for the HMAC-SHA1 answer to a challenge.
 * The secret for it is in slot 2 of the key and never leaves it.
 */
class SecurityKeyChannel(private val activity: Activity) : MethodChannel.MethodCallHandler {
    companion object {
        const val NAME = "app.unbounddrive/security_key"
    }

    private val yubiKit = YubiKitManager(activity)
    private var pending: MethodChannel.Result? = null

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "respond" -> {
                val challenge = call.argument<ByteArray>("challenge")
                if (challenge == null) {
                    result.error("INVALID_ARGS", "challenge required", null)
                } else {
                    start(challenge, result)
                }
            }
            "cancel" -> {
                finish { it.error("CANCELLED", "Cancelled", null) }
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun start(challenge: ByteArray, result: MethodChannel.Result) {
        finish { it.error("CANCELLED", "Replaced by a new request", null) }
        pending = result
        yubiKit.startUsbDiscovery(UsbConfiguration()) { device -> ask(device, challenge) }
        try {
            yubiKit.startNfcDiscovery(NfcConfiguration().timeout(5000), activity) { device -> ask(device, challenge) }
        } catch (_: NfcNotAvailable) {
            // No NFC or it is switched off. USB still works.
        }
    }

    private fun ask(device: YubiKeyDevice, challenge: ByteArray) {
        YubiOtpSession.create(device) { session ->
            try {
                val answer = session.value.calculateHmacSha1(Slot.TWO, challenge, null)
                finish { it.success(answer) }
            } catch (e: Exception) {
                finish { it.error("KEY_FAILED", e.message ?: e.javaClass.simpleName, null) }
            }
        }
    }

    /** Called from the key's own thread as well. Answers the app once and stops listening. */
    private fun finish(answer: (MethodChannel.Result) -> Unit) {
        activity.runOnUiThread {
            val result = pending ?: return@runOnUiThread
            pending = null
            stop()
            answer(result)
        }
    }

    fun stop() {
        yubiKit.stopUsbDiscovery()
        yubiKit.stopNfcDiscovery(activity)
    }
}

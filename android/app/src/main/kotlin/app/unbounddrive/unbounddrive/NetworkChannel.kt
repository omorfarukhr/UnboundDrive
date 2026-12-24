package app.unbounddrive.unbounddrive

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.Handler
import android.os.Looper
import android.os.Process
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.Inet4Address

/** Reports when the phone switches to another network, and how much the app has sent and received. */
class NetworkChannel(context: Context) : EventChannel.StreamHandler, MethodChannel.MethodCallHandler {
    companion object {
        const val CHANGES = "app.unbounddrive/network"
        const val TRAFFIC = "app.unbounddrive/traffic"
    }

    private val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val main = Handler(Looper.getMainLooper())
    private var callback: Callback? = null

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        close()
        callback = Callback(events).also { manager.registerDefaultNetworkCallback(it) }
    }

    override fun onCancel(arguments: Any?) = close()

    fun close() {
        callback?.let {
            callback = null
            manager.unregisterNetworkCallback(it)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "sentBytes" -> result.success(TrafficStats.getUidTxBytes(Process.myUid()))
            "receivedBytes" -> result.success(TrafficStats.getUidRxBytes(Process.myUid()))
            else -> result.notImplemented()
        }
    }

    private inner class Callback(private val events: EventChannel.EventSink) : ConnectivityManager.NetworkCallback() {
        private var type: String? = null
        private var address: String? = null
        private var reported: String? = null

        override fun onAvailable(network: Network) {
            // The details of the new network follow
            type = null
            address = null
        }

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            type = when {
                capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
                capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "mobile"
                else -> "other"
            }
            report(network)
        }

        // A VPN can connect again without becoming a new network
        override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
            address = properties.interfaceName + properties.linkAddresses.filter { it.address is Inet4Address }
            report(network)
        }

        override fun onLost(network: Network) = send("none", "none")

        /** Android calls often, for example when the signal gets weaker. */
        private fun report(network: Network) {
            val type = type ?: return
            val address = address ?: return
            send(type, "$network $type $address")
        }

        private fun send(type: String, state: String) {
            if (state == reported) return
            reported = state
            main.post { if (callback === this) events.success(type) }
        }
    }
}

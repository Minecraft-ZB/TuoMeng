package io.github.minecraftzb.tuomeng

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.net.Inet4Address
import java.net.URL
import java.util.concurrent.Executors
import java.util.concurrent.Future
import javax.net.ssl.HttpsURLConnection

/** A passive observer only. Never requests a new cellular connection or changes VPN settings. */
internal class TuoMengNetwork(context: Context, messenger: BinaryMessenger) {
    private val manager = context.getSystemService(ConnectivityManager::class.java)
    private val channel = MethodChannel(messenger, "tuomeng/network")
    private val main = Handler(Looper.getMainLooper())
    // An old network's resolver may not observe Thread.interrupt immediately.
    private val worker = Executors.newFixedThreadPool(2)
    private var job: Future<*>? = null
    private var pending: MethodChannel.Result? = null
    private var service: String? = null
    private var generation = 0
    private var attempt = 0
    private var vpn: Network? = null
    private var defaultNetwork: Network? = null
    private var bound: Network? = null
    private var candidate: Map<String, String>? = null
    private val observers = mutableListOf<ConnectivityManager.NetworkCallback>()
    private val routes = mutableMapOf<Network, Int>()
    private val blocked = mutableSetOf<Network>()
    private val evaluate = Runnable { choose() }
    private val timeout = Runnable { fallback() }
    private val startupDeadline = Runnable { fallback() }

    init {
        channel.setMethodCallHandler { call, result ->
            if (call.method != "configureDirect") {
                result.notImplemented()
            } else {
                val args = call.arguments as? Map<*, *>
                configure(args?.get("enabled") == true, args?.get("host") as? String,
                    args?.get("basePath") as? String, result)
            }
        }
    }

    private fun configure(enabled: Boolean, host: String?, basePath: String?, result: MethodChannel.Result) {
        stop()
        if (!enabled) return result.success(mapOf("mode" to "system"))
        // The Dart side supplies only its compiled release endpoint, never an invite.
        val name = host?.lowercase()
        if (manager == null || name == null || !validHost(name) || basePath?.trimEnd('/') != BASE_PATH ||
            (service != null && service != name)) return result.success(mapOf("mode" to "fallback"))
        service = name
        pending = result
        // Capability changes may reschedule individual probes, but must not
        // extend the initial Flutter startup wait.
        main.postDelayed(startupDeadline, 2400)
        try {
            val active = manager.activeNetwork
            defaultNetwork = active
            vpn = active?.takeIf {
                manager.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
            }
            val defaults = Observer(defaults = true)
            manager.registerDefaultNetworkCallback(defaults)
            observers += defaults
            val physical = Observer(defaults = false)
            manager.registerNetworkCallback(
                NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build(),
                physical,
            )
            observers += physical
            if (vpn == null) finish("system") else schedule()
        } catch (_: RuntimeException) {
            stop()
        }
    }

    // The process may survive a trip to VPN settings or a task restart.
    // Always check the live default; never infer a VPN from adapter names.
    fun resumed() {
        val cm = manager ?: return
        if (observers.isEmpty()) return
        try {
            val active = cm.activeNetwork
            val current = active?.takeIf {
                cm.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
            }
            val previous = bound
            val unusable = previous != null && (cm.boundNetworkForProcess != previous ||
                cm.getNetworkCapabilities(previous)?.let(::rank) == null)
            if (defaultNetwork != active || current != vpn || unusable) {
                defaultNetwork = active
                vpn = current
                unbind()
                schedule()
            } else if (vpn != null && bound == null && pending == null) {
                schedule()
            }
        } catch (_: RuntimeException) {
            fallback()
        }
    }

    // Callbacks arrive on Android's connectivity thread. Route state, cancellation,
    // binding and Flutter replies are serialized on the main looper.
    private inner class Observer(val defaults: Boolean) : ConnectivityManager.NetworkCallback() {
        private val epoch = generation
        private fun update(action: () -> Unit) {
            main.post {
                if (epoch == generation) {
                    try {
                        action()
                    } catch (_: SecurityException) {
                        fallback()
                    }
                }
            }
        }
        override fun onAvailable(network: Network) {
            // On Android 7 the initial capabilities callback is not guaranteed.
            if (Build.VERSION.SDK_INT < 26) update {
                val caps = manager?.getNetworkCapabilities(network) ?: return@update
                handleCapabilities(network, caps)
            }
        }
        override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = update {
            handleCapabilities(network, caps)
        }
        private fun handleCapabilities(network: Network, caps: NetworkCapabilities) {
            if (defaults) {
                val current = network.takeIf { caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) }
                if (current != vpn || network != defaultNetwork) {
                    defaultNetwork = network
                    vpn = current
                    unbind()
                    schedule()
                }
            } else {
                val rank = rank(caps)
                val old = if (rank == null) routes.remove(network) else routes.put(network, rank)
                if (old != rank) schedule()
            }
        }
        override fun onBlockedStatusChanged(network: Network, isBlocked: Boolean) = update {
            if (defaults && network != vpn) return@update
            if (if (isBlocked) blocked.add(network) else blocked.remove(network)) schedule()
        }
        override fun onLost(network: Network) = update {
            // Losing DEFAULT status when a VPN starts does not mean Wi-Fi
            // disconnected. Only the physical observer owns the route list.
            if (defaults) {
                if (network != defaultNetwork) return@update
                defaultNetwork = null
                if (network == vpn) blocked.remove(network)
                vpn = null
            } else {
                blocked.remove(network)
                routes.remove(network)
            }
            schedule()
        }
    }

    private fun schedule() {
        cancelProbe()
        if (bound != null && (bound !in routes || bound in blocked || vpn == null || vpn in blocked)) {
            unbind()
        }
        if (vpn == null) return finish("system")
        if (vpn in blocked) return finish("fallback")
        if (bound == null && pending == null) {
            channel.invokeMethod("routeChanged", mapOf("mode" to "checking"))
        }
        // Coalesce the initial availability, capabilities and blocked status callbacks.
        main.postDelayed(evaluate, 100)
        main.postDelayed(timeout, 2300)
    }

    private fun choose() {
        val host = service ?: return fallback()
        val candidates = routes.filterKeys { it !in blocked }.entries.sortedBy { it.value }.map { it.key }
        // Physical callbacks can arrive after the default callback.
        // Wait within the existing deadline rather than accepting VPN early.
        if (candidates.isEmpty()) return
        if (bound == candidates.first()) {
            try {
                if (manager?.boundNetworkForProcess == bound) return finish("physical")
            } catch (_: RuntimeException) {
                return fallback()
            }
        }
        val ticket = attempt
        job = worker.submit {
            val selected = candidates.firstOrNull { !Thread.currentThread().isInterrupted && reachable(it, host) }
            val gateway = try {
                selected?.getAllByName(host)?.filterIsInstance<Inet4Address>()?.firstOrNull()?.hostAddress
            } catch (_: Exception) {
                null
            }
            main.post {
                if (ticket != attempt) return@post
                val active = vpn
                if (selected == null || active == null || manager == null) {
                    fallback()
                    return@post
                }
                // Revalidate across the asynchronous HTTPS request. Android's
                // VPN policy and network permissions always have the final say.
                try {
                    val caps = manager.getNetworkCapabilities(selected)
                    if (selected in blocked || active in blocked || selected !in routes ||
                        caps == null || rank(caps) == null || manager.activeNetwork != active ||
                        !manager.bindProcessToNetwork(selected)) {
                        fallback()
                    } else {
                        bound = selected
                        if (manager.boundNetworkForProcess != selected) return@post fallback()
                        val local = manager.getLinkProperties(selected)?.linkAddresses
                            ?.map { it.address }?.filterIsInstance<Inet4Address>()?.firstOrNull()?.hostAddress
                        candidate = if (local != null && gateway != null) {
                            mapOf("local" to local, "gateway" to gateway)
                        } else null
                        finish("physical")
                    }
                } catch (_: RuntimeException) {
                    fallback()
                }
            }
        }
    }

    private fun cancelProbe() {
        attempt++
        main.removeCallbacks(evaluate)
        main.removeCallbacks(timeout)
        job?.cancel(true)
        job = null
    }

    private fun finish(status: String) {
        main.removeCallbacks(startupDeadline)
        cancelProbe()
        val result = pending
        pending = null
        val report = mutableMapOf("mode" to status)
        if (status == "physical") candidate?.let { report.putAll(it) }
        if (result != null) result.success(report)
        else if (observers.isNotEmpty()) channel.invokeMethod("routeChanged", report)
    }

    private fun unbind() {
        candidate = null
        if (bound == null) return
        try {
            if (manager?.boundNetworkForProcess == bound) manager.bindProcessToNetwork(null)
        } catch (_: RuntimeException) {
            // No privileged fallback.
        }
        bound = null
    }

    private fun fallback() {
        unbind()
        finish("fallback")
    }

    private fun stop() {
        generation++
        for (callback in observers) {
            try {
                manager?.unregisterNetworkCallback(callback)
            } catch (_: RuntimeException) { }
        }
        observers.clear()
        defaultNetwork = null
        vpn = null
        routes.clear()
        blocked.clear()
        fallback()
    }

    fun close() {
        channel.setMethodCallHandler(null)
        stop()
        worker.shutdownNow()
    }

    companion object {
        private const val BASE_PATH = "/dreamlink"
        private val hostname = Regex("""(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}""")
        internal fun validHost(name: String) = name.length <= 253 && hostname.matches(name) &&
            !name.endsWith(".local") && !name.endsWith(".localhost")

        internal fun rank(caps: NetworkCapabilities): Int? {
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED) ||
                (Build.VERSION.SDK_INT >= 28 &&
                    !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED))) return null
            return when {
                caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 0
                caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 1
                caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 2
                else -> null
            }
        }

        private fun reachable(network: Network, host: String): Boolean {
            var connection: HttpsURLConnection? = null
            return try {
                val url = URL("https", host, 443, "$BASE_PATH/api/v1/auth/options")
                val https = network.openConnection(url) as HttpsURLConnection
                connection = https
                https.connectTimeout = 800
                https.readTimeout = 800
                https.instanceFollowRedirects = false
                https.useCaches = false
                if (https.responseCode != 200) return false
                val bytes = ByteArray(8192)
                var count = 0
                https.inputStream.use { stream ->
                    while (count < bytes.size) {
                        val n = stream.read(bytes, count, bytes.size - count)
                        if (n <= 0) break
                        count += n
                    }
                }
                val health = JSONObject(String(bytes, 0, count, Charsets.UTF_8))
                health.optString("service") == "tuomeng-server"
            } catch (_: Exception) {
                false
            } finally {
                connection?.disconnect()
            }
        }
    }
}

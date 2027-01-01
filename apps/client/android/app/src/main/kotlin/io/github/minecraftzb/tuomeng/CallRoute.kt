package io.github.minecraftzb.tuomeng

/** Keep the selected output identity. An unplug of a standby headset must not
 * mute a speaker call, while a genuine disconnect still triggers safety mute. */
internal class CallRoute {
    private var route: String? = null
    private var deviceId: Int? = null
    fun update(current: String?, id: Int?) {
        route = current
        deviceId = id
    }

    fun lost(removedRoute: String, removedDevice: Int? = null): Boolean {
        if (route != removedRoute) return false
        if (deviceId != null && removedDevice != null && removedDevice != deviceId) return false
        update(null, null)
        return true
    }
}

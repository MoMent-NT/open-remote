// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

// 区分默认网络切换、临时可用和 DNS 首次就绪。
internal class NetworkReadiness<T : Any>(initial: T?, private val emit: (Any) -> Unit) {
    private var current = initial
    private var ready = initial != null
    private var provisional = false

    fun available(network: T): Boolean {
        if (network == current) return false
        current = network
        ready = false
        provisional = false
        return true
    }

    fun lost(network: T): Boolean {
        if (network != current) return false
        current = null
        emit(false)
        return true
    }

    fun fallback(network: T) {
        if (network != current || ready || provisional) return
        provisional = true
        emit(true)
    }

    fun dnsReady(network: T): Boolean {
        if (network != current || ready) return false
        ready = true
        if (provisional) emit("dns-ready") else emit(true)
        return true
    }
}

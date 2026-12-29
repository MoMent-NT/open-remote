// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

// 独立运行默认网络回调顺序测试。
fun main() {
    for (offline in listOf(false, true)) {
        for (slowDns in listOf(false, true)) {
            val signals = mutableListOf<Any>()
            val state = NetworkReadiness("wifi") { signals.add(it) }
            check(!state.available("wifi"))
            if (offline) check(state.lost("wifi"))
            check(state.available("mobile"))
            check(!state.lost("wifi"))
            check(!state.dnsReady("wifi"))
            state.fallback("wifi")
            if (slowDns) {
                state.fallback("mobile")
                state.fallback("mobile")
            }
            check(!state.available("mobile"))
            check(state.dnsReady("mobile"))
            state.fallback("mobile")
            check(!state.dnsReady("mobile"))
            val expected = mutableListOf<Any>()
            if (offline) expected.add(false)
            expected.add(true)
            if (slowDns) expected.add("dns-ready")
            check(signals == expected) { "unexpected signals $signals" }
            check(state.lost("mobile"))
            check(!state.dnsReady("mobile"))
            state.fallback("mobile")
            check(signals == expected + false)
            println("PASS offline=$offline slowDns=$slowDns")
        }
    }
}

// Temporary: measures timed waits on the CI machine (not part of the app).
import Foundation
#if canImport(Darwin)
import Darwin
#endif
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
func pct(_ a: [Double]) -> String {
    let s = a.sorted(); func p(_ q: Double) -> Int { Int((s[min(s.count - 1, Int(Double(s.count) * q))] * 1000).rounded()) }
    return "p50 \(p(0.5)) p90 \(p(0.9)) p99 \(p(0.99)) max \(p(1.0)) ms"
}
func measure(_ label: String, _ wait: @escaping (Double) -> Void) {
    let done = DispatchSemaphore(value: 0)
    var over: [Double] = []
    Thread { for _ in 0..<100 { let a = now(); wait(0.02); over.append(now() - a - 0.02) }; done.signal() }.start()
    done.wait()
    print("20 ms wait overshoot, \(label): \(pct(over))")
}
measure("Thread.sleep") { Thread.sleep(forTimeInterval: $0) }
measure("usleep") { usleep(UInt32($0 * 1e6)) }
let c = NSCondition()
measure("NSCondition.wait(until:)") { s in c.lock(); _ = c.wait(until: Date().addingTimeInterval(s)); c.unlock() }
let sem = DispatchSemaphore(value: 0)
measure("DispatchSemaphore.wait(timeout:)") { _ = sem.wait(timeout: .now() + $0) }
measure("DispatchSemaphore.wait(wallTimeout:)") { _ = sem.wait(wallTimeout: .now() + $0) }
#if canImport(Darwin)
var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
measure("mach_wait_until") { s in
    let ticks = UInt64(s * 1e9) * UInt64(tb.denom) / UInt64(tb.numer)
    mach_wait_until(mach_absolute_time() + ticks)
}
#endif

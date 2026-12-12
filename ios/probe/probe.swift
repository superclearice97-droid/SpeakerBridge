// Temporary: measures thread timing on the CI machine (not part of the app).
import Foundation
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
func pct(_ a: [Double]) -> String {
    let s = a.sorted(); func p(_ q: Double) -> Int { Int((s[min(s.count - 1, Int(Double(s.count) * q))] * 1000).rounded()) }
    return "p50 \(p(0.5)) p90 \(p(0.9)) p99 \(p(0.99)) max \(p(1.0)) ms"
}
func sleeps(_ qos: QualityOfService?, _ label: String) {
    let done = DispatchSemaphore(value: 0)
    var over: [Double] = []
    let t = Thread { for _ in 0..<150 { let a = now(); Thread.sleep(forTimeInterval: 0.02); over.append(now() - a - 0.02) }; done.signal() }
    if let qos { t.qualityOfService = qos }
    t.start(); done.wait()
    print("sleep 20 ms overshoot (\(label)): \(pct(over))")
}
func wakes(_ qos: QualityOfService?, _ label: String) {
    let c = NSCondition(); var sent = 0.0, seq = 0, lat: [Double] = []
    let done = DispatchSemaphore(value: 0)
    let t = Thread {
        var seen = 0
        while seen < 150 { c.lock(); while seq == seen { c.wait() }; seen = seq; lat.append(now() - sent); c.unlock() }
        done.signal()
    }
    if let qos { t.qualityOfService = qos }
    t.start()
    for _ in 0..<150 { Thread.sleep(forTimeInterval: 0.02); c.lock(); sent = now(); seq += 1; c.signal(); c.unlock() }
    done.wait()
    print("condition wake latency (\(label)): \(pct(lat))")
}
print("cpus \(ProcessInfo.processInfo.activeProcessorCount)")
sleeps(nil, "default"); sleeps(.userInteractive, "userInteractive")
wakes(nil, "default"); wakes(.userInteractive, "userInteractive")

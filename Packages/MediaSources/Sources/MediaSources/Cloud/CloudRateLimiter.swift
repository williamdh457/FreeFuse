import Foundation

/// A separate token bucket for each provider, shared across scans, browsing, and playback link refresh.
public actor CloudRateLimiter {
    public static let shared = CloudRateLimiter()

    private struct Bucket {
        var qps: Double
        var burst: Double
        var tokens: Double
        var lastRefill: ContinuousClock.Instant
        var blockedUntil: ContinuousClock.Instant?
    }

    private var buckets: [CloudProvider: Bucket] = [:]

    public init() {}

    public func configure(provider: CloudProvider, qps: Double, burst: Int) {
        guard qps.isFinite, (0.1...100).contains(qps), (1...100).contains(burst) else { return }
        let capacity = Double(burst)
        buckets[provider] = Bucket(qps: qps, burst: capacity, tokens: capacity, lastRefill: .now)
    }

    public func acquire(for provider: CloudProvider) async throws {
        while true {
            try Task.checkCancellation()
            let now = ContinuousClock.now
            var bucket = buckets[provider] ?? Self.standardBucket(for: provider, now: now)
            if let after = bucket.blockedUntil, after > now {
                try await Task.sleep(until: after)
                continue
            }
            let elapsed = bucket.lastRefill.duration(to: now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            bucket.tokens = min(bucket.burst, bucket.tokens + max(0, seconds) * bucket.qps)
            bucket.lastRefill = now
            if bucket.tokens >= 1 {
                bucket.tokens -= 1
                buckets[provider] = bucket
                return
            }
            buckets[provider] = bucket
            try await Task.sleep(for: .seconds((1 - bucket.tokens) / bucket.qps))
        }
    }

    /// Shares a provider's 429 cooldown with concurrent callers.
    func throttle(_ provider: CloudProvider, for delay: Duration) {
        let now = ContinuousClock.now
        let end = now.advanced(by: delay)
        var bucket = buckets[provider] ?? Self.standardBucket(for: provider, now: now)
        bucket.blockedUntil = max(bucket.blockedUntil ?? now, end)
        buckets[provider] = bucket
    }

    private static func standardBucket(for provider: CloudProvider, now: ContinuousClock.Instant) -> Bucket {
        // Conservative application defaults. They do not assume the provider publishes or guarantees a quota.
        let qps: Double = switch provider {
        case .pan115, .pan123, .quark, .tianyi189, .baidu, .aliyun, .guangya: 2
        default: 4
        }
        return Bucket(qps: qps, burst: 1, tokens: 1, lastRefill: now)
    }
}

import Foundation

/// 一次回放的耗时统计。
///
/// 报 P50/P95/P99 而不只报均值：掉帧是尾部事件，均值会把它完全抹平。1.4 的基线口径
/// 要的就是分布。
public struct ReplayMetrics {

    public struct Sample: Sendable {
        public let frameIndex: Int
        /// 取帧 + 编码的 CPU 耗时（不含提交后的等待）。
        public let encodeSeconds: CFTimeInterval
        /// 端到端墙钟耗时，含等待 GPU 完成。
        public let wallSeconds: CFTimeInterval
        /// GPU 实际执行耗时。
        public let gpuSeconds: CFTimeInterval

        public init(frameIndex: Int,
                    encodeSeconds: CFTimeInterval,
                    wallSeconds: CFTimeInterval,
                    gpuSeconds: CFTimeInterval) {
            self.frameIndex = frameIndex
            self.encodeSeconds = encodeSeconds
            self.wallSeconds = wallSeconds
            self.gpuSeconds = gpuSeconds
        }
    }

    public let samples: [Sample]

    public init(samples: [Sample]) {
        self.samples = samples
    }

    public var frameCount: Int { samples.count }

    public var wallSeconds: Distribution { Distribution(samples.map(\.wallSeconds)) }
    public var encodeSeconds: Distribution { Distribution(samples.map(\.encodeSeconds)) }
    public var gpuSeconds: Distribution { Distribution(samples.map(\.gpuSeconds)) }

    /// 分位数。
    public struct Distribution {
        public let sorted: [CFTimeInterval]

        init(_ values: [CFTimeInterval]) {
            self.sorted = values.sorted()
        }

        public var count: Int { sorted.count }
        public var mean: CFTimeInterval {
            sorted.isEmpty ? 0 : sorted.reduce(0, +) / CFTimeInterval(sorted.count)
        }
        public var minimum: CFTimeInterval { sorted.first ?? 0 }
        public var maximum: CFTimeInterval { sorted.last ?? 0 }
        public var p50: CFTimeInterval { percentile(0.50) }
        public var p95: CFTimeInterval { percentile(0.95) }
        public var p99: CFTimeInterval { percentile(0.99) }

        /// 最近秩法，不做插值。样本量小时（离线回放常见几十帧）插值出来的分位数
        /// 是虚假精度，取实际观测到的某一帧更诚实。
        public func percentile(_ fraction: Double) -> CFTimeInterval {
            guard !sorted.isEmpty else { return 0 }
            let rank = Int((fraction * Double(sorted.count)).rounded(.up)) - 1
            return sorted[min(max(rank, 0), sorted.count - 1)]
        }
    }
}

extension ReplayMetrics: CustomStringConvertible {
    public var description: String {
        guard frameCount > 0 else { return "无样本。" }
        func line(_ label: String, _ distribution: Distribution) -> String {
            String(format: "  %@  P50 %.3fms  P95 %.3fms  P99 %.3fms  max %.3fms  mean %.3fms",
                   label.padding(toLength: 8, withPad: " ", startingAt: 0),
                   distribution.p50 * 1000, distribution.p95 * 1000,
                   distribution.p99 * 1000, distribution.maximum * 1000,
                   distribution.mean * 1000)
        }
        return """
        回放 \(frameCount) 帧
        \(line("墙钟", wallSeconds))
        \(line("编码", encodeSeconds))
        \(line("GPU", gpuSeconds))
        """
    }
}

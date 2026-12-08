import CoreVideo
import Foundation
import LanvizeVideoCore

public enum DiffReportError: Error, CustomStringConvertible {
    case emptyComparison

    public var description: String {
        switch self {
        case .emptyComparison:
            return """
            对比结果为空，无报告可写。零帧的成因通常是素材路径不存在、\
            AVAssetReader 拒了输出配置、或 frameCount 为 0——都不是「通过」。
            """
        }
    }
}

/// 一次离线 diff 的落盘产物。
public struct DiffReport {
    /// 摘要文本文件。
    public let summaryURL: URL
    /// 为存在差异的帧生成的热力图，按帧下标升序。逐像素一致时为空。
    public let heatmapURLs: [URL]
    /// 判定结论。
    public let isPixelIdentical: Bool
}

/// 把 `ArmComparison` 写成人能读、也能进 git 的报告。
///
/// ## 为什么要落盘而不是只在 lldb 里看
///
/// 这套流程的两个消费方（7.6 / 9b.5）都只能在真机上跑——`LanvizeGLBeauty` 依赖
/// gpupixel 的 arm64 切片，没有能 import 它的测试 target。真机上没有断言失败可看，
/// 只有一次运行的结果，而结果必须离开设备才能进验收记录。
///
/// 摘要用**纯文本**而非 JSON：它的读者是人，而且逐行文本进 git 之后两次验收的差异
/// 直接可 diff。JSON 的字段顺序与浮点格式会让无意义的重排看起来像变化。
public struct DiffReportWriter {

    /// 热力图放大倍数，转交 `DifferenceHeatmap`。
    public var heatmapGain: Double

    /// 最多为多少帧生成热力图。
    ///
    /// 有上限是因为「全序列每帧都差」是最常见的失败形态（色彩换算错一个系数即如此），
    /// 那时写 300 张一模一样的图既慢又无助于诊断。默认 8 张：足够看出差异是集中在
    /// 边缘、集中在某个区域、还是均匀撒开，而这三者指向完全不同的成因。
    public var maximumHeatmapCount: Int

    public init(heatmapGain: Double = 16, maximumHeatmapCount: Int = 8) {
        self.heatmapGain = heatmapGain
        self.maximumHeatmapCount = maximumHeatmapCount
    }

    /// - Parameters:
    ///   - directory: 报告目录，不存在则创建。
    ///   - label: 报告标识，用于文件名与摘要标题。建议带上任务号，如 `"9b.5-nv12-direct"`。
    ///   - notes: 附在摘要开头的自由文本，用来记下这轮跑的是什么配置、什么设备。
    ///     **强烈建议填**：一份不写明设备与配置的性能/一致性报告，几周后无法归因。
    @discardableResult
    public func write(_ comparison: ArmComparison,
                      to directory: URL,
                      label: String,
                      notes: String? = nil) throws -> DiffReport {
        guard !comparison.perFrame.isEmpty else {
            throw DiffReportError.emptyComparison
        }

        try FileManager.default.createDirectory(at: directory,
                                               withIntermediateDirectories: true)

        let heatmapURLs = try writeHeatmaps(comparison, to: directory, label: label)
        let summaryURL = directory.appendingPathComponent("\(label)-summary.txt")
        let summary = makeSummary(comparison,
                                  label: label,
                                  notes: notes,
                                  heatmapURLs: heatmapURLs)
        try summary.write(to: summaryURL, atomically: true, encoding: .utf8)

        return DiffReport(summaryURL: summaryURL,
                          heatmapURLs: heatmapURLs,
                          isPixelIdentical: comparison.isPixelIdentical)
    }

    // MARK: - 热力图

    private func writeHeatmaps(_ comparison: ArmComparison,
                               to directory: URL,
                               label: String) throws -> [URL] {
        let indices = comparison.differingFrameIndices
        guard !indices.isEmpty else { return [] }

        // 差异帧多于上限时不取前 N 帧，而是**把最差的一帧排在最前**再取。
        // 取前 N 帧会在「只有末尾几帧出问题」时写出一叠全黑的图。
        var ordered = indices
        if let worst = comparison.worstFrame?.index,
           let position = ordered.firstIndex(of: worst) {
            ordered.remove(at: position)
            ordered.insert(worst, at: 0)
        }

        let heatmap = DifferenceHeatmap(gain: heatmapGain)
        var urls: [URL] = []
        for index in ordered.prefix(maximumHeatmapCount) {
            let url = directory.appendingPathComponent(
                String(format: "%@-frame%04d-heatmap.png", label, index)
            )
            try heatmap.writePNG(comparison.baseline.frames[index].pixelBuffer,
                                 comparison.candidate.frames[index].pixelBuffer,
                                 to: url)
            urls.append(url)
        }
        return urls
    }

    // MARK: - 摘要

    private func makeSummary(_ comparison: ArmComparison,
                             label: String,
                             notes: String?,
                             heatmapURLs: [URL]) -> String {
        var lines: [String] = []
        lines.append("# 离线 diff 报告：\(label)")
        lines.append("")
        lines.append("生成时间  \(ISO8601DateFormatter().string(from: Date()))")
        lines.append("基线臂    \(comparison.baselineName)")
        lines.append("候选臂    \(comparison.candidateName)")
        lines.append("帧数      \(comparison.perFrame.count)")
        if let notes, !notes.isEmpty {
            lines.append("")
            lines.append("备注")
            for line in notes.split(separator: "\n", omittingEmptySubsequences: false) {
                lines.append("  \(line)")
            }
        }

        lines.append("")
        lines.append("## 判定")
        lines.append("")
        if comparison.isPixelIdentical {
            lines.append("逐像素一致：通过。全部 \(comparison.perFrame.count) 帧无差异像素。")
        } else {
            let differing = comparison.differingFrameIndices
            lines.append("逐像素一致：**失败**。\(differing.count)/\(comparison.perFrame.count) 帧存在差异。")
            if let (index, worst) = comparison.worstFrame {
                lines.append("")
                lines.append("最差帧 #\(index)")
                lines.append("  \(worst.description)")
                lines.append("  通道 PSNR  R \(psnrText(worst.channelPSNR.red))"
                             + "  G \(psnrText(worst.channelPSNR.green))"
                             + "  B \(psnrText(worst.channelPSNR.blue))")
            }
            lines.append("")
            lines.append("热力图判读：集中在一条边通常是 stride / 半像素偏移；集中在人脸区域是滤镜")
            lines.append("行为变化；均匀撒开是精度或色彩转换差异。定量结论看下面的逐帧表，")
            lines.append("热力图只用于定位（默认放大 \(Int(heatmapGain)) 倍，故色标不代表绝对幅度）。")
        }

        lines.append("")
        lines.append("## 耗时")
        lines.append("")
        lines.append("\(comparison.baselineName)")
        lines.append("  \(comparison.baseline.metrics.description)")
        lines.append("\(comparison.candidateName)")
        lines.append("  \(comparison.candidate.metrics.description)")
        lines.append("")
        lines.append("⚠️ 这两组耗时是**离线回放**的：每帧同步 waitUntilCompleted，无背压、无并发、")
        lines.append("无相机与编码竞争。用于比较两条臂的相对开销，不可当作实时链路的帧耗时——")
        lines.append("实时口径见 HUD 的 chain 一行。")

        lines.append("")
        lines.append("## 逐帧")
        lines.append("")
        for (index, frame) in comparison.perFrame.enumerated() {
            let mark = frame.isPixelIdentical ? " " : "!"
            lines.append(String(format: "%@ #%04d  %@", mark, index, frame.description))
        }

        if !heatmapURLs.isEmpty {
            lines.append("")
            lines.append("## 热力图")
            lines.append("")
            let shown = comparison.differingFrameIndices.count
            if shown > heatmapURLs.count {
                lines.append("差异帧 \(shown) 个，按上限只写了 \(heatmapURLs.count) 张（最差帧排在首位）。")
                lines.append("")
            }
            for url in heatmapURLs {
                lines.append("  \(url.lastPathComponent)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    private func psnrText(_ value: Double) -> String {
        value.isInfinite ? "∞" : String(format: "%.2f", value)
    }
}

import Foundation
import SwiftUI
internal import gpupixel
import os.log

@MainActor
public final class ContentPool: ObservableObject {
  @Published private(set) var stickers: [ContentItem] = []
  @Published private(set) var isLoading: Bool = false
  @Published private(set) var error: Error?
  @Published private(set) var sdkReady: Bool = false
  
  private var hasLoaded: Bool = false
  private static let log = Logger(subsystem: "LanvizeBeautyKit", category: "ContentPool")
  
  public static let shared = ContentPool()
  
  public init() {
  }
  
  public func ensureReady() async {
    guard !sdkReady else { return }

    do {
      try await LanvizeBeauty.awaitReady()
    } catch {
      Self.log.error("ensureReady skipped: \(error.localizedDescription)")
      return
    }

#if DEBUG
    FilterEngine.setAuthDebugLog(true)
    print("[GPUPixel init] auth : \(FilterEngine.auth)")
    FilterEngine.networkLoggingEnabled = true
    FilterEngine.logEnabled = true
#endif

    FilterEngine.engine.filterHandle.warmup()
    sdkReady = true
  }
  
  public func ensureStickersLoaded() async {
    guard !hasLoaded else { return }
    
    await ensureReady()
    guard sdkReady else { return }
    hasLoaded = true
  }
  
  func retry() {
    hasLoaded = false
    error = nil
    Task {
      await ensureStickersLoaded()
    }
  }
  
  var errorMessage: String? {
    guard let error else { return nil }
    if let nsError = error as NSError?, nsError.code == NSURLErrorNotConnectedToInternet {
      return "网络连接不可用"
    }
    return "加载失败，请重试"
  }
}

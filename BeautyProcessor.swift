import AVFoundation
import CoreMedia
import QuartzCore
import LiveBeautySDK

/// 美颜处理器：封装 bebebus/live-beauty-sdk 的 Metal 引擎 FLTLiveBeautyMetalEngine。
///
/// 接口来源（已核实）：
/// - bebebus/live-beauty-sdk README.md「iOS 原生接入」示例
/// - ios/Classes/FLTLiveBeautyMetalEngine.h（setConfiguration / submitVisionPixelBuffer /
///   copyProcessedPixelBuffer:frameTimestampMs:nowMs: / resetTracking）
///
/// 状态说明：本文件依据上述公开接口编写，未在本机编译（本机为 Windows，无 Xcode）。
final class BeautyProcessor {
    private let engine = FLTLiveBeautyMetalEngine()

    init() {
        // 配置键与取值来自 SDK README 的 iOS 原生接入示例。
        engine.setConfiguration([
            "enabled": true,
            "smoothing": 0.55,
            "skinOnly": true,
            "whiten": 0.32,
            "rosy": 0.18,
            "faceSlim": 0.38,
            "eyeEnlarge": 0.28,
            "autoWhiteBalance": 0.50,
            "hairDye": 0.0,
        ])
    }

    /// 处理单帧并返回带美颜的 CVPixelBuffer。
    /// SDK 文档规定返回 nil 表示瞬时故障，调用方应丢弃该帧且不得 CFRelease(nil)。
    func process(_ pixelBuffer: CVPixelBuffer, timestampMs: Int64) -> CVPixelBuffer? {
        let nowMs = Int64(CACurrentMediaTime() * 1000)
        engine.submitVisionPixelBuffer(pixelBuffer, frameTimestampMs: timestampMs)
        return engine.copyProcessedPixelBuffer(
            pixelBuffer,
            frameTimestampMs: timestampMs,
            nowMs: nowMs
        )
    }

    func resetTracking() {
        engine.resetTracking()
    }
}

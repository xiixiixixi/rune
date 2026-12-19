import Foundation

/// 录制选项（飞书录屏面板同款）。
///
/// 飞书在「开始录制」之前给一块设置面板：输出格式、扬声器、麦克风、摄像头（画中画）、
/// 鼠标设置。Rune 早期只有一个「录制音频」总开关（走系统音频），麦克风通道虽然写在了
/// 代码里（`SCStreamOutputType.microphone`），但那个分支是空的——从来没有真正接过。
/// 这里把录制前的选择显式建模出来，面板、偏好设置、录制管理器共用同一份数据。
struct RecordingOptions: Equatable, Sendable {
    /// 输出格式。GIF 是飞书录屏同款，可以直接贴进聊天。
    var format: VideoExportFormat = .mp4
    /// 扬声器：录系统 / 应用声音。
    var captureSystemAudio: Bool = false
    /// 麦克风：录人声。与扬声器互相独立，可以只开一个。
    var captureMicrophone: Bool = false
    /// 摄像头：画中画，叠在录制画面右下角。
    var captureCamera: Bool = false
    /// 摄像头画面的三个效果（飞书录屏同款）。默认全关：不擅自改动用户的样子。
    /// 美颜 = 磨皮（降噪后与原图混合，保住五官和发丝）；镜像 = 左右翻转；
    /// 背景虚化 = 人物分割后只把背景糊掉。
    var beautifyCamera: Bool = false
    var mirrorCamera: Bool = false
    var blurCameraBackground: Bool = false
    /// 显示鼠标指针。
    var showCursor: Bool = true
    /// 鼠标高亮 + 点击效果（飞书录屏同款，画法在 `RecordingFrameCompositor`）：
    /// 指针下面一个淡淡的深色圆；点击处一个浅灰的圆，先长大再淡出。
    /// 两者都画在指针下面，所以开着它时指针由 Rune 自己画（关掉它则还是系统画）。
    var highlightMouseClicks: Bool = false
    /// 帧率。
    var fps: Int = 30

    /// 偏好设置里的当前值，作为录制面板的初始状态。
    static func fromPreferences() -> RecordingOptions {
        RecordingOptions(
            format: AppPreferences.recordingFormat,
            captureSystemAudio: AppPreferences.recordingCaptureAudio,
            captureMicrophone: AppPreferences.recordingCaptureMicrophone,
            captureCamera: AppPreferences.recordingCaptureCamera,
            beautifyCamera: AppPreferences.recordingBeautifyCamera,
            mirrorCamera: AppPreferences.recordingMirrorCamera,
            blurCameraBackground: AppPreferences.recordingBlurCameraBackground,
            showCursor: AppPreferences.recordingShowCursor,
            highlightMouseClicks: AppPreferences.recordingHighlightClicks,
            fps: AppPreferences.recordingFPS
        )
    }

    /// 存回偏好设置，下次录制沿用。
    func saveToPreferences() {
        AppPreferences.recordingFormat = format
        AppPreferences.recordingCaptureAudio = captureSystemAudio
        AppPreferences.recordingCaptureMicrophone = captureMicrophone
        AppPreferences.recordingCaptureCamera = captureCamera
        AppPreferences.recordingBeautifyCamera = beautifyCamera
        AppPreferences.recordingMirrorCamera = mirrorCamera
        AppPreferences.recordingBlurCameraBackground = blurCameraBackground
        AppPreferences.recordingShowCursor = showCursor
        AppPreferences.recordingHighlightClicks = highlightMouseClicks
        AppPreferences.recordingFPS = fps
    }

    /// 是否需要把声音写进文件（任一路开启即可）。
    var hasAnyAudio: Bool { captureSystemAudio || captureMicrophone }
}

// BreakTime — hourly forced break, enforced by a gravitationally-lensing black hole.
//
// Pipeline:  ScreenCaptureKit (live display, our window excluded)
//            → Metal fragment shader (Schwarzschild thin-lens warp + photon ring)
//            → transparent full-screen overlay window that only captures clicks on the horizon.

import Cocoa
import Combine
import Metal
import MetalKit
import ScreenCaptureKit
import ServiceManagement
import SwiftUI

// MARK: - Settings (persisted, editable live from the Settings window)

struct Values: Codable, Equatable {
    // Schedule
    var workMinutes        = 60.0   // active time before a break is forced
    var breakMinutes       = 3.0    // break length — ends on its own, input or not
    var idleResetMinutes   = 3.0    // idle this long at any time resets the work timer
    var recentInputSeconds = 60.0   // input within this window counts as "working"
    var clicksToDestroy    = 5.0
    // Size (event-horizon radius, points)
    var horizonStart   = 24.0
    var horizonMin     = 16.0
    var horizonMax     = 88.0
    var growPerSecond  = 0.7        // while you keep using input
    var shrinkPerSecond = 3.0       // while you rest
    var sizeEasing     = 4.0        // rad/s of the critically damped size spring
    // Lens
    var lensMultiplier = 4.2        // lens radius = horizon × this
    var lensStrength   = 1.4        // Einstein radius / horizon; 0 = off (no screen capture)
    var horizonAlpha   = 0.88
    var ringBrightness = 0.35
    var twist          = 0.17
    var glow           = 0.08
    // Motion
    var motionSpeed = 1.0
    var roamRange   = 1.0           // fraction of the available screen the path uses
    var appearSeconds = 2.0         // cubic ease-in-out apparition

    init() {}

    /// Tolerant decoding: any key missing from an older saved version keeps its default.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Values()
        func get(_ k: CodingKeys, _ def: Double) -> Double { (try? c.decode(Double.self, forKey: k)) ?? def }
        workMinutes        = get(.workMinutes, d.workMinutes)
        breakMinutes       = get(.breakMinutes, d.breakMinutes)
        idleResetMinutes   = get(.idleResetMinutes, d.idleResetMinutes)
        recentInputSeconds = get(.recentInputSeconds, d.recentInputSeconds)
        clicksToDestroy    = get(.clicksToDestroy, d.clicksToDestroy)
        horizonStart       = get(.horizonStart, d.horizonStart)
        horizonMin         = get(.horizonMin, d.horizonMin)
        horizonMax         = get(.horizonMax, d.horizonMax)
        growPerSecond      = get(.growPerSecond, d.growPerSecond)
        shrinkPerSecond    = get(.shrinkPerSecond, d.shrinkPerSecond)
        sizeEasing         = get(.sizeEasing, d.sizeEasing)
        lensMultiplier     = get(.lensMultiplier, d.lensMultiplier)
        lensStrength       = get(.lensStrength, d.lensStrength)
        horizonAlpha       = get(.horizonAlpha, d.horizonAlpha)
        ringBrightness     = get(.ringBrightness, d.ringBrightness)
        twist              = get(.twist, d.twist)
        glow               = get(.glow, d.glow)
        motionSpeed        = get(.motionSpeed, d.motionSpeed)
        roamRange          = get(.roamRange, d.roamRange)
        appearSeconds      = get(.appearSeconds, d.appearSeconds)
    }
}

final class Settings: ObservableObject {
    static let shared = Settings()
    private static let key = "settings"

    @Published var v: Values { didSet { if !transient { save() } } }
    /// Test mode edits values in memory only.
    var transient = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: Settings.key),
           let decoded = try? JSONDecoder().decode(Values.self, from: data) {
            v = decoded
        } else {
            v = Values()
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(v) { UserDefaults.standard.set(data, forKey: Settings.key) }
    }

    func resetToDefaults() { v = Values() }
}

/// Typed, unit-converted view of the current settings for the rest of the app.
enum Config {
    private static var s: Values { Settings.shared.v }

    static var workDuration: TimeInterval     { s.workMinutes * 60 }
    static var breakDuration: TimeInterval    { s.breakMinutes * 60 }
    static var naturalBreak: TimeInterval     { s.idleResetMinutes * 60 }
    static var recentInputWindow: TimeInterval { s.recentInputSeconds }
    static var clicksToDestroy: Int           { max(1, Int(s.clicksToDestroy.rounded())) }

    static var horizonMin: CGFloat   { min(s.horizonMin, s.horizonMax) }
    static var horizonMax: CGFloat   { max(s.horizonMin, s.horizonMax) }
    static var horizonStart: CGFloat { min(max(s.horizonStart, horizonMin), horizonMax) }
    static var growPerSecond: CGFloat   { s.growPerSecond }
    static var shrinkPerSecond: CGFloat { s.shrinkPerSecond }
    static var radiusSpring: CGFloat    { s.sizeEasing }

    static var lensMultiplier: CGFloat { s.lensMultiplier }
    static var lensStrength: Float     { Float(s.lensStrength) }
    static var lensEnabled: Bool       { s.lensStrength > 0.001 }
    static var horizonAlpha: Float     { Float(s.horizonAlpha) }
    static var ringBrightness: Float   { Float(s.ringBrightness) }
    static var twist: Float            { Float(s.twist) }
    static var glow: Float             { Float(s.glow) }

    static var motionSpeed: CGFloat { s.motionSpeed }
    static var roamRange: CGFloat   { s.roamRange }
    static var appearSeconds: CGFloat { s.appearSeconds }
    static let vanishSeconds: CGFloat = 0.5

    // Motion: position is a sum of sinusoids → C∞ and bounded by construction.
    // Periods in seconds; incommensurate so the path never repeats. Weights sum to 1.
    static let periodsX: [CGFloat] = [113, 47, 19]
    static let periodsY: [CGFloat] = [ 97, 41, 23]
    static let weights:  [CGFloat] = [0.55, 0.30, 0.15]

    // Quick presets in the status-bar menu; they just set `lensStrength`.
    static let distortionPresets: [(name: String, strength: Double)] =
        [("Off", 0), ("Subtle", 0.9), ("Medium", 1.4), ("Strong", 1.9)]

    static func enableTestMode() {
        let st = Settings.shared
        st.transient = true
        st.v.workMinutes     = 10.0 / 60
        st.v.breakMinutes    = 25.0 / 60
        st.v.growPerSecond   = 4
        st.v.shrinkPerSecond = 8
    }
}

// MARK: - Settings window

/// One option: label, slider, and a numeric field for precise entry.
struct Knob: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String
    var decimals = 2

    var body: some View {
        HStack(spacing: 10) {
            Text(title).frame(width: 200, alignment: .leading)
            Slider(value: $value, in: range, step: step)
            TextField("", value: $value, format: .number.precision(.fractionLength(0...decimals)))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
            Text(unit).foregroundColor(.secondary).frame(width: 34, alignment: .leading)
        }
        .onChange(of: value) { v in
            let clamped = min(max(v, range.lowerBound), range.upperBound)
            if clamped != v { value = clamped }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var s = Settings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if s.transient {
                Text("Test mode — changes apply now but are not saved.").foregroundColor(.orange)
            }

            GroupBox(label: Text("Schedule").bold()) {
                VStack(spacing: 6) {
                    Knob(title: "Work before a break", value: $s.v.workMinutes, range: 1...240, step: 1, unit: "min", decimals: 1)
                    Knob(title: "Break length", value: $s.v.breakMinutes, range: 0.1...30, step: 0.25, unit: "min")
                    Knob(title: "Idle resets the timer after", value: $s.v.idleResetMinutes, range: 0.1...30, step: 0.25, unit: "min")
                    Knob(title: "Input counts as working within", value: $s.v.recentInputSeconds, range: 1...300, step: 1, unit: "s", decimals: 0)
                    Knob(title: "Clicks to destroy", value: $s.v.clicksToDestroy, range: 1...30, step: 1, unit: "", decimals: 0)
                }.padding(6)
            }

            GroupBox(label: Text("Size").bold()) {
                VStack(spacing: 6) {
                    Knob(title: "Start radius", value: $s.v.horizonStart, range: 4...300, step: 1, unit: "px", decimals: 1)
                    Knob(title: "Minimum radius", value: $s.v.horizonMin, range: 4...300, step: 1, unit: "px", decimals: 1)
                    Knob(title: "Maximum radius", value: $s.v.horizonMax, range: 4...400, step: 1, unit: "px", decimals: 1)
                    Knob(title: "Grow while working", value: $s.v.growPerSecond, range: 0...20, step: 0.1, unit: "px/s")
                    Knob(title: "Shrink while resting", value: $s.v.shrinkPerSecond, range: 0...30, step: 0.1, unit: "px/s")
                    Knob(title: "Size easing", value: $s.v.sizeEasing, range: 0.5...20, step: 0.1, unit: "1/s")
                }.padding(6)
            }

            GroupBox(label: Text("Lens").bold()) {
                VStack(spacing: 6) {
                    Knob(title: "Distortion strength (0 = off)", value: $s.v.lensStrength, range: 0...4, step: 0.05, unit: "")
                    Knob(title: "Lens size", value: $s.v.lensMultiplier, range: 1.2...10, step: 0.1, unit: "× r")
                    Knob(title: "Twist", value: $s.v.twist, range: 0...1, step: 0.01, unit: "")
                    Knob(title: "Photon ring", value: $s.v.ringBrightness, range: 0...2, step: 0.01, unit: "")
                    Knob(title: "Glow", value: $s.v.glow, range: 0...1, step: 0.01, unit: "")
                    Knob(title: "Horizon opacity", value: $s.v.horizonAlpha, range: 0...1, step: 0.01, unit: "")
                }.padding(6)
            }

            GroupBox(label: Text("Motion").bold()) {
                VStack(spacing: 6) {
                    Knob(title: "Speed", value: $s.v.motionSpeed, range: 0...5, step: 0.05, unit: "×")
                    Knob(title: "Roam range", value: $s.v.roamRange, range: 0...1, step: 0.01, unit: "")
                    Knob(title: "Appear animation", value: $s.v.appearSeconds, range: 0...10, step: 0.1, unit: "s", decimals: 1)
                }.padding(6)
            }

            HStack {
                Text("Changes apply immediately, including to a black hole that's already on screen.")
                    .font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("Reset to defaults") { s.resetToDefaults() }
            }
        }
        .padding(20)
        .frame(width: 600)
    }
}

// MARK: - Idle detection (no permissions needed)

/// Seconds since the last keyboard/mouse event in the HID system state. Power assertions
/// (`caffeinate -u`) don't count, but events posted through the HID tap do: keep-awake tools
/// like Caffeine fake `mouseMoved`, so the timer excludes it and watches the cursor instead.
func secondsSinceLastInput(includingMouseMoves: Bool = true) -> TimeInterval {
    var types: [CGEventType] = [
        .keyDown, .flagsChanged, .scrollWheel,
        .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    ]
    if includingMouseMoves { types.append(.mouseMoved) }
    return types
        .map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }
        .min() ?? 0
}

// MARK: - Shader

private let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 center;       // px, top-left origin
    float2 viewSize;     // px
    float  horizon;      // px
    float  lensRadius;   // px
    float  time;
    float  flash;        // 0..1
    float  horizonAlpha;
    float  hasTexture;   // 0 or 1
    float  lensStrength; // Einstein radius as a multiple of the horizon
    float  ring;
    float  twist;
    float  glow;
};

struct VOut { float4 pos [[position]]; };

vertex VOut bh_vertex(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };
    VOut o; o.pos = float4(p[vid], 0, 1); return o;
}

fragment float4 bh_fragment(VOut in [[stage_in]],
                            constant Uniforms& u [[buffer(0)]],
                            texture2d<float> screen [[texture(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);

    float2 d  = in.pos.xy - u.center;
    float  r  = length(d);
    float  rs = u.horizon;
    float  R  = u.lensRadius;
    if (r > R) discard_fragment();

    // Deflection fades to zero at the lens edge so the border is seamless.
    float edge = smoothstep(R, R * 0.55, r);

    // Schwarzschild thin lens: image at r sees source at r - rE²/r.
    // Inside the Einstein radius rE that goes negative → mirrored secondary image.
    float rE = rs * u.lensStrength;
    float rSrc = mix(r, r - (rE * rE) / max(r, 0.5), edge);

    // Frame-dragging twist, breathing slowly; scales with the lens strength.
    float ang = atan2(d.y, d.x);
    ang += u.twist * u.lensStrength * edge * (rs * rs) / (r * r + 1.0) * (1.0 + 0.25 * sin(u.time * 0.9));

    float2 src = u.center + float2(cos(ang), sin(ang)) * rSrc;
    float3 sampled = screen.sample(smp, src / u.viewSize).rgb;

    // Slight darkening at the rim, a thin photon ring, a little glow.
    float t    = max(r - rs, 0.0) / rs;
    float dark = smoothstep(0.0, 0.35, t);
    float ring = exp(-pow((r - rs * 1.15) / (rs * 0.06), 2.0))
               * (0.75 + 0.35 * sin(ang - u.time * 0.8));      // Doppler-ish asymmetry
    float glow = exp(-t * 3.0) * u.glow;
    float3 warm = float3(1.0, 0.62, 0.30);
    float3 add  = warm * (ring * u.ring + glow) * edge;

    float aTex  = u.hasTexture * smoothstep(R, R * 0.9, r);
    float3 rgb  = sampled * dark * aTex + add;                 // premultiplied
    float alpha = aTex;

    // Event horizon: black (white when flashing), anti-aliased rim.
    float inside = 1.0 - smoothstep(rs - 1.0, rs + 1.0, r);
    rgb   = mix(rgb,   float3(u.flash) * u.horizonAlpha, inside);
    alpha = mix(alpha, u.horizonAlpha,                   inside);
    return float4(rgb, alpha);
}

// Plain copy of the desktop texture — used as the base layer of screenshots.
fragment float4 bh_copy(VOut in [[stage_in]],
                        constant Uniforms& u [[buffer(0)]],
                        texture2d<float> screen [[texture(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    return float4(screen.sample(smp, in.pos.xy / u.viewSize).rgb, 1.0);
}
"""

struct Uniforms {
    var center: SIMD2<Float>
    var viewSize: SIMD2<Float>
    var horizon: Float
    var lensRadius: Float
    var time: Float
    var flash: Float
    var horizonAlpha: Float
    var hasTexture: Float
    var lensStrength: Float
    var ring: Float
    var twist: Float
    var glow: Float
}

// MARK: - Live screen capture

/// Streams the display (minus this app's windows) into a Metal texture.
final class ScreenSource: NSObject, SCStreamOutput {
    private let device: MTLDevice
    private var stream: SCStream?
    private var textureCache: CVMetalTextureCache?
    private let queue = DispatchQueue(label: "breaktime.capture")
    private let lock = NSLock()
    private var latest: (cv: CVMetalTexture, mtl: MTLTexture)?

    private(set) var errorText: String?
    private(set) var started = false

    init(device: MTLDevice) {
        self.device = device
        super.init()
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &textureCache)
    }

    var texture: MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        return latest?.mtl
    }

    func start(displayID: CGDirectDisplayID, pixelSize: CGSize) {
        guard !started else { return }
        started = true
        Task {
            do {
                // Our overlay must be excluded or the lens feeds back on itself. Right after
                // launch the window server may not list us yet, so poll briefly until it does.
                var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                var me = content.applications.filter { $0.processID == getpid() }
                var tries = 0
                while me.isEmpty && tries < 30 {
                    try await Task.sleep(nanoseconds: 100_000_000)
                    content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    me = content.applications.filter { $0.processID == getpid() }
                    tries += 1
                }
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    throw NSError(domain: "BreakTime", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "display not found"])
                }
                if me.isEmpty { NSLog("BreakTime: could not find own app in shareable content; relying on sharingType=.none") }
                let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])

                let cfg = SCStreamConfiguration()
                cfg.width  = Int(pixelSize.width)
                cfg.height = Int(pixelSize.height)
                cfg.pixelFormat = kCVPixelFormatType_32BGRA
                cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
                cfg.showsCursor = false
                cfg.queueDepth = 3

                let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                try await stream.startCapture()
                self.stream = stream
            } catch {
                self.errorText = error.localizedDescription
                NSLog("BreakTime: screen capture unavailable (%@). Lens disabled — grant Screen Recording in System Settings and relaunch.",
                      error.localizedDescription)
            }
        }
    }

    func stop() {
        let s = stream
        stream = nil
        Task { try? await s?.stopCapture() }
        lock.lock(); latest = nil; lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              statusRaw == SCFrameStatus.complete.rawValue,
              let pb = CMSampleBufferGetImageBuffer(sb),
              let cache = textureCache else { return }

        var cvTex: CVMetalTexture?
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex)
        guard let cv = cvTex, let mtl = CVMetalTextureGetTexture(cv) else { return }

        lock.lock(); latest = (cv, mtl); lock.unlock()
    }
}

// MARK: - Break session (one black hole per display, shared timer and click count)

final class BreakSession {
    private var holes: [BlackHole] = []
    private var live = 0
    private var clicks = 0
    private var finished = false
    private let onEnd: () -> Void

    init(duration: TimeInterval, onEnd: @escaping () -> Void) {
        self.onEnd = onEnd
        let screens = NSScreen.screens
        for (i, screen) in screens.enumerated() {
            let suffix = screens.count > 1 ? " (display \(i + 1))" : ""
            guard let hole = BlackHole(duration: duration, screenshotSuffix: suffix,
                                       onClick: { [weak self] in self?.clicked() },
                                       onEnd:   { [weak self] in self?.holeEnded() }) else { continue }
            holes.append(hole)
            hole.show(on: screen)
        }
        live = holes.count
        if live == 0 { finish() }
    }

    private func clicked() {
        clicks += 1
        if clicks >= Config.clicksToDestroy { dismiss() }
    }

    private func holeEnded() {
        live -= 1
        if live <= 0 { finish() }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onEnd()
    }

    func dismiss() { holes.forEach { $0.dismiss() } }
    func saveScreenshots() { holes.forEach { $0.saveScreenshot() } }
    var captureProblem: String? { holes.compactMap(\.captureProblem).first }
}

// MARK: - Black hole overlay (one display)

final class BlackHole: NSObject, MTKViewDelegate {
    private let onClick: () -> Void
    private let onEnd: () -> Void
    private let duration: TimeInterval
    private let screenshotSuffix: String

    private var window: NSWindow!
    private var view: HoleView!
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState!
    private var copyPipeline: MTLRenderPipelineState!
    private let blank: MTLTexture
    private let source: ScreenSource

    // Simulation state — points, top-left origin, local to the screen.
    private var screenSize: CGSize = .zero
    private var screenOrigin: CGPoint = .zero
    private var scale: CGFloat = 1
    private var pos = CGPoint.zero
    private var dragOffset = CGPoint.zero               // user displacement on top of the roaming path
    private var dragging = false
    // Phases of 0 or π so the path starts exactly at the screen center.
    private let phases: [CGFloat] = (0..<6).map { _ in Bool.random() ? 0 : .pi }
    private var motionTime: CGFloat = 0                 // advances at `motionSpeed` × real time
    private var horizon = Config.horizonStart           // displayed (eased)
    private var horizonTarget = Config.horizonStart     // driven by input
    private var horizonVel: CGFloat = 0
    private var flash: CGFloat = 0
    private var label: NSTextField!
    private var t0 = CACurrentMediaTime()
    private var lastFrame = CACurrentMediaTime()
    private var ended = false

    // Apparition / collapse: everything visible is scaled by `presence` (0…1).
    private var presence: CGFloat = 0
    private var vanishStart: CFTimeInterval?
    private var shownHorizon: CGFloat { horizon * presence }
    private var lensRadius: CGFloat { shownHorizon * Config.lensMultiplier }
    // Quarter-point steps: AppKit caches every distinct font size forever, so a size that
    // tracks the animation exactly leaks a font per frame and slows every later lookup.
    private var countdownFontSize: CGFloat { max(1, (shownHorizon * 0.62 * 4).rounded() / 4) }

    private static func easeInOutCubic(_ x: CGFloat) -> CGFloat {
        x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
    private static func easeInCubic(_ x: CGFloat) -> CGFloat { x * x * x }

    init?(duration: TimeInterval, screenshotSuffix: String = "",
          onClick: @escaping () -> Void, onEnd: @escaping () -> Void) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.duration = duration
        self.screenshotSuffix = screenshotSuffix
        self.onClick = onClick
        self.onEnd = onEnd
        self.device = device
        self.queue = queue

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        blank = device.makeTexture(descriptor: desc)!
        source = ScreenSource(device: device)
        super.init()

        do {
            let lib = try device.makeLibrary(source: shaderSource, options: nil)
            let pd = MTLRenderPipelineDescriptor()
            pd.vertexFunction   = lib.makeFunction(name: "bh_vertex")
            pd.fragmentFunction = lib.makeFunction(name: "bh_fragment")
            let ca = pd.colorAttachments[0]!
            ca.pixelFormat = .bgra8Unorm
            ca.isBlendingEnabled = true
            ca.sourceRGBBlendFactor = .one;                   ca.sourceAlphaBlendFactor = .one
            ca.destinationRGBBlendFactor = .oneMinusSourceAlpha; ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: pd)
            pd.fragmentFunction = lib.makeFunction(name: "bh_copy")
            copyPipeline = try device.makeRenderPipelineState(descriptor: pd)
        } catch {
            NSLog("BreakTime: shader compile failed: %@", "\(error)")
            return nil
        }
    }

    /// nil when capture is fine (or not wanted); otherwise a message for the menu.
    var captureProblem: String? {
        guard Config.lensEnabled, source.errorText != nil else { return nil }
        return "Lens blocked — open Screen Recording settings…"
    }

    private var displayID: CGDirectDisplayID = 0
    private var pixelSize: CGSize = .zero

    private func startCaptureIfWanted() {
        guard Config.lensEnabled, !source.started, displayID != 0 else { return }
        source.start(displayID: displayID, pixelSize: pixelSize)
    }

    func show(on screen: NSScreen) {
        let frame = screen.frame
        screenSize = frame.size
        screenOrigin = frame.origin
        scale = screen.backingScaleFactor
        pos = CGPoint(x: frame.width / 2, y: frame.height / 2)

        // A non-activating panel: clicking the horizon must not make BreakTime the active app.
        // With a plain NSWindow the first click activated it, stealing focus from the app in use.
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false         // we are never active; stay up anyway
        panel.becomesKeyOnlyIfNeeded = true
        window = panel
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        window.sharingType = .none          // never part of any screen capture → no lens feedback

        view = HoleView(frame: NSRect(origin: .zero, size: frame.size), device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 60
        view.delegate = self
        view.isInsideHorizon = { [weak self] p in self?.contains(viewPoint: p) ?? false }
        view.onClick = { [weak self] in self?.clicked() }
        view.onDrag = { [weak self] dx, dy in
            guard let self else { return }
            self.dragging = true
            self.dragOffset.x += dx
            self.dragOffset.y += dy                 // NSEvent deltas are already top-down
        }
        view.onDragEnd = { [weak self] in self?.dragging = false }

        label = NSTextField(labelWithString: "")
        label.alignment = .center
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.backgroundColor = .clear
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        view.addSubview(label)

        window.contentView = view
        window.orderFrontRegardless()

        if let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            displayID = id
            pixelSize = CGSize(width: frame.width * scale, height: frame.height * scale)
            startCaptureIfWanted()
        }

        t0 = CACurrentMediaTime()
        lastFrame = t0
    }

    private func contains(viewPoint p: CGPoint) -> Bool {
        // AppKit view coords are bottom-left; sim is top-left.
        hypot(p.x - pos.x, (screenSize.height - p.y) - pos.y) <= shownHorizon
    }

    private func clicked() {
        guard vanishStart == nil else { return }
        flash = 1
        onClick()                                   // the session counts clicks across displays
    }

    func dismiss() { vanish() }

    /// Start the collapse; `end()` runs when it finishes.
    private func vanish() {
        if vanishStart == nil { vanishStart = CACurrentMediaTime() }
    }

    private func end() {
        guard !ended else { return }
        ended = true
        view.isPaused = true
        view.delegate = nil
        source.stop()
        window.orderOut(nil)
        window = nil
        onEnd()
    }

    // MARK: Simulation

    private func step(_ dt: CGFloat) {
        // Size: input drives a target; the displayed radius follows it through a
        // critically damped spring, so growth/shrink switches never produce a kink.
        let active = secondsSinceLastInput() < 1.0
        horizonTarget += (active ? Config.growPerSecond : -Config.shrinkPerSecond) * dt
        horizonTarget = min(max(horizonTarget, Config.horizonMin), Config.horizonMax)
        let k = Config.radiusSpring
        horizonVel += (k * k * (horizonTarget - horizon) - 2 * k * horizonVel) * dt
        horizon += horizonVel * dt

        // Position: weighted sum of sinusoids around the screen center. Amplitude
        // leaves room for the largest possible lens, so no clamping is ever needed.
        motionTime += dt * Config.motionSpeed
        let margin = Config.horizonMax * Config.lensMultiplier + 24
        let ax = max(0, screenSize.width  / 2 - margin) * Config.roamRange
        let ay = max(0, screenSize.height / 2 - margin) * Config.roamRange
        var sx: CGFloat = 0, sy: CGFloat = 0
        for i in 0..<3 {
            sx += Config.weights[i] * sin(2 * .pi * motionTime / Config.periodsX[i] + phases[i])
            sy += Config.weights[i] * sin(2 * .pi * motionTime / Config.periodsY[i] + phases[3 + i])
        }
        let base = CGPoint(x: screenSize.width / 2 + ax * sx, y: screenSize.height / 2 + ay * sy)
        // Dragged offset rides on top of the path; keep the horizon on screen.
        let r = shownHorizon
        pos = CGPoint(x: min(max(base.x + dragOffset.x, r), screenSize.width - r),
                      y: min(max(base.y + dragOffset.y, r), screenSize.height - r))
        dragOffset = CGPoint(x: pos.x - base.x, y: pos.y - base.y)

        flash = max(0, flash - dt * 5)

        // Clicks only land on the horizon; everything else passes through to the desktop.
        let mouse = NSEvent.mouseLocation
        let local = CGPoint(x: mouse.x - screenOrigin.x, y: screenSize.height - (mouse.y - screenOrigin.y))
        let over = dragging || hypot(local.x - pos.x, local.y - pos.y) <= shownHorizon
        if window.ignoresMouseEvents == over { window.ignoresMouseEvents = !over }
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard !ended else { return }
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(now - lastFrame, 0.1))
        lastFrame = now

        let elapsed = now - t0
        if elapsed >= duration { vanish() }

        // Presence: cubic ease-in-out apparition, cubic ease-in collapse.
        let appear = Config.appearSeconds
        var p: CGFloat = appear > 0 ? Self.easeInOutCubic(min(CGFloat(elapsed) / appear, 1)) : 1
        if let vs = vanishStart {
            let x = min(CGFloat(now - vs) / Config.vanishSeconds, 1)
            p *= 1 - Self.easeInCubic(x)
            if x >= 1 { end(); return }
        }
        presence = p

        step(dt)

        // Countdown in the middle of the horizon.
        let left = max(0, Int(ceil(duration - elapsed)))
        label.stringValue = String(format: "%d:%02d", left / 60, left % 60)
        let fontSize = countdownFontSize
        if label.font?.pointSize != fontSize {
            label.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        }
        label.alphaValue = presence
        label.sizeToFit()
        label.frame.origin = CGPoint(x: pos.x - label.frame.width / 2,
                                     y: (screenSize.height - pos.y) - label.frame.height / 2)

        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        startCaptureIfWanted()                       // lens may have been turned on mid-break
        let tex = Config.lensEnabled ? source.texture : nil
        var u = makeUniforms(now: now, viewSize: view.drawableSize, hasTexture: tex != nil)
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentTexture(tex ?? blank, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private func makeUniforms(now: CFTimeInterval, viewSize: CGSize, hasTexture: Bool) -> Uniforms {
        Uniforms(
            center:     SIMD2(Float(pos.x * scale), Float(pos.y * scale)),
            viewSize:   SIMD2(Float(viewSize.width), Float(viewSize.height)),
            horizon:    Float(shownHorizon * scale),
            lensRadius: Float(lensRadius * scale),
            time:       Float(now - t0),
            flash:      Float(flash),
            horizonAlpha: Config.horizonAlpha,
            hasTexture: hasTexture ? 1 : 0,
            lensStrength: Config.lensStrength * Float(presence),
            ring:       Config.ringBrightness * Float(presence),
            twist:      Config.twist,
            glow:       Config.glow * Float(presence)
        )
    }

    // MARK: Screenshot

    /// The overlay is excluded from system screen capture (to avoid lens feedback), so the
    /// system screenshot tool can't see it. This composites desktop + black hole + countdown
    /// ourselves. Saves a PNG to the Desktop and puts it on the clipboard.
    func saveScreenshot(attempt: Int = 0) {
        guard !ended else { return }
        guard let tex = source.texture else {
            // Lens off → the stream isn't running. Start it just for this and retry shortly.
            if !source.started, displayID != 0 { source.start(displayID: displayID, pixelSize: pixelSize) }
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.saveScreenshot(attempt: attempt + 1)
                }
            } else {
                NSLog("BreakTime: screenshot failed — no desktop frame (Screen Recording permission?)")
            }
            return
        }
        guard let image = composite(desktop: tex) else { return }

        let fmt = DateFormatter(); fmt.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let name = "BreakTime \(fmt.string(from: Date()))\(screenshotSuffix).png"
        let fm = FileManager.default
        let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let fallback = fm.urls(for: .picturesDirectory, in: .userDomainMask)[0].appendingPathComponent("BreakTime")

        func write(to dir: URL) -> URL? {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, image, nil)
            return CGImageDestinationFinalize(dest) && fm.fileExists(atPath: url.path) ? url : nil
        }

        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([NSImage(cgImage: image, size: .zero)])

        // Desktop needs a per-app "Files and Folders" grant; fall back if it's refused.
        guard let url = write(to: desktop) ?? write(to: fallback) else {
            NSLog("BreakTime: screenshot could not be written to Desktop or Pictures; it is on the clipboard")
            return
        }
        NSLog("BreakTime: screenshot saved to %@", url.path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func composite(desktop tex: MTLTexture) -> CGImage? {
        let w = tex.width, h = tex.height
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.renderTarget]
        desc.storageMode = .private
        guard let target = device.makeTexture(descriptor: desc),
              let buffer = device.makeBuffer(length: w * h * 4, options: .storageModeShared),
              let cmd = queue.makeCommandBuffer() else { return nil }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = target
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return nil }

        var u = makeUniforms(now: CACurrentMediaTime(), viewSize: CGSize(width: w, height: h), hasTexture: true)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentTexture(tex, index: 0)
        enc.setRenderPipelineState(copyPipeline)          // desktop
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.setRenderPipelineState(pipeline)              // black hole over it
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        guard let blit = cmd.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: buffer, destinationOffset: 0, destinationBytesPerRow: w * 4, destinationBytesPerImage: w * h * 4)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        // Wrap the pixels in a CGContext and draw the countdown on top.
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let ctx = CGContext(data: buffer.contents(), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue)
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let text = NSAttributedString(string: label.stringValue, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: countdownFontSize * scale, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92 * presence),
        ])
        let size = text.size()
        let center = CGPoint(x: pos.x * scale, y: (screenSize.height - pos.y) * scale)   // bottom-left origin
        text.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }
}

/// Metal view that only claims clicks inside the event horizon. A press that barely moves
/// is a click; anything longer drags the hole around.
final class HoleView: MTKView {
    var isInsideHorizon: ((CGPoint) -> Bool)?
    var onClick: (() -> Void)?
    var onDrag: ((CGFloat, CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    private var travelled: CGFloat = 0

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        (isInsideHorizon?(point) ?? false) ? self : nil
    }
    override func mouseDown(with event: NSEvent) { travelled = 0 }
    override func mouseDragged(with event: NSEvent) {
        travelled += abs(event.deltaX) + abs(event.deltaY)
        onDrag?(event.deltaX, event.deltaY)
    }
    override func mouseUp(with event: NSEvent) {
        onDragEnd?()
        if travelled < 4 { onClick?() }
    }
}

// MARK: - Status-bar glyph

/// Small template icon: event horizon with a tilted accretion disk.
func makeStatusGlyph() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        let c = NSPoint(x: 9, y: 9)
        NSColor.black.set()

        let disk = NSBezierPath(ovalIn: NSRect(x: c.x - 8.2, y: c.y - 2.6, width: 16.4, height: 5.2))
        disk.lineWidth = 1.1
        let tilt = NSAffineTransform()
        tilt.translateX(by: c.x, yBy: c.y)
        tilt.rotate(byDegrees: -22)
        tilt.translateX(by: -c.x, yBy: -c.y)
        disk.transform(using: tilt as AffineTransform)
        disk.stroke()

        NSBezierPath(ovalIn: NSRect(x: c.x - 3.1, y: c.y - 3.1, width: 6.2, height: 6.2)).fill()
        return true
    }
    img.isTemplate = true
    return img
}

// MARK: - Ping

/// Samples the round-trip time to 8.8.8.8 every few seconds via /sbin/ping (no raw sockets needed).
final class Pinger {
    private(set) var latencyMs: Double?          // nil = down, or not measured yet
    var onUpdate: (() -> Void)?
    private var timer: Timer?
    private var inFlight = false

    func start(interval: TimeInterval = 5) {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        sample()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        latencyMs = nil
    }

    var isRunning: Bool { timer != nil }

    private func sample() {
        guard !inFlight else { return }
        inFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ms = Pinger.ping()
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight = false
                self.latencyMs = ms
                self.onUpdate?()
            }
        }
    }

    private static func ping() -> Double? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/sbin/ping")
        proc.arguments = ["-c", "1", "-t", "1", "8.8.8.8"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        guard let r = out.range(of: #"time=([0-9.]+) ms"#, options: .regularExpression) else { return nil }
        return Double(out[r].dropFirst(5).dropLast(3))
    }

    var color: NSColor {
        guard let ms = latencyMs else { return .systemRed }
        if ms < 50 { return .systemGreen }
        if ms < 150 { return .systemYellow }
        return .systemRed
    }

    var label: String {
        guard let ms = latencyMs else { return "down" }
        return "\(Int(ms))ms"
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var startWithBreak = false

    var autoScreenshot = false                 // --shot: save one 15 s after the break starts

    private var statusItem: NSStatusItem!
    private var dismissItem: NSMenuItem!
    private var screenshotItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var lensItem: NSMenuItem!
    private var distortionItems: [NSMenuItem] = []
    private var enableItem: NSMenuItem!
    private var pingItem: NSMenuItem!
    private var settingsWindow: NSWindow?
    private let pinger = Pinger()
    private var disabledUntil: Date?
    private var timer: Timer?
    private var activeSeconds: TimeInterval = 0
    private var hole: BreakSession?
    private static let tickInterval: TimeInterval = 30
    private var lastTick = Date()
    private var lastInputAt = Date()
    private var mouseAt = NSEvent.mouseLocation
    private var mouseMovedAt = Date()
    private let launchedAt = Date()
    /// See `relaunchIfStale`.
    private static let relaunchAfter: TimeInterval = 24 * 3600

    // Persisted so a relaunch (or a reboot) doesn't reset the hour — and so
    // killing the app mid-break just resumes the remaining break.
    private let defaults = UserDefaults.standard
    private enum Key {
        static let activeSeconds = "activeSeconds"
        static let savedAt       = "savedAt"
        static let breakEndsAt   = "breakEndsAt"
        static let loginOptOut   = "loginOptOut"
        static let disabledUntil = "disabledUntil"
        static let showPing      = "showPing"
    }
    private static let disableHours = [1, 3, 6, 12, 24]

    func applicationDidFinishLaunching(_ note: Notification) {
        restoreState()
        enableLoginItemIfWanted()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = makeStatusGlyph()
        statusItem.button?.imagePosition = .imageLeading

        let menu = NSMenu()
        dismissItem = menu.addItem(withTitle: "Dismiss black hole", action: #selector(dismissHole), keyEquivalent: "")
        screenshotItem = menu.addItem(withTitle: "Screenshot to Desktop", action: #selector(screenshot), keyEquivalent: "")
        menu.addItem(withTitle: "Force break now", action: #selector(forceBreak), keyEquivalent: "")
        menu.addItem(withTitle: "Reset timer",     action: #selector(resetTimer), keyEquivalent: "")
        menu.addItem(.separator())
        let disable = NSMenu()
        for h in AppDelegate.disableHours {
            let item = disable.addItem(withTitle: "\(h) hour\(h == 1 ? "" : "s")", action: #selector(disableFor(_:)), keyEquivalent: "")
            item.tag = h
        }
        menu.addItem(withTitle: "Disable for", action: nil, keyEquivalent: "").submenu = disable
        enableItem = menu.addItem(withTitle: "Enable now", action: #selector(enableNow), keyEquivalent: "")
        menu.addItem(.separator())
        let distortion = NSMenu()
        for (i, preset) in Config.distortionPresets.enumerated() {
            let item = distortion.addItem(withTitle: preset.name, action: #selector(setDistortion(_:)), keyEquivalent: "")
            item.tag = i
            distortionItems.append(item)
        }
        let distortionItem = menu.addItem(withTitle: "Distortion", action: nil, keyEquivalent: "")
        distortionItem.submenu = distortion
        lensItem  = menu.addItem(withTitle: "", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        lensItem.isHidden = true
        loginItem = menu.addItem(withTitle: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
        pingItem  = menu.addItem(withTitle: "Show ping in menu bar", action: #selector(togglePing), keyEquivalent: "")
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit BreakTime", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        statusItem.menu = menu
        refreshMenu()

        timer = Timer.scheduledTimer(withTimeInterval: AppDelegate.tickInterval, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 5
        pinger.onUpdate = { [weak self] in self?.refreshMenu() }
        if defaults.bool(forKey: Key.showPing) { pinger.start() }

        if let ends = defaults.object(forKey: Key.breakEndsAt) as? Date, ends > Date() {
            startBreak(duration: ends.timeIntervalSinceNow)      // resume an escaped break
        } else if startWithBreak {
            startBreak()
        }
    }

    func applicationWillTerminate(_ note: Notification) { saveState() }

    // MARK: State

    private func restoreState() {
        if let until = defaults.object(forKey: Key.disabledUntil) as? Date, until > Date() { disabledUntil = until }
        if let saved = defaults.object(forKey: Key.savedAt) as? Date,
           Date().timeIntervalSince(saved) < Config.naturalBreak {
            activeSeconds = defaults.double(forKey: Key.activeSeconds)
        } else {
            activeSeconds = 0                       // long gap since last run counts as rest
        }
    }

    private func saveState() {
        defaults.set(activeSeconds, forKey: Key.activeSeconds)
        defaults.set(Date(), forKey: Key.savedAt)
    }

    // MARK: Login item

    private func enableLoginItemIfWanted() {
        guard !defaults.bool(forKey: Key.loginOptOut),
              SMAppService.mainApp.status != .enabled else { return }
        try? SMAppService.mainApp.register()
    }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled {
                try svc.unregister()
                defaults.set(true, forKey: Key.loginOptOut)
            } else {
                try svc.register()
                defaults.set(false, forKey: Key.loginOptOut)
            }
        } catch {
            NSLog("BreakTime: login item change failed: %@", "\(error)")
        }
        refreshMenu()
    }

    // MARK: Settings window

    @objc private func openSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingView(rootView: SettingsView())
            let w = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "BreakTime Settings"
            w.contentView = hosting
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Tick

    /// Real input only: the HID counter for keys/clicks/scroll, cursor displacement for the mouse.
    private func secondsSinceRealInput(now: Date) -> TimeInterval {
        let p = NSEvent.mouseLocation
        if p != mouseAt { mouseAt = p; mouseMovedAt = now }
        return min(secondsSinceLastInput(includingMouseMoves: false), now.timeIntervalSince(mouseMovedAt))
    }

    private func tick() {
        let now = Date()
        let dt = min(now.timeIntervalSince(lastTick), AppDelegate.tickInterval)
        lastTick = now
        if let hole {
            if let problem = hole.captureProblem {
                lensItem.title = problem
                lensItem.isHidden = false
            }
            return
        }
        if let until = disabledUntil, until > now {
            activeSeconds = 0
            refreshMenu()
            relaunchIfStale(idle: secondsSinceRealInput(now: now))
            return
        }
        if disabledUntil != nil { setDisabledUntil(nil) }
        let idle = secondsSinceRealInput(now: now)
        let inputAt = now.addingTimeInterval(-idle)
        // The wall-clock gap between consecutive inputs also counts rest spent asleep, when no tick fires.
        let rested = max(idle, inputAt.timeIntervalSince(lastInputAt))
        lastInputAt = max(lastInputAt, inputAt)
        if rested >= Config.naturalBreak {
            activeSeconds = 0                       // you rested on your own
        } else if idle < Config.recentInputWindow {
            activeSeconds += dt                     // used mouse/kb within the window
        }
        saveState()
        refreshMenu()
        if activeSeconds >= Config.workDuration { startBreak() } else { relaunchIfStale(idle: idle) }
    }

    /// Once a day, while you are away, start a fresh copy and quit this one.
    ///
    /// macOS (26) leaks a Core Animation context into every menu-bar app about a dozen times
    /// a day, and after that each UI update in the process is sent to all of them. A copy that
    /// had been up for 58 days held 760 and spent 10–25% of a core whenever the pointer moved,
    /// against 0.1% for a fresh one. Nothing is lost: the timer, the disable period and the
    /// settings are all persisted, and by the time this runs the work timer is already at zero.
    private func relaunchIfStale(idle: TimeInterval) {
        let bundle = Bundle.main.bundleURL
        guard hole == nil, !Settings.shared.transient, settingsWindow?.isVisible != true,
              Date().timeIntervalSince(launchedAt) >= AppDelegate.relaunchAfter,
              idle >= Config.naturalBreak,
              bundle.pathExtension == "app" else { return }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        // $0 = bundle path, $1 = our pid: wait for this copy to exit, then open a new one.
        relaunch.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open -n "$0""#,
                              bundle.path, String(getpid())]
        guard (try? relaunch.run()) != nil else { return }
        NSLog("BreakTime: up for more than a day — relaunching to shed leaked window-server state")
        NSApp.terminate(nil)
    }

    /// The login-item state costs a synchronous XPC round trip; only ask when the menu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    private func refreshMenu() {
        let status: String
        if hole != nil {
            status = "break"
        } else if let until = disabledUntil {
            status = "off " + AppDelegate.shortDuration(until.timeIntervalSinceNow)
        } else {
            status = "\(Int(ceil(max(0, Config.workDuration - activeSeconds) / 60)))m"
        }
        let font = NSFont.menuBarFont(ofSize: 0)
        let title = NSMutableAttributedString(string: " \(status)", attributes: [.font: font])
        if pinger.isRunning {
            title.append(NSAttributedString(string: "  ●", attributes: [.font: font, .foregroundColor: pinger.color]))
            title.append(NSAttributedString(string: " \(pinger.label)", attributes: [.font: font]))
        }
        // Runs on every ping sample: only touch the status item when the text really changed.
        if statusItem.button?.attributedTitle != title { statusItem.button?.attributedTitle = title }
        enableItem.isHidden = disabledUntil == nil
        pingItem.state = pinger.isRunning ? .on : .off
        dismissItem.isEnabled = hole != nil
        screenshotItem.isEnabled = hole != nil
        let strength = Settings.shared.v.lensStrength
        for item in distortionItems {
            item.state = abs(Config.distortionPresets[item.tag].strength - strength) < 0.001 ? .on : .off
        }
    }

    @objc private func setDistortion(_ sender: NSMenuItem) {
        Settings.shared.v.lensStrength = Config.distortionPresets[sender.tag].strength
        if !Config.lensEnabled { lensItem.isHidden = true }
        refreshMenu()
    }

    @objc private func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Breaks

    private func startBreak(duration: TimeInterval? = nil) {
        guard hole == nil else { return }
        let duration = duration ?? Config.breakDuration
        defaults.set(Date().addingTimeInterval(duration), forKey: Key.breakEndsAt)
        hole = BreakSession(duration: duration) { [weak self] in
            guard let self else { return }
            self.hole = nil
            self.activeSeconds = 0
            self.defaults.removeObject(forKey: Key.breakEndsAt)
            self.saveState()
            self.refreshMenu()
        }
        refreshMenu()
        if autoScreenshot {
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.hole?.saveScreenshots() }
        }
    }

    @objc private func screenshot()  { hole?.saveScreenshots() }
    @objc private func dismissHole() { hole?.dismiss() }
    @objc private func forceBreak()  { startBreak() }
    @objc private func resetTimer()  { activeSeconds = 0; saveState(); refreshMenu() }

    // MARK: Disable

    @objc private func disableFor(_ sender: NSMenuItem) {
        setDisabledUntil(Date().addingTimeInterval(TimeInterval(sender.tag) * 3600))
        activeSeconds = 0
        saveState()
        refreshMenu()
    }

    @objc private func enableNow() { setDisabledUntil(nil); refreshMenu() }

    @objc private func togglePing() {
        if pinger.isRunning { pinger.stop() } else { pinger.start() }
        defaults.set(pinger.isRunning, forKey: Key.showPing)
        refreshMenu()
    }

    private func setDisabledUntil(_ date: Date?) {
        disabledUntil = date
        if let date { defaults.set(date, forKey: Key.disabledUntil) } else { defaults.removeObject(forKey: Key.disabledUntil) }
    }

    private static func shortDuration(_ s: TimeInterval) -> String {
        let m = Int(ceil(s / 60))
        return m >= 60 ? "\(Int(ceil(Double(m) / 60)))h" : "\(m)m"
    }
}

let test = CommandLine.arguments.contains("--test")
if test { Config.enableTestMode() }

let app = NSApplication.shared
let delegate = AppDelegate()
delegate.startWithBreak = test
delegate.autoScreenshot = CommandLine.arguments.contains("--shot")
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu-bar only
app.run()

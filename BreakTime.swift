// BreakTime — hourly forced break, enforced by a gravitationally-lensing black hole.
//
// Pipeline:  ScreenCaptureKit (live display, our window excluded)
//            → Metal fragment shader (Schwarzschild thin-lens warp + photon ring)
//            → transparent full-screen overlay window that only captures clicks on the horizon.

import Cocoa
import Metal
import MetalKit
import ScreenCaptureKit
import ServiceManagement

// MARK: - Config

enum Config {
    // Work / break schedule
    static var workDuration:  TimeInterval = 60 * 60   // active time before a break is forced
    static var breakDuration: TimeInterval = 3 * 60    // break length — ends on its own, input or not
    static let recentInputWindow: TimeInterval = 60    // "used mouse/kb in the last minute"
    static let naturalBreak: TimeInterval = 3 * 60     // idle this long at any time resets the work timer
    static let clicksToDestroy = 5

    // Black hole size (event-horizon radius, in points)
    static let horizonStart: CGFloat = 24
    static let horizonMin:   CGFloat = 16
    static let horizonMax:   CGFloat = 88
    static var growPerSecond:   CGFloat = 0.7          // while you keep using input (~90 s of use to max out)
    static var shrinkPerSecond: CGFloat = 3.0          // while you rest (recovers much faster)
    static let radiusSpring: CGFloat = 4.0             // rad/s — eases size changes (critically damped)
    static let lensMultiplier: CGFloat = 4.2           // lens radius = horizon × this
    static let horizonAlpha: Float = 0.88              // slightly see-through

    // Distortion knob (status-bar menu). Level 0 = off: no screen capture at all.
    static let distortionNames = ["Off", "Subtle", "Medium", "Strong"]
    static let distortionStrengths: [Float] = [0, 0.9, 1.4, 1.9]   // Einstein radius / horizon
    static var distortionLevel = 2
    static var lensEnabled: Bool { distortionLevel > 0 }
    static var lensStrength: Float { distortionStrengths[distortionLevel] }

    // Motion: position is a sum of sinusoids → C∞ and bounded by construction.
    // Periods in seconds; incommensurate so the path never repeats. Weights sum to 1.
    static let periodsX: [CGFloat] = [113, 47, 19]
    static let periodsY: [CGFloat] = [ 97, 41, 23]
    static let weights:  [CGFloat] = [0.55, 0.30, 0.15]

    static func enableTestMode() {
        workDuration    = 10
        breakDuration   = 25
        growPerSecond   = 4
        shrinkPerSecond = 8
    }
}

// MARK: - Idle detection (no permissions needed)

/// Seconds since the last *hardware* keyboard/mouse event. `.hidSystemState` reflects
/// physical input devices only, so power assertions (`caffeinate -u`) and events that
/// apps post into the session don't count as you being at the keyboard.
func secondsSinceLastInput() -> TimeInterval {
    let types: [CGEventType] = [
        .keyDown, .flagsChanged, .mouseMoved, .scrollWheel,
        .leftMouseDown, .rightMouseDown, .otherMouseDown,
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
    ]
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

    // Gentle frame-dragging twist, breathing slowly; scales with the lens strength.
    float ang = atan2(d.y, d.x);
    ang += 0.17 * u.lensStrength * edge * (rs * rs) / (r * r + 1.0) * (1.0 + 0.25 * sin(u.time * 0.9));

    float2 src = u.center + float2(cos(ang), sin(ang)) * rSrc;
    float3 sampled = screen.sample(smp, src / u.viewSize).rgb;

    // Slight darkening at the rim, a thin faint photon ring, almost no glow —
    // the warped desktop should dominate.
    float t    = max(r - rs, 0.0) / rs;
    float dark = smoothstep(0.0, 0.35, t);
    float ring = exp(-pow((r - rs * 1.15) / (rs * 0.06), 2.0))
               * (0.75 + 0.35 * sin(ang - u.time * 0.8));      // Doppler-ish asymmetry
    float glow = exp(-t * 3.0) * 0.08;
    float3 warm = float3(1.0, 0.62, 0.30);
    float3 add  = warm * (ring * 0.35 + glow) * edge;

    float aTex  = u.hasTexture * smoothstep(R, R * 0.9, r);
    float3 rgb  = sampled * dark * aTex + add;                 // premultiplied
    float alpha = aTex;

    // Event horizon: black (white when flashing), anti-aliased rim.
    float inside = 1.0 - smoothstep(rs - 1.0, rs + 1.0, r);
    rgb   = mix(rgb,   float3(u.flash) * u.horizonAlpha, inside);
    alpha = mix(alpha, u.horizonAlpha,                   inside);
    return float4(rgb, alpha);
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
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                    throw NSError(domain: "BreakTime", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "display not found"])
                }
                let me = content.applications.filter { $0.processID == getpid() }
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

// MARK: - Black hole overlay

final class BlackHole: NSObject, MTKViewDelegate {
    private let onEnd: () -> Void
    private let duration: TimeInterval

    private var window: NSWindow!
    private var view: HoleView!
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState!
    private let blank: MTLTexture
    private let source: ScreenSource

    // Simulation state — points, top-left origin, local to the screen.
    private var screenSize: CGSize = .zero
    private var scale: CGFloat = 1
    private var pos = CGPoint.zero
    // Phases of 0 or π so the path starts exactly at the screen center.
    private let phases: [CGFloat] = (0..<6).map { _ in Bool.random() ? 0 : .pi }
    private var horizon = Config.horizonStart          // displayed (eased)
    private var horizonTarget = Config.horizonStart    // driven by input
    private var horizonVel: CGFloat = 0
    private var flash: CGFloat = 0
    private var label: NSTextField!
    private var clicks = 0
    private var t0 = CACurrentMediaTime()
    private var lastFrame = CACurrentMediaTime()
    private var ended = false

    private var lensRadius: CGFloat { horizon * Config.lensMultiplier }

    init?(duration: TimeInterval, onEnd: @escaping () -> Void) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else { return nil }
        self.duration = duration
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

    func show() {
        guard let screen = NSScreen.main else { onEnd(); return }
        let frame = screen.frame
        screenSize = frame.size
        scale = screen.backingScaleFactor
        pos = CGPoint(x: frame.width / 2, y: frame.height / 2)

        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]

        view = HoleView(frame: NSRect(origin: .zero, size: frame.size), device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 60
        view.delegate = self
        view.isInsideHorizon = { [weak self] p in self?.contains(viewPoint: p) ?? false }
        view.onClick = { [weak self] in self?.clicked() }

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
        hypot(p.x - pos.x, (screenSize.height - p.y) - pos.y) <= horizon
    }

    private func clicked() {
        clicks += 1
        flash = 1
        if clicks >= Config.clicksToDestroy { end() }
    }

    func dismiss() { end() }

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

    private func step(_ dt: CGFloat, t: CGFloat) {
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
        let margin = Config.horizonMax * Config.lensMultiplier + 24
        let ax = max(0, screenSize.width  / 2 - margin)
        let ay = max(0, screenSize.height / 2 - margin)
        var sx: CGFloat = 0, sy: CGFloat = 0
        for i in 0..<3 {
            sx += Config.weights[i] * sin(2 * .pi * t / Config.periodsX[i] + phases[i])
            sy += Config.weights[i] * sin(2 * .pi * t / Config.periodsY[i] + phases[3 + i])
        }
        pos = CGPoint(x: screenSize.width / 2 + ax * sx, y: screenSize.height / 2 + ay * sy)

        flash = max(0, flash - dt * 5)

        // Clicks only land on the horizon; everything else passes through to the desktop.
        let mouse = NSEvent.mouseLocation
        let origin = window.screen?.frame.origin ?? .zero
        let local = CGPoint(x: mouse.x - origin.x, y: screenSize.height - (mouse.y - origin.y))
        let over = hypot(local.x - pos.x, local.y - pos.y) <= horizon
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
        if elapsed >= duration { end(); return }
        step(dt, t: CGFloat(elapsed))

        // Countdown in the middle of the horizon.
        let left = Int(ceil(duration - elapsed))
        label.stringValue = String(format: "%d:%02d", left / 60, left % 60)
        label.font = .monospacedDigitSystemFont(ofSize: horizon * 0.62, weight: .medium)
        label.sizeToFit()
        label.frame.origin = CGPoint(x: pos.x - label.frame.width / 2,
                                     y: (screenSize.height - pos.y) - label.frame.height / 2)

        guard let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return }

        startCaptureIfWanted()                       // knob may have been turned on mid-break
        let tex = Config.lensEnabled ? source.texture : nil
        var u = Uniforms(
            center:     SIMD2(Float(pos.x * scale), Float(pos.y * scale)),
            viewSize:   SIMD2(Float(view.drawableSize.width), Float(view.drawableSize.height)),
            horizon:    Float(horizon * scale),
            lensRadius: Float(lensRadius * scale),
            time:       Float(now - t0),
            flash:      Float(flash),
            horizonAlpha: Config.horizonAlpha,
            hasTexture: tex == nil ? 0 : 1,
            lensStrength: Config.lensStrength
        )
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.setFragmentTexture(tex ?? blank, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }
}

/// Metal view that only claims clicks inside the event horizon.
final class HoleView: MTKView {
    var isInsideHorizon: ((CGPoint) -> Bool)?
    var onClick: (() -> Void)?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        (isInsideHorizon?(point) ?? false) ? self : nil
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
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

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var startWithBreak = false

    private var statusItem: NSStatusItem!
    private var dismissItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var lensItem: NSMenuItem!
    private var distortionItems: [NSMenuItem] = []
    private var timer: Timer?
    private var activeSeconds: TimeInterval = 0
    private var hole: BlackHole?

    // Persisted so a relaunch (or a reboot) doesn't reset the hour — and so
    // killing the app mid-break just resumes the remaining break.
    private let defaults = UserDefaults.standard
    private enum Key {
        static let activeSeconds = "activeSeconds"
        static let savedAt       = "savedAt"
        static let breakEndsAt   = "breakEndsAt"
        static let loginOptOut   = "loginOptOut"
        static let distortion    = "distortionLevel"
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        restoreState()
        enableLoginItemIfWanted()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = makeStatusGlyph()
        statusItem.button?.imagePosition = .imageLeading

        let menu = NSMenu()
        dismissItem = menu.addItem(withTitle: "Dismiss black hole", action: #selector(dismissHole), keyEquivalent: "")
        menu.addItem(withTitle: "Force break now", action: #selector(forceBreak), keyEquivalent: "")
        menu.addItem(withTitle: "Reset timer",     action: #selector(resetTimer), keyEquivalent: "")
        menu.addItem(.separator())
        let distortion = NSMenu()
        for (i, name) in Config.distortionNames.enumerated() {
            let item = distortion.addItem(withTitle: name, action: #selector(setDistortion(_:)), keyEquivalent: "")
            item.tag = i
            distortionItems.append(item)
        }
        let distortionItem = menu.addItem(withTitle: "Distortion", action: nil, keyEquivalent: "")
        distortionItem.submenu = distortion
        lensItem  = menu.addItem(withTitle: "", action: #selector(openScreenRecordingSettings), keyEquivalent: "")
        lensItem.isHidden = true
        loginItem = menu.addItem(withTitle: "Start at login", action: #selector(toggleLogin), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit BreakTime", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        refreshMenu()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }

        if let ends = defaults.object(forKey: Key.breakEndsAt) as? Date, ends > Date() {
            startBreak(duration: ends.timeIntervalSinceNow)      // resume an escaped break
        } else if startWithBreak {
            startBreak()
        }
    }

    func applicationWillTerminate(_ note: Notification) { saveState() }

    // MARK: State

    private func restoreState() {
        if defaults.object(forKey: Key.distortion) != nil {
            Config.distortionLevel = min(max(defaults.integer(forKey: Key.distortion), 0),
                                         Config.distortionNames.count - 1)
        }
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

    // MARK: Tick

    private func tick() {
        if let hole {
            if let problem = hole.captureProblem {
                lensItem.title = problem
                lensItem.isHidden = false
            }
            return
        }
        let idle = secondsSinceLastInput()
        if idle >= Config.naturalBreak {
            activeSeconds = 0                       // you rested on your own
        } else if idle < Config.recentInputWindow {
            activeSeconds += 1                      // used mouse/kb within the last minute
        }
        if Int(activeSeconds) % 10 == 0 { saveState() }
        refreshMenu()
        if activeSeconds >= Config.workDuration { startBreak() }
    }

    private func refreshMenu() {
        if hole != nil {
            statusItem.button?.title = " break"
        } else {
            let left = max(0, Config.workDuration - activeSeconds)
            statusItem.button?.title = " \(Int(ceil(left / 60)))m"
        }
        dismissItem.isEnabled = hole != nil
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        for item in distortionItems { item.state = item.tag == Config.distortionLevel ? .on : .off }
    }

    @objc private func setDistortion(_ sender: NSMenuItem) {
        Config.distortionLevel = sender.tag
        defaults.set(sender.tag, forKey: Key.distortion)
        if !Config.lensEnabled { lensItem.isHidden = true }
        refreshMenu()
    }

    @objc private func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Breaks

    private func startBreak(duration: TimeInterval = Config.breakDuration) {
        guard hole == nil else { return }
        defaults.set(Date().addingTimeInterval(duration), forKey: Key.breakEndsAt)
        hole = BlackHole(duration: duration) { [weak self] in
            guard let self else { return }
            self.hole = nil
            self.activeSeconds = 0
            self.defaults.removeObject(forKey: Key.breakEndsAt)
            self.saveState()
            self.refreshMenu()
        }
        hole?.show()
        refreshMenu()
    }

    @objc private func dismissHole() { hole?.dismiss() }
    @objc private func forceBreak()  { startBreak() }
    @objc private func resetTimer()  { activeSeconds = 0; saveState(); refreshMenu() }
}

let test = CommandLine.arguments.contains("--test")
if test { Config.enableTestMode() }

let app = NSApplication.shared
let delegate = AppDelegate()
delegate.startWithBreak = test
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu-bar only
app.run()

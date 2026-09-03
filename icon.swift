// Renders the app icon (1024×1024 PNG). Run by build.sh; not part of the app.
import Cocoa

let size: CGFloat = 1024
let out = CommandLine.arguments[1]

let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
    let ctx = NSGraphicsContext.current!.cgContext
    let c = CGPoint(x: size / 2, y: size / 2)

    // macOS-style rounded square, deep-space gradient.
    let inset: CGFloat = size * 0.06
    let squircle = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset),
                                xRadius: size * 0.22, yRadius: size * 0.22)
    squircle.addClip()
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                        colors: [NSColor(red: 0.16, green: 0.10, blue: 0.30, alpha: 1).cgColor,
                                 NSColor(red: 0.02, green: 0.02, blue: 0.08, alpha: 1).cgColor] as CFArray,
                        locations: [0, 1])!
    ctx.drawRadialGradient(bg, startCenter: c, startRadius: 0, endCenter: c, endRadius: size * 0.75, options: [])

    // A few stars.
    srand48(7)
    for _ in 0..<70 {
        let p = CGPoint(x: CGFloat(drand48()) * size, y: CGFloat(drand48()) * size)
        let r = CGFloat(drand48()) * 3 + 1
        NSColor(white: 1, alpha: CGFloat(drand48()) * 0.6 + 0.2).setFill()
        NSBezierPath(ovalIn: CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)).fill()
    }

    // Accretion disk: tilted ellipse, warm gradient stroke, drawn behind the horizon.
    let rs = size * 0.17
    func disk(scaleY: CGFloat, width: CGFloat, alpha: CGFloat) {
        ctx.saveGState()
        ctx.translateBy(x: c.x, y: c.y)
        ctx.rotate(by: -0.38)
        ctx.scaleBy(x: 1, y: scaleY)
        let path = CGPath(ellipseIn: CGRect(x: -rs * 2.6, y: -rs * 2.6, width: rs * 5.2, height: rs * 5.2), transform: nil)
        ctx.addPath(path)
        ctx.setLineWidth(width)
        ctx.setStrokeColor(NSColor(red: 1.0, green: 0.62, blue: 0.30, alpha: alpha).cgColor)
        ctx.strokePath()
        ctx.restoreGState()
    }
    disk(scaleY: 0.22, width: size * 0.10, alpha: 0.35)
    disk(scaleY: 0.22, width: size * 0.045, alpha: 0.9)

    // Photon ring + event horizon.
    ctx.setStrokeColor(NSColor(red: 1.0, green: 0.75, blue: 0.45, alpha: 0.9).cgColor)
    ctx.setLineWidth(size * 0.012)
    ctx.addEllipse(in: CGRect(x: c.x - rs * 1.14, y: c.y - rs * 1.14, width: rs * 2.28, height: rs * 2.28))
    ctx.strokePath()
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.fillEllipse(in: CGRect(x: c.x - rs, y: c.y - rs, width: rs * 2, height: rs * 2))
    return true
}

let tiff = img.tiffRepresentation!
let png = NSBitmapImageRep(data: tiff)!.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: out))

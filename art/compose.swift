import AppKit
import CoreImage
// Composes "folded Chrome" icon variants at 1024 px plus a preview sheet.
let W = CommandLine.arguments[1]
let ci = CIContext()
func load(_ n: String) -> CIImage { CIImage(contentsOf: URL(fileURLWithPath: "\(W)/\(n)"))! }
func cg(_ i: CIImage, _ r: CGRect) -> CGImage { ci.createCGImage(i, from: r, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))! }
func savePNG(_ c: CGImage, _ n: String) {
    try! NSBitmapImageRep(cgImage: c).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(W)/\(n)"))
}
let S: CGFloat = 1024, mid = S / 2

// The logo, cut out of Chrome's icon as a circle (keeping its soft glow).
func logo(_ icon: String) -> CIImage {
    let src = load(icon)
    let mask = CIFilter(name: "CIRadialGradient", parameters: [
        "inputCenter": CIVector(x: 512, y: 512), "inputRadius0": 418, "inputRadius1": 440,
        "inputColor0": CIColor.white, "inputColor1": CIColor.clear])!.outputImage!.cropped(to: src.extent)
    return src.applyingFilter("CIBlendWithAlphaMask", parameters: ["inputBackgroundImage": CIImage.empty(), "inputMaskImage": mask])
        .cropped(to: CGRect(x: 72, y: 72, width: 880, height: 880))
}

// Folds the logo at a vertical hinge: each half becomes a trapezoid that is
// shorter at the hinge, like the panels of a half-open Duo seen from the front.
func folded(_ l: CIImage, cx: CGFloat, cy: CGFloat, outerH: CGFloat, hingeRatio: CGFloat, halfW: CGFloat, shade: CGFloat) -> CIImage {
    let e = l.extent
    let hh = outerH * hingeRatio
    func half(_ left: Bool) -> CIImage {
        let r = left ? CGRect(x: e.minX, y: e.minY, width: e.width / 2, height: e.height)
                     : CGRect(x: e.midX, y: e.minY, width: e.width / 2, height: e.height)
        let piece = l.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        let xo = left ? cx - halfW : cx + halfW
        let tl = left ? CGPoint(x: xo, y: cy + outerH / 2) : CGPoint(x: cx, y: cy + hh / 2)
        let tr = left ? CGPoint(x: cx, y: cy + hh / 2) : CGPoint(x: xo, y: cy + outerH / 2)
        let bl = left ? CGPoint(x: xo, y: cy - outerH / 2) : CGPoint(x: cx, y: cy - hh / 2)
        let br = left ? CGPoint(x: cx, y: cy - hh / 2) : CGPoint(x: xo, y: cy - outerH / 2)
        var out = piece.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": CIVector(cgPoint: tl), "inputTopRight": CIVector(cgPoint: tr),
            "inputBottomLeft": CIVector(cgPoint: bl), "inputBottomRight": CIVector(cgPoint: br)])
        // Darken toward the hinge, a little more on the right panel (light from the left).
        let k = left ? shade * 0.5 : shade * 1.5
        let g = CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: cx, y: 0), "inputPoint1": CIVector(x: xo, y: 0),
            "inputColor0": CIColor(red: 1 - k, green: 1 - k, blue: 1 - k), "inputColor1": CIColor.white])!.outputImage!
        out = g.cropped(to: out.extent).applyingFilter("CIMultiplyCompositing", parameters: ["inputBackgroundImage": out])
            .applyingFilter("CISourceInCompositing", parameters: ["inputBackgroundImage": out])
        return out
    }
    return half(true).composited(over: half(false))
}

func glyph(color: NSColor, width: CGFloat) -> (CIImage, CGRect) {
    let cfg = NSImage.SymbolConfiguration(pointSize: 600, weight: .light)
    let img = NSImage(systemSymbolName: "iphone.duo.open.partial.landscape", accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
    let scale = width / img.size.width
    let size = CGSize(width: img.size.width * scale, height: img.size.height * scale)
    let rect = CGRect(x: mid - size.width / 2, y: mid - size.height / 2, width: size.width, height: size.height)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: rect)
    NSGraphicsContext.restoreGraphicsState()
    let shape = CIImage(cgImage: rep.cgImage!)
    let c = CIColor(color: color)!
    return (CIImage(color: c).cropped(to: shape.extent).applyingFilter("CISourceInCompositing", parameters: ["inputBackgroundImage": shape]), rect)
}

func crease(cx: CGFloat, cy: CGFloat, h: CGFloat, alpha: CGFloat) -> CIImage {
    CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: alpha)).cropped(to: CGRect(x: cx - 1.5, y: cy - h / 2, width: 3, height: h))
        .applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 2])
}

let canvas = CGRect(x: 0, y: 0, width: S, height: S)
func bg(_ c: CIColor) -> CIImage { CIImage(color: c).cropped(to: canvas) }
let white = CIColor(red: 1, green: 1, blue: 1), darkBG = CIColor(red: 0.075, green: 0.078, blue: 0.09)
let light = logo("chrome-light.png"), dark = logo("chrome-dark.png")

var variants: [(String, CIImage)] = []
// A: just the folded logo, large.
do {
    let f = folded(light, cx: mid, cy: mid, outerH: 800, hingeRatio: 0.78, halfW: 360, shade: 0.16)
    variants.append(("A-folded", crease(cx: mid, cy: mid, h: 800 * 0.86 - 40, alpha: 0.10).composited(over: f).composited(over: bg(white))))
}
// B: the folded logo inside the Duo glyph's frame.
do {
    let (g, _) = glyph(color: NSColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1), width: 900)
    let f = folded(light, cx: mid, cy: mid + 2, outerH: 600, hingeRatio: 0.78, halfW: 262, shade: 0.16)
    variants.append(("B-frame", g.composited(over: crease(cx: mid, cy: mid, h: 450, alpha: 0.10).composited(over: f)).composited(over: bg(white))))
}
// C: dark version of B.
do {
    let (g, _) = glyph(color: NSColor(srgbRed: 0.86, green: 0.87, blue: 0.9, alpha: 1), width: 900)
    let f = folded(dark, cx: mid, cy: mid + 2, outerH: 600, hingeRatio: 0.78, halfW: 262, shade: 0.22)
    variants.append(("C-frame-dark", g.composited(over: f).composited(over: bg(darkBG))))
}
// D: big folded logo with a small Duo glyph badge.
do {
    let f = folded(light, cx: mid, cy: mid + 40, outerH: 700, hingeRatio: 0.78, halfW: 315, shade: 0.16)
    let (g, r) = glyph(color: NSColor(srgbRed: 0.13, green: 0.13, blue: 0.15, alpha: 1), width: 230)
    let badge = g.transformed(by: CGAffineTransform(translationX: 0, y: -(r.midY - 125)))
    variants.append(("D-badge", badge.composited(over: crease(cx: mid, cy: mid + 40, h: 560, alpha: 0.10).composited(over: f)).composited(over: bg(white))))
}

for (n, i) in variants { savePNG(cg(i, canvas), "icon-\(n).png") }

// Preview sheet: each icon masked as iOS would, at 300 px, on a mid-grey.
let cell: CGFloat = 300, gap: CGFloat = 40
let sheetW = CGFloat(variants.count) * (cell + gap) + gap, sheetH = cell + 2 * gap
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(sheetW), pixelsHigh: Int(sheetH), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor(srgbRed: 0.55, green: 0.57, blue: 0.62, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: sheetW, height: sheetH).fill()
for (k, (_, i)) in variants.enumerated() {
    let r = NSRect(x: gap + CGFloat(k) * (cell + gap), y: gap, width: cell, height: cell)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(roundedRect: r, xRadius: cell * 0.2237, yRadius: cell * 0.2237).addClip()
    NSImage(cgImage: cg(i, canvas), size: r.size).draw(in: r)
    NSGraphicsContext.restoreGraphicsState()
}
NSGraphicsContext.restoreGraphicsState()
savePNG(rep.cgImage!, "preview.png")
print("ok")

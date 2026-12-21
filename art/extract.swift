import AppKit
// Extracts the AppIcon renditions from an Assets.car with CoreUI, and renders
// the Duo SF Symbol, as PNGs in the output folder.
let args = CommandLine.arguments
let car = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
dlopen("/System/Library/PrivateFrameworks/CoreUI.framework/CoreUI", RTLD_NOW)
func save(_ cg: CGImage, _ name: String) {
    let rep = NSBitmapImageRep(cgImage: cg)
    try! rep.representation(using: .png, properties: [:])!.write(to: out.appendingPathComponent(name))
    print("saved", name, cg.width, cg.height)
}
let cls = NSClassFromString("CUICatalog") as! NSObject.Type
let cat = cls.perform(NSSelectorFromString("alloc")).takeUnretainedValue()
    .perform(NSSelectorFromString("initWithURL:error:"), with: car, with: nil)!.takeUnretainedValue() as! NSObject
let imgs = cat.perform(NSSelectorFromString("imagesWithName:"), with: "AppIcon")!.takeUnretainedValue() as! [NSObject]
var seen = Set<String>()
for i in imgs {
    let rn = (i.value(forKey: "renditionName") as? String) ?? "x"
    guard rn.contains("1024"), !seen.contains(rn) else { continue }
    seen.insert(rn)
    let tag = rn.contains("Dark") ? "dark" : rn.contains("Tintable") ? "tinted" : "light"
    if let im = i.perform(NSSelectorFromString("image"))?.takeUnretainedValue() { save(im as! CGImage, "chrome-\(tag).png") }
}
for name in ["iphone.duo.open.partial.landscape", "iphone.duo.open.landscape"] {
    let cfg = NSImage.SymbolConfiguration(pointSize: 600, weight: .regular)
    let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
    var r = CGRect(origin: .zero, size: img.size)
    let cg = img.cgImage(forProposedRect: &r, context: nil, hints: nil)!
    save(cg, "\(name).png")
}

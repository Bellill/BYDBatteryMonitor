import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let size = 1024
let width = CGFloat(size)
let height = CGFloat(size)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else {
    fatalError("无法初始化 CoreGraphics 画布")
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)

func makeGradient(_ colors: [(CGFloat, CGFloat, CGFloat, CGFloat)], locations: [CGFloat]) -> CGGradient {
    let cgColors = colors.map { CGColor(colorSpace: colorSpace, components: [$0.0, $0.1, $0.2, $0.3])! } as CFArray
    return CGGradient(colorsSpace: colorSpace, colors: cgColors, locations: locations)!
}

// 1. 深空墨蓝渐变底板
let bgGrad = makeGradient([
    (0.07, 0.14, 0.21, 1.0),
    (0.03, 0.06, 0.10, 1.0)
], locations: [0.0, 1.0])
ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: height), end: CGPoint(x: width, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

// 中心翡翠绿环境柔光
let glowGrad = makeGradient([
    (0.07, 0.75, 0.50, 0.26),
    (0.06, 0.55, 0.65, 0.08),
    (0.03, 0.06, 0.10, 0.0)
], locations: [0.0, 0.55, 1.0])
ctx.drawRadialGradient(
    glowGrad,
    startCenter: CGPoint(x: 512, y: 510),
    startRadius: 20,
    endCenter: CGPoint(x: 512, y: 510),
    endRadius: 470,
    options: []
)

let center = CGPoint(x: 512, y: 515)
let gaugeRadius: CGFloat = 352
let startAngle: CGFloat = 7.0 * .pi / 6.0     // 左下 210° (8点钟方向)
let fullEndAngle: CGFloat = -.pi / 6.0        // 右下 -30° (4点钟方向)
let activeEndAngle: CGFloat = startAngle - (240.0 * 0.84) * .pi / 180.0

// 2. 外圈精密刻度线 (每 12° 一格，共 21 格)
for i in 0...20 {
    let deg = 210.0 - Double(i) * 12.0
    let rad = CGFloat(deg * .pi / 180.0)
    let isMajor = (i % 5 == 0)
    let rInner: CGFloat = isMajor ? 412 : 418
    let rOuter: CGFloat = isMajor ? 440 : 434
    let p1 = CGPoint(x: center.x + cos(rad) * rInner, y: center.y + sin(rad) * rInner)
    let p2 = CGPoint(x: center.x + cos(rad) * rOuter, y: center.y + sin(rad) * rOuter)

    ctx.saveGState()
    ctx.setLineCap(.round)
    ctx.setLineWidth(isMajor ? 10 : 6)
    if Double(i) <= 20.0 * 0.84 {
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.14, 0.86, 0.64, isMajor ? 0.88 : 0.50])!)
    } else {
        ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.14])!)
    }
    ctx.move(to: p1)
    ctx.addLine(to: p2)
    ctx.strokePath()
    ctx.restoreGState()
}

// 3. 240° 仪表底槽
ctx.saveGState()
ctx.addArc(center: center, radius: gaugeRadius, startAngle: startAngle, endAngle: fullEndAngle, clockwise: true)
ctx.setLineWidth(58)
ctx.setLineCap(.round)
ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.09])!)
ctx.strokePath()
ctx.restoreGState()

// 4. 240° 翡翠 -> 青蓝高能渐变主弧
ctx.saveGState()
ctx.addArc(center: center, radius: gaugeRadius, startAngle: startAngle, endAngle: activeEndAngle, clockwise: true)
ctx.setLineWidth(58)
ctx.setLineCap(.round)
ctx.replacePathWithStrokedPath()
ctx.clip()

let arcGrad = makeGradient([
    (0.07, 0.76, 0.48, 1.0),
    (0.10, 0.90, 0.72, 1.0),
    (0.14, 0.64, 0.98, 1.0)
], locations: [0.0, 0.55, 1.0])
ctx.drawLinearGradient(arcGrad, start: CGPoint(x: 140, y: 320), end: CGPoint(x: 884, y: 680), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
ctx.restoreGState()

// 5. 中心磷酸铁锂电池模组框体
let bodyRect = CGRect(x: 392, y: 365, width: 240, height: 278)
let bodyPath = CGPath(roundedRect: bodyRect, cornerWidth: 44, cornerHeight: 44, transform: nil)

ctx.saveGState()
ctx.addPath(bodyPath)
ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.06, 0.14, 0.20, 0.95])!)
ctx.fillPath()

ctx.addPath(bodyPath)
ctx.setLineWidth(11)
ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.18, 0.88, 0.66, 0.90])!)
ctx.strokePath()
ctx.restoreGState()

// 电池顶部正极极柱帽
let capRect = CGRect(x: 464, y: 653, width: 96, height: 24)
let capPath = CGPath(roundedRect: capRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
ctx.saveGState()
ctx.addPath(capPath)
ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.18, 0.88, 0.66, 0.92])!)
ctx.fillPath()
ctx.restoreGState()

// 电池内部 3 组均衡电芯能量格
let cellGrad = makeGradient([
    (0.07, 0.75, 0.49, 1.0),
    (0.13, 0.86, 0.72, 1.0)
], locations: [0.0, 1.0])

for row in 0..<3 {
    let cellY = CGFloat(397 + row * 74)
    let cellRect = CGRect(x: 424, y: cellY, width: 176, height: 50)
    let cellPath = CGPath(roundedRect: cellRect, cornerWidth: 15, cornerHeight: 15, transform: nil)
    ctx.saveGState()
    ctx.addPath(cellPath)
    ctx.clip()
    ctx.drawLinearGradient(cellGrad, start: CGPoint(x: cellRect.minX, y: cellRect.midY), end: CGPoint(x: cellRect.maxX, y: cellRect.midY), options: [])
    ctx.restoreGState()
}

// 6. 底部仪表开口处高能闪电徽章
let badgeCenter = CGPoint(x: 512, y: 215)
let badgeRadius: CGFloat = 78

ctx.saveGState()
ctx.addArc(center: badgeCenter, radius: badgeRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.clip()
let badgeGrad = makeGradient([
    (0.12, 0.66, 0.98, 1.0),
    (0.07, 0.76, 0.52, 1.0)
], locations: [0.0, 1.0])
ctx.drawLinearGradient(badgeGrad, start: CGPoint(x: 434, y: 293), end: CGPoint(x: 590, y: 137), options: [])
ctx.restoreGState()

ctx.saveGState()
ctx.addArc(center: badgeCenter, radius: badgeRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
ctx.setLineWidth(6)
ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.25])!)
ctx.strokePath()
ctx.restoreGState()

// 闪电几何路径
let bolt = CGMutablePath()
bolt.move(to: CGPoint(x: 524, y: 266))
bolt.addLine(to: CGPoint(x: 478, y: 210))
bolt.addLine(to: CGPoint(x: 511, y: 210))
bolt.addLine(to: CGPoint(x: 498, y: 162))
bolt.addLine(to: CGPoint(x: 548, y: 220))
bolt.addLine(to: CGPoint(x: 515, y: 220))
bolt.closeSubpath()

ctx.saveGState()
ctx.addPath(bolt)
ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.98])!)
ctx.fillPath()
ctx.restoreGState()

guard let cgImage = ctx.makeImage() else {
    fatalError("生成 CGImage 失败")
}

let contentsJSON = """
{
  "images" : [
    {
      "filename" : "AppIcon.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""

let fm = FileManager.default
let iconDirs = [
    "BYDBatteryMonitor/Assets.xcassets/AppIcon.appiconset",
    "BYDBatteryWidget/Assets.xcassets/AppIcon.appiconset"
]

for dir in iconDirs {
    let dirURL = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(dir, isDirectory: true)
    try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)
    let pngURL = dirURL.appendingPathComponent("AppIcon.png")
    guard let dest = CGImageDestinationCreateWithURL(pngURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("无法写入 \(pngURL.path)")
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    if !CGImageDestinationFinalize(dest) {
        fatalError("导出 PNG 失败: \(pngURL.path)")
    }
    let jsonURL = dirURL.appendingPathComponent("Contents.json")
    try contentsJSON.data(using: .utf8)!.write(to: jsonURL, options: .atomic)
    print("已生成图标: \(pngURL.path)")
}

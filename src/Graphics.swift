import AppKit
import Foundation

/// 垂直滚动流的容器（顶部对齐坐标）：设置窗口单长页面用
final class SettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

final class SettingsFlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}

// MARK: - SVG 渲染（直接解析 path，矢量无依赖）

/// 极简 SVG path 解析器，支持 M/m L/l H/h V/v C/c S/s A/a Z/z
enum SVGPath {
    static func parse(_ d: String) -> CGPath? {
        let path = CGMutablePath()
        var i = d.startIndex
        var cmd: Character = "M"
        var cur = CGPoint.zero
        var start = CGPoint.zero
        var lastCtrl: CGPoint?

        func skipSep() {
            while i < d.endIndex, d[i] == " " || d[i] == "," || d[i] == "\n" || d[i] == "\r" || d[i] == "\t" {
                i = d.index(after: i)
            }
        }

        func readNum() -> Double? {
            skipSep()
            var s = ""
            var seenDot = false, seenE = false
            while i < d.endIndex {
                let c = d[i]
                if c.isNumber {
                    s.append(c)
                } else if c == ".", !seenDot, !seenE {
                    seenDot = true; s.append(c)
                } else if (c == "e" || c == "E"), !seenE {
                    seenE = true; s.append(c)
                    let n = d.index(after: i)
                    if n < d.endIndex, d[n] == "+" || d[n] == "-" { s.append(d[n]); i = n }
                } else if (c == "-" || c == "+"), s.isEmpty {
                    s.append(c)
                } else {
                    break
                }
                i = d.index(after: i)
            }
            return s.isEmpty ? nil : Double(s)
        }

        func readFlag() -> Bool? {
            skipSep()
            guard i < d.endIndex else { return nil }
            let c = d[i]
            guard c == "0" || c == "1" else { return nil }
            i = d.index(after: i)
            return c == "1"
        }

        while i < d.endIndex {
            skipSep()
            if i >= d.endIndex { break }
            let c = d[i]
            if c.isLetter {
                cmd = c
                i = d.index(after: i)
                if c != "S", c != "s" { lastCtrl = nil }
            }
            switch cmd {
            case "M", "m":
                guard let x = readNum(), let y = readNum() else { return nil }
                let p = cmd == "m" ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.move(to: p); cur = p; start = p
                cmd = (cmd == "m") ? "l" : "L"
            case "L", "l":
                guard let x = readNum(), let y = readNum() else { return nil }
                let p = cmd == "l" ? CGPoint(x: cur.x + x, y: cur.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: p); cur = p
            case "H", "h":
                guard let x = readNum() else { return nil }
                let p = CGPoint(x: cmd == "h" ? cur.x + x : x, y: cur.y)
                path.addLine(to: p); cur = p
            case "V", "v":
                guard let y = readNum() else { return nil }
                let p = CGPoint(x: cur.x, y: cmd == "v" ? cur.y + y : y)
                path.addLine(to: p); cur = p
            case "C", "c":
                guard let x1 = readNum(), let y1 = readNum(),
                      let x2 = readNum(), let y2 = readNum(),
                      let x = readNum(), let y = readNum() else { return nil }
                let rel = cmd == "c"
                let c1 = CGPoint(x: rel ? cur.x + x1 : x1, y: rel ? cur.y + y1 : y1)
                let c2 = CGPoint(x: rel ? cur.x + x2 : x2, y: rel ? cur.y + y2 : y2)
                let p  = CGPoint(x: rel ? cur.x + x : x,   y: rel ? cur.y + y : y)
                path.addCurve(to: p, control1: c1, control2: c2)
                lastCtrl = c2; cur = p
            case "S", "s":
                guard let x2 = readNum(), let y2 = readNum(),
                      let x = readNum(), let y = readNum() else { return nil }
                let rel = cmd == "s"
                let c1 = lastCtrl.map { CGPoint(x: 2 * cur.x - $0.x, y: 2 * cur.y - $0.y) } ?? cur
                let c2 = CGPoint(x: rel ? cur.x + x2 : x2, y: rel ? cur.y + y2 : y2)
                let p  = CGPoint(x: rel ? cur.x + x : x,   y: rel ? cur.y + y : y)
                path.addCurve(to: p, control1: c1, control2: c2)
                lastCtrl = c2; cur = p
            case "A", "a":
                guard let rx = readNum(), let ry = readNum(), let rot = readNum(),
                      let laf = readFlag(), let sf = readFlag(),
                      let x = readNum(), let y = readNum() else { return nil }
                let rel = cmd == "a"
                let p = CGPoint(x: rel ? cur.x + x : x, y: rel ? cur.y + y : y)
                addArc(path, from: cur, rx: rx, ry: ry, rot: rot, largeArc: laf, sweep: sf, to: p)
                cur = p
            case "Z", "z":
                path.closeSubpath(); cur = start
            default:
                return nil
            }
        }
        return path
    }

    private static func addArc(_ path: CGMutablePath, from p0: CGPoint, rx inRx: Double, ry inRy: Double,
                               rot: Double, largeArc: Bool, sweep: Bool, to p1: CGPoint) {
        if p0 == p1 { return }
        var rx = abs(inRx), ry = abs(inRy)
        if rx == 0 || ry == 0 { path.addLine(to: p1); return }
        if path.isEmpty { path.move(to: p0) }
        let phi = rot * .pi / 180
        let cosP = cos(phi), sinP = sin(phi)
        let dx2 = (p0.x - p1.x) / 2, dy2 = (p0.y - p1.y) / 2
        let x1p = cosP * dx2 + sinP * dy2
        let y1p = -sinP * dx2 + cosP * dy2
        var rxs = rx * rx, rys = ry * ry
        let lambda = (x1p * x1p) / rxs + (y1p * y1p) / rys
        if lambda > 1 { let s = sqrt(lambda); rx *= s; ry *= s; rxs = rx * rx; rys = ry * ry }
        let num = rxs * rys - rxs * (y1p * y1p) - rys * (x1p * x1p)
        let den = rxs * (y1p * y1p) + rys * (x1p * x1p)
        var coef = sqrt(max(0, num / den))
        if largeArc == sweep { coef = -coef }
        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * -(ry * x1p / rx)
        let cx = cosP * cxp - sinP * cyp + (p0.x + p1.x) / 2
        let cy = sinP * cxp + cosP * cyp + (p0.y + p1.y) / 2
        let theta1 = atan2((y1p - cyp) / ry, (x1p - cxp) / rx)
        let theta2 = atan2((-y1p - cyp) / ry, (-x1p - cxp) / rx)
        var dtheta = theta2 - theta1
        if !sweep, dtheta > 0 { dtheta -= 2 * .pi }
        if sweep, dtheta < 0 { dtheta += 2 * .pi }
        let segs = max(1, Int(ceil(abs(dtheta) / (.pi / 2))))
        let delta = dtheta / Double(segs)
        let t = 4.0 / 3.0 * tan(delta / 4)
        for k in 0..<segs {
            let th1 = theta1 + Double(k) * delta
            let th2 = th1 + delta
            let c1 = cos(th1), s1 = sin(th1), c2 = cos(th2), s2 = sin(th2)
            let px2 = cx + rx * c2 * cosP - ry * s2 * sinP
            let py2 = cy + rx * c2 * sinP + ry * s2 * cosP
            let dx1 = -rx * s1, dy1 = ry * c1
            let dx2 = -rx * s2, dy2 = ry * c2
            path.addCurve(to: CGPoint(x: px2, y: py2),
                          control1: CGPoint(x: cx + rx * c1 * cosP - ry * s1 * sinP + t * (dx1 * cosP - dy1 * sinP),
                                            y: cy + rx * c1 * sinP + ry * s1 * cosP + t * (dx1 * sinP + dy1 * cosP)),
                          control2: CGPoint(x: px2 - t * (dx2 * cosP - dy2 * sinP),
                                            y: py2 - t * (dx2 * sinP + dy2 * cosP)))
        }
    }
}

// MARK: - 图标与 PNG 工具

/// 使用系统中立的用量图标，不分发第三方品牌资源。
func loadStatusIcon(pointSize: CGFloat = 18) -> NSImage? {
    let img = NSImage(systemSymbolName: "gauge", accessibilityDescription: "Quota")
        ?? NSImage(systemSymbolName: "chart.bar", accessibilityDescription: "Quota")
    img?.isTemplate = true
    img?.size = NSSize(width: pointSize, height: pointSize)
    return img
}

/// 从任意 SVG 文件渲染成 NSImage（黑色填充），用于 `--make-icns` 生成桌面图标
func renderSVGFile(_ path: String, size: CGFloat) -> NSImage? {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
    let vb = (try? NSRegularExpression(pattern: #"viewBox\s*=\s*"([^"]+)""#))
        .flatMap { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) }
        .flatMap { Range($0.range(at: 1), in: text) }
        .flatMap { text[$0].split(whereSeparator: { !$0.isNumber && $0 != "." && $0 != "-" }).compactMap { Double($0) } }
    guard let v = vb, v.count == 4 else { return nil }
    let ds = (try? NSRegularExpression(pattern: #"\sd\s*=\s*"([^"]+)""#)).map { re in
        re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    } ?? []
    let paths = ds.compactMap { SVGPath.parse($0) }
    guard !paths.isEmpty else { return nil }
    let img = NSImage(size: NSSize(width: size, height: size))
    img.lockFocus()
    if let ctx = NSGraphicsContext.current?.cgContext {
        ctx.setFillColor(NSColor.black.cgColor)
        let scale = min(size / v[2], size / v[3])
        let offX = (size - v[2] * scale) / 2
        let offY = size - (size - v[3] * scale) / 2
        ctx.translateBy(x: offX, y: offY)
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -v[0], y: -v[1])
        for p in paths { ctx.addPath(p) }
        ctx.fillPath(using: .winding)
    }
    img.unlockFocus()
    return img
}

func savePNG(_ img: NSImage, path: String) -> Bool {
    guard let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil),
          let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                     "public.png" as CFString, 1, nil) else { return false }
    CGImageDestinationAddImage(dest, cg, nil)
    return CGImageDestinationFinalize(dest)
}

/// 把图标光栅化成 RGBA 缓冲，用于自检 / ASCII 预览
func iconBitmap() -> (Int, Int, [UInt8])? {
    guard let img = loadStatusIcon(pointSize: 36),
          let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = cg.width, h = cg.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                        bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    ctx?.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (w, h, buf)
}

// MARK: - 电量样式进度条

final class BarView: NSView {
    var percent: Double = 0 { didSet { needsDisplay = true } }
    var color: NSColor = .controlAccentColor { didSet { needsDisplay = true } }
    var labelText: String = "" { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let trackH: CGFloat = 24
        let insetL: CGFloat = 14
        let insetR: CGFloat = 16
        let nubW: CGFloat = 4, nubGap: CGFloat = 2, nubH: CGFloat = 9

        let shellR = bounds.width - insetR - nubW - nubGap
        let r = NSRect(x: insetL,
                       y: (bounds.height - trackH) / 2,
                       width: shellR - insetL,
                       height: trackH)
        let pctVal = max(0, min(1, percent / 100))
        let tint = color

        let shellRadius: CGFloat = 6
        let shellPath = NSBezierPath(roundedRect: r, xRadius: shellRadius, yRadius: shellRadius)
        shellPath.lineWidth = 1.2
        batteryOutline.setStroke()
        shellPath.stroke()

        batteryOutline.setFill()
        NSBezierPath(roundedRect: NSRect(x: r.maxX + nubGap,
                                         y: r.midY - nubH / 2,
                                         width: nubW, height: nubH),
                     xRadius: 1.5, yRadius: 1.5).fill()

        let gap: CGFloat = 2.5
        let innerH = trackH - gap * 2
        let innerR = NSRect(x: r.minX + gap,
                            y: r.minY + gap,
                            width: r.width - gap * 2,
                            height: innerH)
        let innerRadius: CGFloat = shellRadius - gap
        let w = pctVal * innerR.width
        let fill = NSRect(x: innerR.minX, y: innerR.minY, width: max(0, w), height: innerH)

        if w > 1 {
            let fillPath = NSBezierPath(roundedRect: fill, xRadius: innerRadius, yRadius: innerRadius)
            let top = tint.blended(withFraction: 0.16, of: .white) ?? tint
            if let g = NSGradient(starting: top, ending: tint) {
                NSGraphicsContext.current?.saveGraphicsState()
                fillPath.setClip()
                g.draw(in: fill, angle: 90)
                NSGraphicsContext.current?.restoreGraphicsState()
            } else {
                tint.setFill()
                fillPath.fill()
            }
        }

        var textX: CGFloat = 0
        if !labelText.isEmpty {
            let font = NSFont.boldSystemFont(ofSize: 13)
            let isDark = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let inkColor = isDark ? NSColor.white : barTextTint(forRemain: percent)
            let haloColor = isDark ? NSColor.black.withAlphaComponent(0.45) : NSColor.white
            let fillAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: inkColor]
            let haloAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .strokeColor: haloColor,
                .strokeWidth: isDark ? 10.0 : 6.0
            ]
            let str = NSAttributedString(string: labelText, attributes: fillAttrs)
            let ring = NSAttributedString(string: labelText, attributes: haloAttrs)
            let tsz = str.size()
            let textRightPad: CGFloat = 5
            textX = innerR.maxX - tsz.width - textRightPad
            let textY = innerR.midY - tsz.height / 2
            ring.draw(at: NSPoint(x: textX, y: textY))
            str.draw(at: NSPoint(x: textX, y: textY))
        }

        let iconW: CGFloat = 12, iconH: CGFloat = 14
        if w >= iconW + 6,
           let icon = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil) {
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .bold)
            let sized = icon.withSymbolConfiguration(config) ?? icon
            let tinted = sized.copy() as! NSImage
            tinted.lockFocus()
            NSColor.white.setFill()
            NSRect(x: 0, y: 0, width: tinted.size.width, height: tinted.size.height).fill(using: .sourceAtop)
            tinted.unlockFocus()

            let iconNearX = textX - iconW - 4
            let iconInsideX = fill.maxX - iconW - 4
            let iconX = max(min(iconNearX, iconInsideX), innerR.minX + 2)
            let iconY = innerR.midY - iconH / 2
            tinted.draw(in: NSRect(x: iconX, y: iconY, width: iconW, height: iconH))
        }
    }
}

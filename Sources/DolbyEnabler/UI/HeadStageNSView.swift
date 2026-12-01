import AppKit

/// Polar top-down visualization of the 7.1.4 speaker map with speaker icons
/// (Midrange speakers, Overhead Tweeters, and Single Rear Woofer) + live head orientation.
public final class HeadStageNSView: NSView {
    public var yawDegrees: Double = 0 { didSet { needsDisplay = true } }
    public var pitchDegrees: Double = 0 { didSet { needsDisplay = true } }
    public var rollDegrees: Double = 0 { didSet { needsDisplay = true } }
    public var isTracking: Bool = false { didSet { needsDisplay = true } }
    public var activeTestLabel: String = "" { didSet { needsDisplay = true } }

    public override var isFlipped: Bool { false }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let w = bounds.width
        let h = bounds.height
        let size = min(w, h)
        let center = CGPoint(x: w / 2.0, y: h / 2.0 + 4)
        let earRadius = size * 0.37
        let heightRadius = size * 0.22

        // Soft card background
        NSColor.controlBackgroundColor.withAlphaComponent(0.6).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()

        // Outer midrange ring
        ctx.setStrokeColor(NSColor.secondaryLabelColor.withAlphaComponent(0.20).cgColor)
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: CGRect(x: center.x - earRadius, y: center.y - earRadius, width: earRadius * 2, height: earRadius * 2))

        // Inner tweeter dashed ring
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.systemPurple.withAlphaComponent(0.25).cgColor)
        ctx.setLineWidth(1.0)
        ctx.setLineDash(phase: 0, lengths: [4, 4])
        ctx.strokeEllipse(in: CGRect(x: center.x - heightRadius, y: center.y - heightRadius, width: heightRadius * 2, height: heightRadius * 2))
        ctx.restoreGState()

        // Crosshairs
        ctx.setStrokeColor(NSColor.secondaryLabelColor.withAlphaComponent(0.10).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: center.x - earRadius, y: center.y))
        ctx.addLine(to: CGPoint(x: center.x + earRadius, y: center.y))
        ctx.move(to: CGPoint(x: center.x, y: center.y - earRadius))
        ctx.addLine(to: CGPoint(x: center.x, y: center.y + earRadius))
        ctx.strokePath()

        // Listener head + FOV cone rotated by yawDegrees
        ctx.saveGState()
        let pitchShift = CGFloat(pitchDegrees * 0.35)
        ctx.translateBy(x: center.x, y: center.y + pitchShift)
        ctx.rotate(by: CGFloat(yawDegrees * .pi / 180.0))

        let coneRadius = earRadius * 0.58
        let accent = isTracking ? NSColor.systemGreen : NSColor.controlAccentColor
        ctx.setFillColor(accent.withAlphaComponent(0.20).cgColor)
        ctx.move(to: .zero)
        ctx.addArc(center: .zero, radius: coneRadius, startAngle: .pi / 2 - 0.48, endAngle: .pi / 2 + 0.48, clockwise: false)
        ctx.closePath()
        ctx.fillPath()

        let headR: CGFloat = 15
        ctx.setFillColor(NSColor.windowBackgroundColor.cgColor)
        ctx.fillEllipse(in: CGRect(x: -headR, y: -headR, width: headR * 2, height: headR * 2))
        ctx.setStrokeColor((isTracking ? NSColor.systemGreen : NSColor.secondaryLabelColor).cgColor)
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: CGRect(x: -headR, y: -headR, width: headR * 2, height: headR * 2))

        if let headIcon = tintedSymbol("headphones", size: 14, color: isTracking ? .systemGreen : .labelColor) {
            let sz = headIcon.size
            headIcon.draw(in: CGRect(x: -sz.width / 2, y: -sz.height / 2, width: sz.width, height: sz.height))
        }

        // Forward nose tick
        ctx.setFillColor(accent.cgColor)
        ctx.fill(CGRect(x: -2.0, y: headR - 1, width: 4.0, height: 8))
        ctx.restoreGState()

        // Draw 7.1.4 speakers with SF Symbol speaker icons
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.0, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let activeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.0, weight: .bold),
            .foregroundColor: NSColor.systemGreen
        ]

        for ch in SpatialAudioEngine.atmos714Channels {
            let isTweeter = ch.elevationDeg > 10
            let isWoofer = ch.isLFE
            let isCloseCenter = ch.label == "C"
            let r = (isTweeter || isCloseCenter) ? heightRadius : (isWoofer ? earRadius * 0.92 : earRadius)
            let rad = Double(ch.azimuthDeg) * .pi / 180.0
            let sx = center.x + CGFloat(sin(rad)) * r
            let sy = center.y + CGFloat(cos(rad)) * r
            let isHighlighted = !activeTestLabel.isEmpty && activeTestLabel == ch.label

            let tint: NSColor = isHighlighted
                ? .systemGreen
                : (isTweeter ? .systemPurple : (isWoofer ? .systemOrange : .controlAccentColor))

            let symbolName = isWoofer ? "hifispeaker.fill" : (isTweeter ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
            let iconPt: CGFloat = isHighlighted ? 17 : (isWoofer ? 16 : (isTweeter ? 12.5 : 14))

            // Subtle badge behind speaker icon
            let badgeR: CGFloat = isHighlighted ? 12 : 9.5
            ctx.setFillColor(NSColor.windowBackgroundColor.withAlphaComponent(0.92).cgColor)
            ctx.fillEllipse(in: CGRect(x: sx - badgeR, y: sy - badgeR, width: badgeR * 2, height: badgeR * 2))
            ctx.setStrokeColor(tint.withAlphaComponent(isHighlighted ? 0.95 : 0.35).cgColor)
            ctx.setLineWidth(isHighlighted ? 1.8 : 1.0)
            ctx.strokeEllipse(in: CGRect(x: sx - badgeR, y: sy - badgeR, width: badgeR * 2, height: badgeR * 2))

            if let icon = tintedSymbol(symbolName, size: iconPt, color: tint) {
                let isz = icon.size
                icon.draw(in: CGRect(x: sx - isz.width / 2, y: sy - isz.height / 2, width: isz.width, height: isz.height))
            }

            let title: String
            switch ch.label {
            case "C": title = "C (Vocal)"
            case "L": title = "L (Instrument)"
            case "R": title = "R (Instrument)"
            default:  title = "SUB (Bass)"
            }
            let str = NSAttributedString(string: title, attributes: isHighlighted ? activeAttrs : labelAttrs)
            let strSize = str.size()
            let labelY = isWoofer ? (sy + badgeR + 2) : (sy - badgeR - strSize.height - 1)
            str.draw(at: CGPoint(x: sx - strSize.width / 2, y: labelY))
        }

        // Clean bottom legend
        let legend = NSAttributedString(
            string: "Blue: Front Speakers (L, C, R)   •   Orange: Rear Woofer (Bass)",
            attributes: [.font: NSFont.systemFont(ofSize: 9.0, weight: .medium), .foregroundColor: NSColor.tertiaryLabelColor]
        )
        let lSize = legend.size()
        legend.draw(at: CGPoint(x: (w - lSize.width) / 2, y: 6))
    }

    private func tintedSymbol(_ name: String, size: CGFloat, color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
            return nil
        }
        let tinted = NSImage(size: base.size)
        tinted.lockFocus()
        color.set()
        let rect = NSRect(origin: .zero, size: base.size)
        base.draw(in: rect)
        rect.fill(using: .sourceIn)
        tinted.unlockFocus()
        return tinted
    }
}

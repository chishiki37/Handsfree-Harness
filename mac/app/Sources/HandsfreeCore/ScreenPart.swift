import Foundation

/// A part of the screen the user selects for their next question.
public enum ScreenPart {
    /// Smaller than this was a click, not a selection.
    public static let smallest = 8.0

    /// The rectangle between where the drag began and where it is, in any
    /// direction; nil when it is too small to mean anything.
    public static func rect(from a: CGPoint, to b: CGPoint) -> CGRect? {
        let r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        return Double(r.width) >= smallest && Double(r.height) >= smallest ? r : nil
    }

    /// `rect` (global points) in the frame's pixels: left, top, right, bottom.
    /// Nil when the frame does not show it.
    public static func box(_ rect: CGRect, in m: Mapping) -> [Int]? {
        let d = m.display
        let kx = Double(m.shotW) / d.widthPt, ky = Double(m.shotH) / d.heightPt
        let left = max(0, Int(((Double(rect.minX) - d.x) * kx).rounded(.down)))
        let top = max(0, Int(((Double(rect.minY) - d.y) * ky).rounded(.down)))
        let right = min(m.shotW, Int(((Double(rect.maxX) - d.x) * kx).rounded(.up)))
        let bottom = min(m.shotH, Int(((Double(rect.maxY) - d.y) * ky).rounded(.up)))
        return right > left && bottom > top ? [left, top, right, bottom] : nil
    }

    /// The selected part as an area of display `d`, on whole points and inside it.
    public static func area(_ rect: CGRect, on d: DisplayGeometry) -> DisplayGeometry? {
        let x = max(d.x, Double(rect.minX).rounded(.down)), y = max(d.y, Double(rect.minY).rounded(.down))
        let right = min(d.x + d.widthPt, Double(rect.maxX).rounded(.up)), bottom = min(d.y + d.heightPt, Double(rect.maxY).rounded(.up))
        guard right - x >= 1, bottom - y >= 1 else { return nil }
        return DisplayGeometry(id: d.id, x: x, y: y, widthPt: right - x, heightPt: bottom - y, scale: d.scale)
    }
}

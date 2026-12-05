import CoreGraphics
import Foundation

enum TouchPadRegion: Equatable {
    case zone(RemoteButton)
    /// Claimed by the pad but with no action, such as the margin beside Power.
    case deadSpace
    /// Header space the pad leaves to whatever is behind it, so the pager can
    /// page and the sheet can be dismissed from the device name.
    case passThrough
    case field
    case rail
    case outside
}

enum TouchPadRailThird: Equatable {
    case top, middle, bottom

    var button: RemoteButton {
        switch self {
        case .top: .volumeUp
        case .middle: .mute
        case .bottom: .volumeDown
        }
    }
}

struct TouchPadZone: Equatable, Identifiable {
    let button: RemoteButton
    let frame: CGRect

    var id: RemoteButton { button }
}

/// Surface geometry in the view's own coordinates, which UIKit never mirrors.
/// The rail lies over the field's physical left edge, beside the phone's
/// volume buttons, in both layout directions. The header row mirrors in
/// right-to-left layouts.
struct TouchPadLayout: Equatable {
    let size: CGSize
    let isRightToLeft: Bool
    let showsBackZone: Bool
    let showsHeadphonesZone: Bool
    let header: CGRect
    let headerDeadSpace: [CGRect]
    let zones: [TouchPadZone]
    let rail: CGRect
    let field: CGRect

    init(size: CGSize, isRightToLeft: Bool, showsBackZone: Bool, showsHeadphonesZone: Bool = true) {
        let tuning = TouchPadTuning.self
        let width = max(0, size.width)
        let height = max(0, size.height)
        self.size = CGSize(width: width, height: height)
        self.isRightToLeft = isRightToLeft
        self.showsBackZone = showsBackZone
        self.showsHeadphonesZone = showsHeadphonesZone

        let headerHeight = min(tuning.headerHeight, height)
        let header = CGRect(x: 0, y: 0, width: width, height: headerHeight)
        self.header = header
        field = CGRect(x: 0, y: headerHeight, width: width, height: height - headerHeight)
        rail = CGRect(x: 0, y: headerHeight, width: min(tuning.railWidth, width), height: field.height)

        let mirror = { (rect: CGRect) in
            guard isRightToLeft else { return rect }
            return CGRect(
                x: header.minX + header.maxX - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
        }
        let zoneWidth = min(tuning.headerZoneWidth, header.width / 4)
        var zones: [TouchPadZone] = []
        var x = header.minX
        let leading: [RemoteButton] = (showsHeadphonesZone ? [.headphonesMode] : []) + (showsBackZone ? [.back] : [])
        for button in leading {
            zones.append(TouchPadZone(
                button: button, frame: mirror(CGRect(x: x, y: 0, width: zoneWidth, height: headerHeight))))
            x += zoneWidth
        }
        let power = CGRect(x: header.maxX - zoneWidth, y: 0, width: zoneWidth, height: headerHeight)
        zones.append(TouchPadZone(button: .power, frame: mirror(power)))
        headerDeadSpace = [mirror(CGRect(
            x: power.minX - tuning.powerDeadSpace, y: 0, width: tuning.powerDeadSpace, height: headerHeight))]

        self.zones = zones
    }

    func region(at point: CGPoint) -> TouchPadRegion {
        guard CGRect(origin: .zero, size: size).contains(point) else { return .outside }
        if let zone = zones.first(where: { $0.frame.contains(point) }) {
            return .zone(zone.button)
        }
        if headerDeadSpace.contains(where: { $0.contains(point) }) {
            return .deadSpace
        }
        if header.contains(point) {
            return .passThrough
        }
        return rail.contains(point) ? .rail : .field
    }

    /// Whether the pad's recognizer should receive a touch starting here.
    func claims(_ point: CGPoint) -> Bool {
        switch region(at: point) {
        case .passThrough, .outside: false
        default: true
        }
    }

    func railThird(at point: CGPoint) -> TouchPadRailThird {
        let third = rail.height / 3
        if point.y < rail.minY + third {
            return .top
        } else if point.y >= rail.maxY - third {
            return .bottom
        }
        return .middle
    }

    func frame(for button: RemoteButton) -> CGRect? {
        zones.first { $0.button == button }?.frame
    }

    /// The space between the header zones, where the device name goes.
    var titleFrame: CGRect {
        let zoneFrames = zones.map(\.frame) + headerDeadSpace
        let leadingEdge = zoneFrames.filter { $0.midX < header.midX }.map(\.maxX).max() ?? header.minX
        let trailingEdge = zoneFrames.filter { $0.midX >= header.midX }.map(\.minX).min() ?? header.maxX
        let inset = max(leadingEdge - header.minX, header.maxX - trailingEdge)
        return CGRect(x: header.minX + inset, y: header.minY, width: max(0, header.width - inset * 2), height: header.height)
    }

    /// Where the timed-mute chips attach: just right of the rail, level with its middle.
    var timedMuteAnchor: CGPoint {
        CGPoint(x: rail.maxX + TouchPadTuning.menuGap, y: rail.midY)
    }

    /// Any point right of the rail picks a chip, split into rows at the chip
    /// edges, so the slide need not land exactly on one.
    func timedMuteChip(at point: CGPoint, count: Int) -> Int? {
        guard count > 0, point.x > rail.maxX + TouchPadTuning.menuGap / 2 else { return nil }
        let offset = point.y - rail.midY
        let edge = TouchPadTuning.chipHeight / 2 + TouchPadTuning.chipSpacing / 2
        if offset < -edge {
            return 0
        } else if offset > edge {
            return count - 1
        }
        return count / 2
    }
}

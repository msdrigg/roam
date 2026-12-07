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
/// volume buttons, in both layout directions. The header and bottom-trailing
/// back zone mirror in right-to-left layouts.
struct TouchPadLayout: Equatable {
    let size: CGSize
    let isRightToLeft: Bool
    let showsHeader: Bool
    let showsBackZone: Bool
    let showsHeadphonesZone: Bool
    let header: CGRect
    let headerDeadSpace: [CGRect]
    let zones: [TouchPadZone]
    let rail: CGRect
    let field: CGRect

    init(
        size: CGSize, isRightToLeft: Bool, showsBackZone: Bool, showsHeadphonesZone: Bool = true,
        showsHeader: Bool = true
    ) {
        let tuning = TouchPadTuning.self
        let width = max(0, size.width)
        let height = max(0, size.height)
        self.size = CGSize(width: width, height: height)
        self.isRightToLeft = isRightToLeft
        self.showsHeader = showsHeader
        self.showsBackZone = showsBackZone
        self.showsHeadphonesZone = showsHeadphonesZone

        let headerHeight = showsHeader ? min(tuning.headerHeight, height) : 0
        let header = showsHeader ? CGRect(x: 0, y: 0, width: width, height: headerHeight) : .zero
        self.header = header
        field = CGRect(x: 0, y: headerHeight, width: width, height: height - headerHeight)

        let mirror = { (rect: CGRect) in
            guard isRightToLeft else { return rect }
            return CGRect(x: width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
        }
        var zones: [TouchPadZone] = []
        if showsHeader {
            let zoneWidth = min(tuning.headerZoneWidth, width / 4)
            if showsHeadphonesZone {
                zones.append(TouchPadZone(
                    button: .headphonesMode, frame: mirror(CGRect(x: 0, y: 0, width: zoneWidth, height: headerHeight))))
            }
            let power = CGRect(x: width - zoneWidth, y: 0, width: zoneWidth, height: headerHeight)
            zones.append(TouchPadZone(button: .power, frame: mirror(power)))
            headerDeadSpace = [mirror(CGRect(
                x: power.minX - tuning.powerDeadSpace, y: 0, width: tuning.powerDeadSpace, height: headerHeight))]
        } else {
            headerDeadSpace = []
        }

        let backSize = showsBackZone ? min(tuning.backZoneSize, width / 3, field.height) : 0
        if showsBackZone, backSize > 0 {
            let back = CGRect(x: width - backSize, y: height - backSize, width: backSize, height: backSize)
            zones.append(TouchPadZone(button: .back, frame: mirror(back)))
        }

        // In right-to-left layouts the back zone sits at the bottom-left, so
        // the physical-left rail ends above it.
        let railHeight = isRightToLeft ? max(0, field.height - backSize) : field.height
        rail = CGRect(x: 0, y: headerHeight, width: min(tuning.railWidth, width), height: railHeight)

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
        guard showsHeader else { return .zero }
        let headerZones = zones.map(\.frame).filter { $0.maxY <= header.maxY } + headerDeadSpace
        let leadingEdge = headerZones.filter { $0.midX < header.midX }.map(\.maxX).max() ?? header.minX
        let trailingEdge = headerZones.filter { $0.midX >= header.midX }.map(\.minX).min() ?? header.maxX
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

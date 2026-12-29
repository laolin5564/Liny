import Foundation

/// A pane owns tabs, never the underlying conversation or process.
struct PaneTab: Codable, Equatable, Identifiable {
    enum Kind: String, Codable { case chat, terminal, editor }
    var id: String
    var kind: Kind
    var path: String
    var remote: String?
    static func chat(_ sid: String) -> Self { Self(id: sid, kind: .chat, path: "") }
    static func editor(_ path: String) -> Self { Self(id: "file:" + path, kind: .editor, path: path) }
    static func shell(_ path: String, remote: String? = nil) -> Self {
        Self(id: UUID().uuidString, kind: .terminal, path: path, remote: remote)
    }
}

enum DockEdge: String, CaseIterable {
    case left = "左侧", right = "右侧", top = "上方", bottom = "下方", center = "合并到此栏"
    var horizontal: Bool { self == .left || self == .right }
    var first: Bool { self == .left || self == .top }
    static func at(_ pt: CGPoint, size: CGSize) -> Self {
        let x = pt.x / max(1, size.width), y = pt.y / max(1, size.height)
        let distance = min(x, 1-x, y, 1-y)
        if distance > 0.26 { return .center }
        if distance == x { return .left }
        if distance == 1-x { return .right }
        return distance == y ? .top : .bottom
    }
}

struct PaneGroup: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var tabs: [PaneTab]
    var selected: String
    init(_ tab: PaneTab) { tabs = [tab]; selected = tab.id }
    var current: PaneTab? { tabs.first { $0.id == selected } ?? tabs.first }
}

indirect enum PaneTree: Codable, Equatable {
    case group(PaneGroup)
    case split(String, Bool, Double, PaneTree, PaneTree)

    var groups: [PaneGroup] {
        switch self {
        case .group(let g): return [g]
        case .split(_, _, _, let a, let b): return a.groups + b.groups
        }
    }
    func edit(_ id: String, _ action: (PaneGroup) -> PaneTree?) -> PaneTree? {
        switch self {
        case .group(let g): return g.id == id ? action(g) : self
        case let .split(k, h, r, a, b):
            guard let left = a.edit(id, action) else { return b }
            guard let right = b.edit(id, action) else { return a }
            return .split(k, h, r, left, right)
        }
    }
    func resized(_ id: String, _ value: Double) -> Self {
        switch self {
        case .group: return self
        case let .split(k, h, r, a, b):
            if k == id { return .split(k, h, min(0.9, max(0.1, value)), a, b) }
            return .split(k, h, r, a.resized(id, value), b.resized(id, value))
        }
    }
    var minimum: CGSize {
        switch self {
        case .group: return CGSize(width: 326, height: 215)
        case let .split(_, h, _, a, b):
            let x = a.minimum, y = b.minimum
            return h ? CGSize(width: x.width+y.width+6, height: max(x.height,y.height))
                : CGSize(width: max(x.width,y.width), height: x.height+y.height+6)
        }
    }
}

struct PaneLayout: Codable, Equatable {
    var root: PaneTree?
    var focus: String?
    var maximized = false
    var groups: [PaneGroup] { root?.groups ?? [] }
    var current: PaneGroup? { groups.first { $0.id == focus } ?? groups.first }
    func owner(_ tab: String) -> PaneGroup? { groups.first { $0.tabs.contains { $0.id == tab } } }
    mutating func close(_ tab: String) {
        guard let old = owner(tab) else { return }
        root = root?.edit(old.id) { g in
            var g = g
            g.tabs.removeAll { $0.id == tab }
            guard let next = g.tabs.last else { return nil }
            if g.selected == tab { g.selected = next.id }
            return .group(g)
        }
        focus = current?.id
        if groups.count <= 1 { maximized = false }
    }
    mutating func select(_ tab: PaneTab) {
        if let g = owner(tab.id) ?? current {
            focus = g.id
            root = root?.edit(g.id) { group in
                var group = group
                if !group.tabs.contains(where: { $0.id == tab.id }) { group.tabs.append(tab) }
                group.selected = tab.id
                return .group(group)
            }
        } else {
            let g = PaneGroup(tab)
            root = .group(g)
            focus = g.id
        }
    }
    mutating func dock(_ tab: PaneTab, to target: String, at edge: DockEdge) {
        guard groups.contains(where: { $0.id == target }) else { return }
        if owner(tab.id)?.id == target && (owner(tab.id)?.tabs.count == 1 || edge == .center) {
            select(tab)
            return
        }
        close(tab.id)
        maximized = false
        focus = target
        if edge == .center { select(tab); return }
        let fresh = PaneGroup(tab)
        root = root?.edit(target) { group in
            .split(UUID().uuidString, edge.horizontal, 0.5,
                   .group(edge.first ? fresh : group), .group(edge.first ? group : fresh))
        }
        focus = fresh.id
    }
    mutating func swap(_ a: String, _ b: String) {
        let all = groups.flatMap(\.tabs)
        guard a != b, let first = all.first(where: { $0.id == a }),
              let second = all.first(where: { $0.id == b }) else { return }
        for group in groups {
            root = root?.edit(group.id) { g in
                var g = g
                g.tabs = g.tabs.map { $0.id == a ? second : ($0.id == b ? first : $0) }
                if g.selected == a { g.selected = b } else if g.selected == b { g.selected = a }
                return .group(g)
            }
        }
        focus = owner(a)?.id
    }
}

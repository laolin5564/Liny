import Foundation
@main enum PaneLayoutTests {
    static func main() throws {
        var p = PaneLayout()
        let a = PaneTab.chat("a"), b = PaneTab.chat("b"), c = PaneTab.shell("/tmp")
        p.select(a)
        let origin = p.focus!
        p.dock(b, to: origin, at: .right)
        p.dock(c, to: p.focus!, at: .bottom)
        precondition(p.groups.map(\.selected) == ["a","b",c.id])
        let decoded = try JSONDecoder().decode(PaneLayout.self, from: JSONEncoder().encode(p))
        precondition(decoded == p && p.root!.minimum.width == 658)
        p.swap("a",c.id)
        precondition(p.groups.map(\.selected) == [c.id,"b","a"])
        p.dock(a,to: origin,at: .center)
        precondition(p.groups.count == 2 && p.current?.tabs == [c,a])
        p.dock(c,to: origin,at: .left)
        precondition(p.groups.count == 3)
        for i in 0..<250 {
            let g = p.groups[i % p.groups.count]
            let x = [a,b,c][i%3]
            p.dock(x,to:g.id,at:DockEdge.allCases[(i/3)%5])
            precondition(p.current?.current == x && p.groups.flatMap(\.tabs).count == 3)
        }
        for t in [a,b,c] { p.close(t.id) }
        precondition(p.root == nil && p.focus == nil)
        print("PaneLayoutTests passed")
    }
}

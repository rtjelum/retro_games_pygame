import CoreGraphics
import Foundation

// The board, its rules and the level maker, ported from candy_swap.py. Nothing
// here needs a screen, so the level maker can play boards in the background.
// Positions of effects are kept in cell units (1.0 = one cell), so the view can
// draw them at any screen size.

let SIZE = 8            // cells along each side
let KINDS = 6           // different candies
let COLOR_BOMB = KINDS  // the colour bomb is a candy of its own that never matches
let POINTS = 10         // per candy popped, times the combo

let EXTRA_MOVES = 2     // spare moves on top of what the computer player needed
let TRIES = 5           // times the computer plays a new board to set its moves
let MIN_MOVES = 10      // no level gets fewer moves than this
let FIRST_GOAL = 30     // candies to pop on level 1
let GOAL_STEP = 6       // and how many more each level

let SWAP_TIME = 0.16
let POP_TIME = 0.26
let FALL_ACCEL = 60.0   // cells per second squared
let EFFECT_TIME = 0.4   // how long beams, blasts and bolts stay on screen
let SWIM_TIME = 0.26    // how long a fish takes to reach its target

struct Pos: Hashable {
    var x: Int
    var y: Int
    init(_ x: Int, _ y: Int) { self.x = x; self.y = y }
    var inside: Bool { 0 <= x && x < SIZE && 0 <= y && y < SIZE }
}

/// Top to bottom, left to right, so sets can be walked in the same order every time.
func readingOrder(_ a: Pos, _ b: Pos) -> Bool { (a.y, a.x) < (b.y, b.x) }

enum Power { case row, col, bomb, fish, color }

enum Shape { case row, col, square }

struct Run {
    var cells: [Pos]
    var shape: Shape
}

/// An 8 x 8 board of anything.
struct Grid<T> {
    var values: [T]
    init(_ value: T) { values = Array(repeating: value, count: SIZE * SIZE) }
    subscript(_ p: Pos) -> T {
        get { values[p.y * SIZE + p.x] }
        set { values[p.y * SIZE + p.x] = newValue }
    }
    func swapped(_ a: Pos, _ b: Pos) -> Grid {
        var copy = self
        copy[a] = self[b]
        copy[b] = self[a]
        return copy
    }
}

typealias Kinds = Grid<Int?>
typealias Powers = Grid<Power?>
typealias Move = (Pos, Pos)

let allCells: [Pos] = (0..<SIZE).flatMap { y in (0..<SIZE).map { x in Pos(x, y) } }

/// Every pair of neighbours, each once.
let allSwaps: [Move] = allCells.flatMap { p -> [Move] in
    var swaps: [Move] = []
    if p.x + 1 < SIZE { swaps.append((p, Pos(p.x + 1, p.y))) }
    if p.y + 1 < SIZE { swaps.append((p, Pos(p.x, p.y + 1))) }
    return swaps
}

/// Random numbers from a seed, so a level plays out the same way every time.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Matching

/// Every straight line of three or more matching candies.
func findRuns(_ grid: Kinds) -> [Run] {
    var runs: [Run] = []
    for horizontal in [true, false] {
        for a in 0..<SIZE {
            var b = 0
            while b < SIZE {
                let at = { (i: Int) in horizontal ? Pos(i, a) : Pos(a, i) }
                let kind = grid[at(b)]
                var n = 1
                while b + n < SIZE, grid[at(b + n)] == kind { n += 1 }
                if let kind, kind < KINDS, n >= 3 {
                    runs.append(Run(cells: (0..<n).map { at(b + $0) }, shape: horizontal ? .row : .col))
                }
                b += n
            }
        }
    }
    return runs
}

/// Every 2 x 2 block of matching candies.
func findSquares(_ grid: Kinds) -> [Run] {
    var squares: [Run] = []
    for y in 0..<SIZE - 1 {
        for x in 0..<SIZE - 1 {
            guard let kind = grid[Pos(x, y)], kind < KINDS else { continue }
            if grid[Pos(x + 1, y)] == kind, grid[Pos(x, y + 1)] == kind, grid[Pos(x + 1, y + 1)] == kind {
                squares.append(Run(cells: [Pos(x, y), Pos(x + 1, y), Pos(x, y + 1), Pos(x + 1, y + 1)],
                                   shape: .square))
            }
        }
    }
    return squares
}

func hasMatch(_ grid: Kinds) -> Bool {
    !findRuns(grid).isEmpty || !findSquares(grid).isEmpty
}

/// Lines and squares that touch or cross are one match.
func findGroups(_ grid: Kinds) -> [(cells: Set<Pos>, shapes: [Run])] {
    var groups: [(cells: Set<Pos>, shapes: [Run])] = []
    for run in findRuns(grid) + findSquares(grid) {
        let runCells = Set(run.cells)
        var cells = runCells
        var shapes = [run]
        var rest: [(cells: Set<Pos>, shapes: [Run])] = []
        for other in groups {
            if other.cells.isDisjoint(with: runCells) {
                rest.append(other)
            } else {
                cells.formUnion(other.cells)
                shapes += other.shapes
            }
        }
        groups = rest + [(cells, shapes)]
    }
    return groups
}

/// Which special candy a match makes, if any. Bigger specials win.
func specialFor(_ shapes: [Run]) -> Power? {
    let lines = shapes.filter { $0.shape != .square }
    if let longest = lines.max(by: { $0.cells.count < $1.cells.count }) {
        if longest.cells.count >= 5 { return .color }
        if Set(lines.map { $0.shape }).count == 2 { return .bomb }   // an L or T shape
        if longest.cells.count == 4 { return longest.shape == .row ? .row : .col }
    }
    if lines.count < shapes.count { return .fish }   // a 2 x 2 square
    return nil
}

/// True when a swap sets off specials without needing a match.
func powerSwap(_ grid: Kinds, _ special: Powers, _ a: Pos, _ b: Pos) -> Bool {
    guard grid[a] != nil, grid[b] != nil else { return false }
    return grid[a] == COLOR_BOMB || grid[b] == COLOR_BOMB || (special[a] != nil && special[b] != nil)
}

/// True when swapping two candies does something (an empty cell can't be swapped).
func canSwap(_ grid: Kinds, _ special: Powers, _ a: Pos, _ b: Pos) -> Bool {
    guard grid[a] != nil, grid[b] != nil else { return false }
    return powerSwap(grid, special, a, b) || hasMatch(grid.swapped(a, b))
}

/// A swap that does something, or nil if the board is stuck.
func findMove(_ grid: Kinds, _ special: Powers) -> Move? {
    allSwaps.first { canSwap(grid, special, $0.0, $0.1) }
}

func square(_ center: Pos, _ radius: Int) -> [Pos] {
    var cells: [Pos] = []
    for x in center.x - radius...center.x + radius {
        for y in center.y - radius...center.y + radius where Pos(x, y).inside {
            cells.append(Pos(x, y))
        }
    }
    return cells
}

// MARK: - Colours (same as the Python game)

struct RGB: Equatable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r / 255; self.g = g / 255; self.b = b / 255 }
    init(unit r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    func mix(_ o: RGB, _ t: Double) -> RGB {
        RGB(unit: r + (o.r - r) * t, g + (o.g - g) * t, b + (o.b - b) * t)
    }
    static let white = RGB(255, 255, 255)
}

let CANDY_COLORS = [RGB(235, 60, 80), RGB(255, 146, 36), RGB(255, 212, 50),
                    RGB(80, 200, 90), RGB(55, 140, 245), RGB(175, 90, 235)]

func colorOf(_ kind: Int?) -> RGB {
    if let kind, kind < KINDS { return CANDY_COLORS[kind] }
    return .white
}

func center(_ p: Pos) -> CGPoint { CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5) }

// MARK: - Effects

struct Particle { var pos: CGPoint; var vel: CGVector; var age = 0.0; var color: RGB; var spin: Double }
struct Ring { var pos: CGPoint; var age = 0.0; var color: RGB }
struct Beam { var index: Int; var horizontal: Bool; var age = 0.0 }
struct Blast { var pos: CGPoint; var radius: Double; var age = 0.0; var color: RGB }
struct Bolt { var start: CGPoint; var end: CGPoint; var age = 0.0 }
struct Swim { var start: CGPoint; var end: CGPoint; var age = 0.0; var kind: Int? }
struct Popup { var text: String; var pos: CGPoint; var age: Double }

/// idle / swap / pop / fall while playing; party (the level-done celebration),
/// then won, or over when the moves run out.
enum Phase { case idle, swap, pop, fall, party, won, over }

enum Unstuck { case shuffled, toppedUp }

// MARK: - Rules

/// The board and its rules, with no screen. The game on screen is one of these,
/// and the level maker and computer player play others in the background.
/// Everything random that changes the board uses `rng`, so the same board and
/// swaps always play out the same.
class Match3 {
    var rng = SplitMix64(seed: 0)
    var refill = true           // the level maker plays without new candies dropping in
    var grid = Kinds(nil)       // kind, or nil for empty
    var special = Powers(nil)
    var fall = Grid<Double>(0)  // cells above its place
    var speed = Grid<Double>(0)
    var score = 0
    var removed = 0             // candies popped so far
    var moves = 0
    var combo = 0
    var popping = Set<Pos>()
    var creations: [(cell: Pos, kind: Int, power: Power)] = []
    var phase = Phase.idle
    var timer = 0.0
    var particles: [Particle] = []
    var rings: [Ring] = []
    var beams: [Beam] = []
    var blasts: [Blast] = []
    var bolts: [Bolt] = []
    var swims: [Swim] = []
    var popups: [Popup] = []

    init(grid: Kinds, moves: Int, seed: UInt64 = 0, refill: Bool = true) {
        reset(grid: grid, moves: moves, seed: seed)
        self.refill = refill
    }

    func reset(grid: Kinds, moves: Int, seed: UInt64) {
        rng = SplitMix64(seed: seed)
        self.grid = grid
        special = Powers(nil)
        fall = Grid(0)
        speed = Grid(0)
        score = 0
        removed = 0
        self.moves = moves
        combo = 0
        popping = []
        creations = []
        phase = .idle
        timer = 0
        clearEffects()
    }

    func clearEffects() {
        particles = []; rings = []; beams = []; blasts = []; bolts = []; swims = []; popups = []
    }

    /// How many candies are still on the board.
    var left: Int { grid.values.filter { $0 != nil }.count }

    /// Swaps two candies and pops what that sets off. False if nothing happens
    /// (the candies are left swapped, for the game to slide them back).
    @discardableResult
    func beginMove(_ a: Pos, _ b: Pos) -> Bool {
        grid = grid.swapped(a, b)
        special = special.swapped(a, b)
        if powerSwap(grid, special, a, b) {
            moves -= 1
            combo = 0
            let (cells, used) = powerUp(a, b)
            startPop(extra: cells, used: used, moved: [a, b])
        } else if hasMatch(grid) {
            moves -= 1
            combo = 0
            startPop(moved: [a, b])
        } else {
            return false
        }
        return true
    }

    /// A whole move at once, chain reactions and all, without animation.
    @discardableResult
    func play(_ a: Pos, _ b: Pos) -> Bool {
        guard beginMove(a, b) else {
            grid = grid.swapped(a, b)
            special = special.swapped(a, b)
            return false
        }
        while true {
            drop()
            if !hasMatch(grid) { break }
            startPop()
        }
        unstick()
        clearEffects()
        return true
    }

    /// Once a move has settled: if no swap works, shuffle, and if the candies
    /// left can't match at all, drop in a few more.
    @discardableResult
    func unstick() -> Unstuck? {
        if left == 0 || moves == 0 || findMove(grid, special) != nil { return nil }
        if shuffle() { return .shuffled }
        for p in topUp() {
            fall[p] = Double(p.y + 1)
            speed[p] = 0
        }
        return .toppedUp
    }

    /// Mixes up the candies left, in the same places, until there is a move to
    /// make again. False if no mix of them can ever match.
    func shuffle() -> Bool {
        let cells = allCells.filter { grid[$0] != nil }
        var items = cells.map { (grid[$0], special[$0]) }
        for _ in 0..<500 {
            items.shuffle(using: &rng)
            for (p, item) in zip(cells, items) { (grid[p], special[p]) = item }
            if !hasMatch(grid) && findMove(grid, special) != nil { return true }
        }
        return false
    }

    /// Drops in just enough new candies to bring every colour up to a multiple of
    /// three, so the board can still be cleared, then shuffles. Used when the
    /// candies left can't make a match in any order. Returns the new cells.
    func topUp() -> [Pos] {
        var added: [Pos] = []
        for _ in 0..<10 {
            var counts = Array(repeating: 0, count: KINDS)
            for case let kind? in grid.values where kind < KINDS { counts[kind] += 1 }
            var new = (0..<KINDS).flatMap { k in Array(repeating: k, count: (3 - counts[k] % 3) % 3) }
            if new.isEmpty {   // the colours add up, but the candies are in the wrong places
                new = Array(repeating: Int.random(in: 0..<KINDS, using: &rng), count: 3)
            }
            for kind in new.prefix(SIZE * SIZE - left) {
                let heights = (0..<SIZE).map { x in (0..<SIZE).filter { grid[Pos(x, $0)] != nil }.count }
                let low = heights.min()!
                let x = (0..<SIZE).filter { heights[$0] == low }.randomElement(using: &rng)!
                let p = Pos(x, SIZE - 1 - low)
                grid[p] = kind
                special[p] = nil
                added.append(p)
            }
            if shuffle() { break }
        }
        return added
    }

    func addPopup(_ text: String, _ pos: CGPoint, delay: Double = 0) {
        popups.append(Popup(text: text, pos: CGPoint(x: pos.x, y: pos.y - 0.8), age: -delay))
    }

    /// What swapping a colour bomb, or two specials, sets off.
    private func powerUp(_ a: Pos, _ b: Pos) -> ([Pos], Set<Pos>) {
        if grid[a] == COLOR_BOMB || grid[b] == COLOR_BOMB {
            let (bomb, other) = grid[a] == COLOR_BOMB ? (a, b) : (b, a)
            let kind = grid[other], power = special[other]
            if kind == COLOR_BOMB {   // two colour bombs: clear the lot
                addPopup("Sweet storm!", center(b))
                blasts.append(Blast(pos: center(b), radius: Double(SIZE), color: .white))
                return (allCells, [a, b])
            }
            let targets = allCells.filter { grid[$0] == kind }
            for t in targets {
                bolts.append(Bolt(start: center(bomb), end: center(t)))
                if power == .row || power == .col {   // every candy of that colour turns striped and fires
                    special[t] = Bool.random(using: &rng) ? .row : .col
                } else if power == .bomb || power == .fish {
                    special[t] = power
                }
            }
            addPopup("Colour bomb!", center(bomb))
            return (targets + [bomb], [bomb])
        }

        let pair: Set<Power> = [special[a]!, special[b]!]
        if pair.contains(.fish) {
            let other = pair.count > 1 ? pair.subtracting([.fish]).first! : .fish
            let kind = special[b] == .fish ? grid[b] : grid[a]
            if other == .fish {   // two fish: six targets
                addPopup("School of fish!", center(b))
                return (sendFish(b, 6, [a, b], kind) + [a, b], [a, b])
            }
            // The fish carries the other special to a random spot, where it goes off
            let targets = sendFish(b, 1, [a, b], kind)
            for t in targets {
                special[t] = (other == .row || other == .col) ? (Bool.random(using: &rng) ? .row : .col) : other
            }
            addPopup("Special delivery!", center(b))
            return (targets + [a, b], [a, b])
        }
        var cells: [Pos] = []
        if pair == [.bomb] {
            cells = square(b, 2)
            blasts.append(Blast(pos: center(b), radius: 2.5, color: colorOf(grid[b])))
            addPopup("Mega blast!", center(b))
        } else if pair.contains(.bomb) {   // striped + bomb: three rows and three columns
            for d in -1...1 {
                cells += line(b.y + d, horizontal: true) + line(b.x + d, horizontal: false)
            }
            addPopup("Big cross!", center(b))
        } else {                           // two striped: a row and a column
            cells = line(b.y, horizontal: true) + line(b.x, horizontal: false)
            addPopup("Cross!", center(b))
        }
        return (cells + [a, b], [a, b])
    }

    /// A whole row or column, with a beam across it.
    private func line(_ index: Int, horizontal: Bool) -> [Pos] {
        guard 0 <= index && index < SIZE else { return [] }
        beams.append(Beam(index: index, horizontal: horizontal))
        return (0..<SIZE).map { horizontal ? Pos($0, index) : Pos(index, $0) }
    }

    /// Picks random candies for fish to eat, and starts them swimming there.
    private func sendFish(_ start: Pos, _ count: Int, _ avoid: Set<Pos>, _ kind: Int?) -> [Pos] {
        let options = allCells.filter { !avoid.contains($0) && grid[$0] != nil }
        let targets = Array(options.shuffled(using: &rng).prefix(count))
        for t in targets {
            swims.append(Swim(start: center(start), end: center(t), kind: kind))
        }
        return targets
    }

    /// The cells a special candy clears when it goes off.
    private func fire(_ cell: Pos, _ power: Power, avoid: Set<Pos>) -> [Pos] {
        switch power {
        case .fish:
            return sendFish(cell, 3, avoid.union([cell]), grid[cell])
        case .row:
            return line(cell.y, horizontal: true)
        case .col:
            return line(cell.x, horizontal: false)
        case .bomb:
            blasts.append(Blast(pos: center(cell), radius: 1.5, color: colorOf(grid[cell])))
            return square(cell, 1)
        case .color:
            // A colour bomb caught in a blast takes out the most common candy
            var counts = Array(repeating: 0, count: KINDS)
            for case let kind? in grid.values where kind < KINDS { counts[kind] += 1 }
            guard let most = counts.max(), most > 0, let kind = counts.firstIndex(of: most) else { return [] }
            let targets = allCells.filter { grid[$0] == kind }
            for t in targets { bolts.append(Bolt(start: center(cell), end: center(t))) }
            return targets
        }
    }

    /// Pops every match, sets off any specials caught up in it, and plans new specials.
    func startPop(extra: [Pos] = [], used: Set<Pos> = [], moved: [Pos] = []) {
        var seeds = extra
        creations = []
        for (cells, runs) in findGroups(grid) {
            seeds += cells.sorted(by: readingOrder)
            guard let power = specialFor(runs) else { continue }
            var spot = moved.reversed().first { cells.contains($0) }
            if spot == nil && power == .bomb {   // where the lines cross
                let lines = runs.filter { $0.shape != .square }.map { Set($0.cells) }
                spot = cells.sorted(by: readingOrder).first { c in lines.filter { $0.contains(c) }.count > 1 }
            }
            if spot == nil && power == .fish {
                spot = runs.first { $0.shape == .square }?.cells.first
            }
            if spot == nil {
                let longest = runs.max { $0.cells.count < $1.cells.count }!.cells
                spot = longest[longest.count / 2]
            }
            let cell = spot!
            let kind = power == .color ? COLOR_BOMB : grid[cell]!
            creations.append((cell, kind, power))
            let label: String
            switch power {
            case .row, .col: label = "Striped!"
            case .bomb: label = "Bomb!"
            case .fish: label = "Fish!"
            case .color: label = "Colour bomb!"
            }
            addPopup(label, center(cell), delay: 0.45)
        }

        // Clear everything, letting specials set each other off
        var used = used, cleared = Set<Pos>(), queue = seeds
        while let cell = queue.popLast() {
            if cleared.contains(cell) { continue }
            cleared.insert(cell)
            var power = special[cell]
            if grid[cell] == COLOR_BOMB { power = .color }
            if let power, !used.contains(cell) {
                used.insert(cell)
                queue += fire(cell, power, avoid: cleared.union(queue))
            }
        }
        let made = Set(creations.map { $0.cell })
        popping = cleared.subtracting(made).filter { grid[$0] != nil }

        combo += 1
        let gained = (popping.count + 3 * creations.count) * POINTS * combo
        score += gained
        if !popping.isEmpty {
            let cx = popping.map { Double($0.x) }.reduce(0, +) / Double(popping.count)
            let cy = popping.map { Double($0.y) }.reduce(0, +) / Double(popping.count)
            let label = "+\(gained)" + (combo > 1 ? "  x\(combo)" : "")
            popups.append(Popup(text: label, pos: CGPoint(x: cx + 0.5, y: cy + 0.5), age: 0))
        }
        burst()
        phase = .pop
        timer = 0
    }

    /// Sparkles and a buzz where candies pop; only the game on screen has them.
    func burst() {}

    /// Clears popped candies, places new specials and lets the rest fall. Every
    /// row or column left completely empty is refilled with new candies from the top.
    func drop() {
        removed += popping.count
        for p in popping {
            grid[p] = nil
            special[p] = nil
        }
        for c in creations {
            grid[c.cell] = c.kind
            special[c.cell] = c.power
        }
        popping = []
        creations = []
        for x in 0..<SIZE {
            let rows = (0..<SIZE).filter { grid[Pos(x, $0)] != nil }
            let column = rows.map { (grid[Pos(x, $0)], special[Pos(x, $0)]) }
            let missing = SIZE - column.count
            for y in 0..<SIZE {
                let p = Pos(x, y)
                speed[p] = 0
                if y < missing {
                    (grid[p], special[p]) = (nil, nil)
                    fall[p] = 0
                } else {
                    (grid[p], special[p]) = column[y - missing]
                    fall[p] = Double(y - rows[y - missing])
                }
            }
        }
        var empty = 0   // empty rows at the top
        while refill && empty < SIZE && (0..<SIZE).allSatisfy({ grid[Pos($0, empty)] == nil }) {
            empty += 1
        }
        for x in 0..<SIZE {
            let top = (0..<SIZE).first { grid[Pos(x, $0)] != nil } ?? SIZE
            // each column gets one new candy per empty row, falling in from above,
            // and a column that is completely empty is filled right up
            let fill = refill && top == SIZE ? SIZE : empty
            for y in (top - fill)..<top {
                let p = Pos(x, y)
                grid[p] = Int.random(in: 0..<KINDS, using: &rng)
                special[p] = nil
                fall[p] = Double(top)
            }
        }
        phase = .fall
    }
}

// MARK: - Level maker

typealias Token = (tag: Int, kind: Int)

/// A grid from columns of things listed bottom first.
func stacked<T>(_ columns: [[T]]) -> Grid<T?> {
    var grid = Grid<T?>(nil)
    for (x, column) in columns.enumerated() {
        for (i, item) in column.enumerated() { grid[Pos(x, SIZE - 1 - i)] = item }
    }
    return grid
}

func count(_ grid: Kinds) -> Int { grid.values.filter { $0 != nil }.count }

/// Pushes three matching candies, as (tag, kind), into the stacks: a row at the
/// same height in three stacks, or a column into one. Low stacks are picked more
/// often, so the board fills up evenly to the very top. False if nothing fits.
func pushThree(_ columns: inout [[Token]], _ tag: Int, _ kind: Int, _ rng: inout SplitMix64,
               near: Int? = nil) -> Bool {
    var places: [(weight: Int, xs: [Int], h: Int)] = []
    for x in 0..<SIZE {
        if let near, abs(x - near) > 2 { continue }
        if x <= SIZE - 3 {
            let heights = (0..<3).map { columns[x + $0].count }
            if heights.max()! < SIZE {
                let weight = (SIZE - heights.max()!) * (SIZE - heights.max()!)
                for h in 0...heights.min()! { places.append((weight, [x, x + 1, x + 2], h)) }
            }
        }
        if columns[x].count + 3 <= SIZE {
            let weight = (SIZE - columns[x].count - 2) * (SIZE - columns[x].count - 2)
            for h in 0...columns[x].count { places.append((weight, [x], h)) }
        }
    }
    guard !places.isEmpty else { return false }
    var pick = Int.random(in: 0..<places.map(\.weight).reduce(0, +), using: &rng)
    let place = places.first { pick -= $0.weight; return pick < 0 }!
    for x in place.xs {
        columns[x].insert(contentsOf: Array(repeating: (tag, kind), count: place.xs.count == 1 ? 3 : 1),
                          at: place.h)
    }
    return true
}

/// One move backwards: three matching candies (sometimes two sets of three) are
/// pushed into the stacks, then two candies swapped so nothing matches. Returns
/// the board before the move and the swap, or nil. The move is checked by
/// playing it forwards: it must give back `grid` exactly.
func unplay(_ grid: Kinds, _ rng: inout SplitMix64) -> (Kinds, Move)? {
    let stacks: [[Token]] = (0..<SIZE).map { x in
        (0..<SIZE).reversed().compactMap { y in grid[Pos(x, y)].map { (0, $0) } }
    }
    let room = SIZE * SIZE - count(grid)
    for _ in 0..<400 {
        var columns = stacks
        let kinds = Array((0..<KINDS).shuffled(using: &rng).prefix(2))
        guard pushThree(&columns, 1, kinds[0], &rng) else { return nil }
        if room >= 6 && Double.random(in: 0..<1, using: &rng) < 0.35 {
            let first = columns.firstIndex { $0.contains { $0.tag == 1 } }!
            if !pushThree(&columns, 2, kinds[1], &rng, near: first) { continue }
        }
        let tokens = stacked(columns)
        if (SIZE * SIZE - tokens.values.filter { $0 != nil }.count) % 3 != 0 {
            continue   // what's left must still fill with threes
        }
        let matched = Kinds(nil).mapCells { tokens[$0]?.kind }
        let a = allCells.filter { tokens[$0]?.tag == 1 }.randomElement(using: &rng)!
        let step = [Pos(1, 0), Pos(-1, 0), Pos(0, 1), Pos(0, -1)].randomElement(using: &rng)!
        let b = Pos(a.x + step.x, a.y + step.y)
        guard b.inside, let tag = tokens[b]?.tag, tag != 1,
              matched[b] != kinds[0], matched[b] != COLOR_BOMB else { continue }
        let before = matched.swapped(a, b)
        if hasMatch(before) { continue }
        let board = Match3(grid: before, moves: 1, refill: false)
        if board.play(a, b), board.grid.values == grid.values, board.special.values.allSatisfy({ $0 == nil }) {
            return (before, (a, b))
        }
    }
    return nil
}

/// The last move: a colour bomb swapped with a candy, clearing the bomb and every
/// candy of that colour. Three or six of them, so that with the bomb the rest of
/// the full board is a multiple of three.
func finale(_ rng: inout SplitMix64) -> (Kinds, Move) {
    while true {
        let kind = Int.random(in: 0..<KINDS, using: &rng)
        var columns = Array(repeating: [Int](), count: SIZE)
        for item in Array(repeating: kind, count: [3, 6].randomElement(using: &rng)!) + [COLOR_BOMB] {
            let x = (0..<SIZE).filter { columns[$0].count < 2 }.randomElement(using: &rng)!
            columns[x].append(item)
        }
        let grid: Kinds = stacked(columns)
        let bomb = allCells.first { grid[$0] == COLOR_BOMB }!
        let partners = allCells.filter { grid[$0] == kind && abs($0.x - bomb.x) + abs($0.y - bomb.y) == 1 }
        guard !hasMatch(grid), let partner = partners.randomElement(using: &rng) else { continue }
        let board = Match3(grid: grid, moves: 1, refill: false)
        if board.play(bomb, partner) && board.left == 0 { return (grid, (bomb, partner)) }
    }
}

/// A full board that can be cleared, and the swaps that do it, each with the
/// board it is made on. Built backwards from the last move.
func makeLevel(_ rng: inout SplitMix64) -> (Kinds, [(before: Kinds, move: Move)]) {
    while true {
        var (grid, move) = finale(&rng)
        var steps: [(before: Kinds, move: Move)] = [(grid, move)]
        var stuck = false
        while count(grid) < SIZE * SIZE {
            guard let step = unplay(grid, &rng) else { stuck = true; break }
            (grid, move) = step
            steps.append((grid, move))
        }
        if !stuck { return (grid, steps.reversed()) }
    }
}

/// The swap a sensible player would pick: the one that pops the most candies
/// right away, counting a new special candy as three. Like a person, it doesn't
/// plan ahead for chain reactions.
func bestMove(_ board: Match3, _ rng: inout SplitMix64) -> Move? {
    var best: Move?, bestValue = -1.0
    for (a, b) in allSwaps where canSwap(board.grid, board.special, a, b) {
        let trial = Match3(grid: board.grid, moves: 1)
        trial.special = board.special
        trial.beginMove(a, b)
        let value = Double(trial.popping.count + 3 * trial.creations.count)
            + Double.random(in: 0..<1, using: &rng)   // random tie-break
        if value > bestValue { (best, bestValue) = ((a, b), value) }
    }
    return best
}

/// How many moves the sensible player takes to pop `goal` candies.
func movesNeeded(_ start: Kinds, _ goal: Int, _ seed: UInt64) -> Int {
    let board = Match3(grid: start, moves: 200, seed: seed)
    var rng = SplitMix64(seed: seed &+ 1)
    while board.removed < goal && board.left > 0 && board.moves > 0 {
        guard let (a, b) = bestMove(board, &rng) else { break }
        board.play(a, b)
    }
    return 200 - board.moves
}

extension Grid {
    /// A grid of the same size, filled cell by cell.
    func mapCells<U>(_ value: (Pos) -> U) -> Grid<U> {
        var out = Grid<U>(value(Pos(0, 0)))
        for p in allCells { out[p] = value(p) }
        return out
    }
}

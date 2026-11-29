import Foundation
import UIKit

// The game on screen: levels, animation, the level-done celebration and touch.
// The rules themselves are in CandyRules.swift.

let AUTO_NEXT = 2.0     // seconds on the "Sweet!" card before the next level starts
let PARTY_POP = 0.025   // seconds between candies popping when a level is done
let VANISH_TIME = 0.28  // how long a celebrating candy takes to swell and pop

/// A candy swelling and popping in the celebration.
struct Vanish { var kind: Int; var power: Power?; var cell: Pos; var age = 0.0 }

/// A piece of confetti, in screen units (0...1 across and down the whole screen).
struct Confetti { var x: Double; var y: Double; var fallSpeed: Double; var sway: Double
                  var spin: Double; var spinSpeed: Double; var color: RGB }

final class CandyGame: Match3 {
    var level = max(1, UserDefaults.standard.integer(forKey: "candyswap.level"))
    var seed: UInt64 = 0
    var start = Kinds(nil)
    var solution: [(before: Kinds, move: Move)] = []
    var goal = FIRST_GOAL
    var allowed = MIN_MOVES
    var selected: Pos?
    var hint: Move?
    var swap: (a: Pos, b: Pos, undo: Bool)?
    var message: (text: String, left: Double)?
    var time = 0.0
    var party: [Pos] = []       // candies still to pop in the celebration
    var partyStep = PARTY_POP
    var partyPopped = 0
    var vanish: [Vanish] = []
    var confetti: [Confetti] = []

    private var lastTick: Date?
    private var dragFrom: (cell: Pos, point: CGPoint)?
    private var touching = false
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    init() {
        super.init(grid: Kinds(nil), moves: 0)
        newLevel()
    }

    /// Candies still to pop to finish the level.
    var toPop: Int { max(0, goal - removed) }

    // MARK: - Levels

    /// A brand new board for the current level.
    func newLevel() {
        seed = UInt64.random(in: 0..<(1 << 32))
        var rng = SplitMix64(seed: seed)
        (start, solution) = makeLevel(&rng)
        goal = FIRST_GOAL + GOAL_STEP * (level - 1)
        // Just enough moves: the computer plays the board a few times, and you
        // get the middle number of moves it needed, plus a couple spare
        let needed = (0..<TRIES).map { movesNeeded(start, goal, seed &+ UInt64(2 * $0)) }.sorted()
        allowed = max(MIN_MOVES, needed[TRIES / 2] + EXTRA_MOVES)
        UserDefaults.standard.set(level, forKey: "candyswap.level")
        restart()
    }

    /// The current level from the start.
    func restart() {
        reset(grid: start, moves: allowed, seed: seed)
        selected = nil
        hint = nil
        swap = nil
        message = nil
        party = []
        vanish = []
        confetti = []
    }

    func nextLevel() {
        level += 1
        newLevel()
    }

    /// The level maker's own next swap while the board is still on its path,
    /// otherwise any swap that does something.
    func showHint() {
        guard phase == .idle else { return }
        hint = findHint()
    }

    private func findHint() -> Move? {
        if special.values.allSatisfy({ $0 == nil }),
           let step = solution.first(where: { $0.before.values == grid.values }) {
            return step.move
        }
        return findMove(grid, special)
    }

    // MARK: - Moves

    func trySwap(_ a: Pos, _ b: Pos) {
        guard phase == .idle, abs(a.x - b.x) + abs(a.y - b.y) == 1,
              grid[a] != nil, grid[b] != nil else { return }
        selected = nil
        hint = nil
        swap = (a, b, false)
        phase = .swap
        timer = 0
    }

    private func finishSwap() {
        guard let (a, b, undo) = swap else { return }
        grid = grid.swapped(a, b)
        special = special.swapped(a, b)
        swap = nil
        if undo {
            phase = .idle
            return
        }
        // beginMove swaps them in the rules; undo ours so it isn't done twice
        grid = grid.swapped(a, b)
        special = special.swapped(a, b)
        if !beginMove(a, b) {   // no match: slide back
            swap = (a, b, true)
            phase = .swap
            timer = 0
        }
    }

    /// Called once everything has landed: chain on, or hand back to the player.
    private func settle() {
        if hasMatch(grid) {
            startPop()
            return
        }
        phase = .idle
        if removed >= goal || left == 0 {
            celebrate()
        } else if moves == 0 {
            phase = .over
        } else {
            switch unstick() {
            case .shuffled:
                message = ("No moves left - shuffled!", 1.6)
            case .toppedUp:   // no mix of these could match
                message = ("Here are some more candies!", 1.6)
                phase = findMove(grid, special) != nil ? .fall : .over
            case nil:
                break
            }
        }
    }

    override func burst() {
        for p in popping { sparkle(p, colorOf(grid[p])) }
        if !popping.isEmpty { haptic.impactOccurred(intensity: min(1, 0.5 + 0.15 * Double(combo))) }
    }

    private func sparkle(_ cell: Pos, _ color: RGB, count: Int = 6, speed: Double = 1) {
        let o = center(cell)
        rings.append(Ring(pos: o, color: color))
        for _ in 0..<count {
            let a = Double.random(in: 0..<2 * .pi), v = Double.random(in: 1.25...3.75) * speed
            particles.append(Particle(pos: o, vel: CGVector(dx: cos(a) * v, dy: sin(a) * v),
                                      color: Bool.random() ? color : color.mix(.white, 0.6),
                                      spin: Double.random(in: 0..<Double.pi)))
        }
    }

    // MARK: - Level done

    /// Every candy left pops, one after another, under a shower of confetti.
    private func celebrate() {
        phase = .party
        timer = 0
        selected = nil
        hint = nil
        party = allCells.filter { grid[$0] != nil }.shuffled()
        partyStep = min(PARTY_POP, 1.2 / Double(max(1, party.count)))
        partyPopped = 0
        let colors = CANDY_COLORS + [.white, RGB(255, 240, 180)]
        confetti = (0..<140).map { _ in
            Confetti(x: .random(in: 0...1), y: .random(in: -0.6 ... -0.01), fallSpeed: .random(in: 0.18...0.34),
                     sway: .random(in: 0..<2 * .pi), spin: .random(in: 0..<Double.pi),
                     spinSpeed: .random(in: -8...8), color: colors.randomElement()!)
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    /// Pops the next candies in the celebration; then shows the card.
    private func updateParty() {
        while !party.isEmpty && Double(partyPopped) * partyStep <= timer {
            let p = party.removeLast()
            if let kind = grid[p] {
                vanish.append(Vanish(kind: kind, power: special[p], cell: p))
                sparkle(p, colorOf(kind), count: 10, speed: 1.4)
            }
            grid[p] = nil
            special[p] = nil
            partyPopped += 1
        }
        if party.isEmpty && vanish.isEmpty && timer > 0.4 {
            phase = .won
            timer = 0
        }
    }

    // MARK: - Time

    /// Moves the game on to `date`. Called once per screen frame.
    func tick(_ date: Date) {
        let dt = min(date.timeIntervalSince(lastTick ?? date), 0.05)
        lastTick = date
        guard dt > 0 else { return }
        update(dt)
    }

    private func update(_ dt: Double) {
        time += dt
        timer += dt
        #if DEBUG
        // Launch with -autoplay to watch the game play itself (handy for testing in the simulator)
        if phase == .idle, timer > 0.7, ProcessInfo.processInfo.arguments.contains("-autoplay"),
           let (a, b) = findHint() {
            trySwap(a, b)
        }
        #endif
        if phase == .party {
            updateParty()
        } else if phase == .won && timer >= AUTO_NEXT {
            nextLevel()
        } else if phase == .swap && timer >= SWAP_TIME {
            finishSwap()
        } else if phase == .pop && timer >= POP_TIME {
            drop()
        } else if phase == .fall {
            var landed = true
            for p in allCells where fall[p] > 0 {
                speed[p] += FALL_ACCEL * dt
                fall[p] = max(0, fall[p] - speed[p] * dt)
                landed = landed && fall[p] == 0
            }
            if landed { settle() }
        }

        for i in particles.indices {
            particles[i].pos.x += particles[i].vel.dx * dt
            particles[i].pos.y += particles[i].vel.dy * dt
            particles[i].vel.dy += 7.8 * dt
            particles[i].age += dt
        }
        particles.removeAll { $0.age >= 0.6 }
        for i in rings.indices { rings[i].age += dt }
        for i in beams.indices { beams[i].age += dt }
        for i in blasts.indices { blasts[i].age += dt }
        for i in bolts.indices { bolts[i].age += dt }
        for i in swims.indices { swims[i].age += dt }
        for i in vanish.indices { vanish[i].age += dt }
        rings.removeAll { $0.age >= 0.35 }
        beams.removeAll { $0.age >= EFFECT_TIME }
        blasts.removeAll { $0.age >= EFFECT_TIME }
        bolts.removeAll { $0.age >= EFFECT_TIME }
        swims.removeAll { $0.age >= SWIM_TIME }
        vanish.removeAll { $0.age >= VANISH_TIME }
        for i in popups.indices {
            if popups[i].age >= 0 { popups[i].pos.y -= 0.625 * dt }
            popups[i].age += dt
        }
        popups.removeAll { $0.age >= 0.9 }
        for i in confetti.indices {
            confetti[i].y += confetti[i].fallSpeed * dt
            confetti[i].sway += 3 * dt
            confetti[i].x += sin(confetti[i].sway) * 0.08 * dt
            confetti[i].spin += confetti[i].spinSpeed * dt
        }
        confetti.removeAll { $0.y > 1.05 }
        if let m = message {
            message = m.left > dt ? (m.text, m.left - dt) : nil
        }
    }

    // MARK: - Touch (point is in cell units from the board's top-left corner)

    private func cellAt(_ point: CGPoint) -> Pos? {
        let p = Pos(Int(floor(point.x)), Int(floor(point.y)))
        return p.inside ? p : nil
    }

    private func tap(_ cell: Pos) {
        guard phase == .idle, grid[cell] != nil else { return }
        if let s = selected, abs(s.x - cell.x) + abs(s.y - cell.y) == 1 {
            trySwap(s, cell)
        } else {
            selected = selected == cell ? nil : cell
        }
    }

    func touchMoved(_ point: CGPoint) {
        if !touching {
            touching = true
            if phase == .party {   // no need to wait for the celebration
                nextLevel()
                return
            }
            if let cell = cellAt(point), phase == .idle {
                tap(cell)
                dragFrom = (cell, point)
            }
            return
        }
        guard let (cell, start) = dragFrom else { return }
        let dx = point.x - start.x, dy = point.y - start.y
        if max(abs(dx), abs(dy)) > 0.45 {
            let step = abs(dx) > abs(dy) ? Pos(dx > 0 ? 1 : -1, 0) : Pos(0, dy > 0 ? 1 : -1)
            let target = Pos(cell.x + step.x, cell.y + step.y)
            dragFrom = nil
            if target.inside { trySwap(cell, target) }
        }
    }

    func touchEnded() {
        touching = false
        dragFrom = nil
    }
}

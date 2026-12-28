import Foundation

// ── Activities ────────────────────────────────────────────────────────────────
//
// A running process announces itself with `ticker --begin NAME` and leaves with
// `ticker --end NAME`. While one runs, the idle icon shows a small 5×5 LED
// animation in place of the arrow. Every activity has a deadline, so one whose
// end never arrives (a crashed script) disappears on its own.

enum ActivityState: String {
    case running, waiting, ok, fail
}

let activityDefaultLifetime: TimeInterval = 1800
let activityResultHold:      TimeInterval = 10      // how long ✓ or ✗ stays

struct Activity {
    let name:       String
    var color:      LEDColor?            // nil = the ticker's base colour
    var state:      ActivityState
    let started:    Date
    var stateSince: Date
    var deadline:   Date
    let lifetime:   TimeInterval         // as given at begin
}

final class ActivityBoard {
    private(set) var items: [Activity] = []

    var isEmpty: Bool { items.isEmpty }

    /// Starts an activity. Beginning a name that is already there restarts it.
    func begin(_ name: String, color: LEDColor?, lifetime: TimeInterval?, now: Date = Date()) {
        // A lifetime of zero or less would expire at once; use the default.
        let life = lifetime.flatMap { $0 > 0 ? $0 : nil } ?? activityDefaultLifetime
        items.removeAll { $0.name == name }
        items.append(Activity(name: name, color: color, state: .running,
                              started: now, stateSince: now,
                              deadline: now.addingTimeInterval(life), lifetime: life))
    }

    /// Changes the state of a running activity; an unknown name begins one.
    func set(_ name: String, state: ActivityState, color: LEDColor?, now: Date = Date()) {
        guard let i = items.firstIndex(where: { $0.name == name }) else {
            begin(name, color: color, lifetime: nil, now: now)
            set(name, state: state, color: nil, now: now)
            return
        }
        let wasResult = items[i].state == .ok || items[i].state == .fail
        if items[i].state != state { items[i].stateSince = now }
        items[i].state = state
        if let c = color { items[i].color = c }
        if state == .ok || state == .fail {
            items[i].deadline = now.addingTimeInterval(activityResultHold)
        } else if wasResult {
            // Back to work after an end: the short result deadline no longer applies.
            items[i].deadline = now.addingTimeInterval(items[i].lifetime)
        }
    }

    func remove(_ name: String) {
        items.removeAll { $0.name == name }
    }

    /// Drops activities past their deadline; returns the running ones that
    /// timed out, so the caller can note them.
    @discardableResult
    func prune(now: Date = Date()) -> [Activity] {
        let expired = items.filter { $0.deadline <= now }
        items.removeAll { $0.deadline <= now }
        return expired.filter { $0.state == .running || $0.state == .waiting }
    }

    /// The one the icon shows: waiting before a result before running;
    /// among equals the most recent change.
    var shown: Activity? {
        func rank(_ s: ActivityState) -> Int {
            switch s { case .waiting: return 3; case .fail: return 2; case .ok: return 1; case .running: return 0 }
        }
        return items.max { a, b in
            rank(a.state) != rank(b.state) ? rank(a.state) < rank(b.state)
                                           : a.stateSince < b.stateSince
        }
    }
}

// ── Shapes ────────────────────────────────────────────────────────────────────

private func shape(_ rows: [String]) -> [Double] {
    rows.flatMap { $0.map { $0 == "#" ? 1.0 : 0.0 } }
}

private let runningShapes: [[Double]] = [
    shape([".....", ".....", "..#..", ".....", "....."]),   // dot
    shape(([".....", ".###.", ".###.", ".###.", "....."])), // small square
    shape(["#####", "#####", "#####", "#####", "#####"]),   // full
    shape(["#####", "#...#", "#...#", "#...#", "#####"]),   // frame
    shape(["#...#", ".....", "..#..", ".....", "#...#"]),   // corners
    shape(["..#..", ".###.", "#####", ".###.", "..#.."]),   // diamond
]

private let waitingShape = shape([".###.", "#...#", "..##.", ".....", "..#.."])   // ?
private let okShape      = shape([".....", "....#", "...#.", "#.#..", ".#..."])   // ✓
private let failShape    = shape(["#...#", ".#.#.", "..#..", ".#.#.", "#...#"])   // ✗

private let holdTime  = 0.05     // a running shape stays this long
private let morphTime = 0.15     // then fades into the next
private let stagger   = 0.5      // share of the morph spent waiting on distance

/// Distance of each LED from the centre, 0…1.
private let centreDistance: [Double] = (0..<25).map { i in
    let dx = Double(i % 5 - 2), dy = Double(i / 5 - 2)
    return (dx * dx + dy * dy).squareRoot() / 8.0.squareRoot()
}

private func smooth(_ x: Double) -> Double {
    let t = min(1, max(0, x))
    return t * t * (3 - 2 * t)
}

/// Fades `a` into `b`. LEDs that light up start in the centre and spread out;
/// LEDs that go dark start at the edge and close in.
private func morph(_ a: [Double], _ b: [Double], _ p: Double) -> [Double] {
    (0..<25).map { i in
        let from = a[i], to = b[i]
        guard from != to else { return from }
        let d     = to > from ? centreDistance[i] : 1 - centreDistance[i]
        let local = (p - d * stagger) / (1 - stagger)
        return from + (to - from) * smooth(local)
    }
}

/// The 5×5 brightness grid (0…1, row by row) for an activity at `now`.
func activityFrame(_ a: Activity, now: Date = Date()) -> [Double] {
    // Never negative: the wall clock can step back (time sync after wake),
    // and a negative step would index before the first shape.
    let t = max(0, now.timeIntervalSince(a.stateSince))
    switch a.state {
    case .running:
        let period = holdTime + morphTime
        let n      = runningShapes.count
        let step   = Int(t / period)
        let within = t - Double(step) * period
        let cur    = runningShapes[step % n]
        guard within > holdTime else { return cur }
        return morph(cur, runningShapes[(step + 1) % n], (within - holdTime) / morphTime)
    case .waiting:
        // Breathes between dim and full, 1.6 s per breath.
        let b = 0.3 + 0.7 * (0.5 + 0.5 * cos(2 * .pi * t / 1.6))
        return waitingShape.map { $0 * b }
    case .ok:
        return morph(Array(repeating: 0, count: 25), okShape, t / 0.6)
    case .fail:
        // Blinks three times, then stays.
        let on = t > 1.5 || Int(t / 0.25) % 2 == 0
        return on ? failShape : Array(repeating: 0, count: 25)
    }
}

/// The activity as five LED columns of eight rows, the grid in rows 1…5 so it
/// sits where the text sits.
func activityColumns(_ a: Activity, base: LEDColor, now: Date = Date()) -> [ColoredColumn] {
    let grid  = activityFrame(a, now: now)
    let color = a.state == .fail ? .red : (a.state == .ok ? .green : (a.color ?? base))
    return (0..<5).map { x in
        var levels = [UInt8](repeating: 0, count: ledRows)
        for y in 0..<5 { levels[y + 1] = UInt8(min(255, max(0, grid[y * 5 + x] * 255))) }
        return ColoredColumn(value: 0, color: color, levels: levels)
    }
}

/// Parses "90", "90s", "30m", "2h" into seconds.
func parseLifetime(_ s: String) -> TimeInterval? {
    let t = s.trimmingCharacters(in: .whitespaces).lowercased()
    guard let unit = t.last else { return nil }
    let factor: Double
    switch unit {
    case "s": factor = 1
    case "m": factor = 60
    case "h": factor = 3600
    default:  return Double(t)
    }
    return Double(t.dropLast()).map { $0 * factor }
}

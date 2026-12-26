import SwiftUI

/// The toolbar's sync arrows. While syncing they turn steadily and a blue glow drifts along them the other way.
/// When it's done the glow speeds up first, fading to green and a little wider if the sync succeeded. The arrows follow it,
/// speed up and settle upright.
/// `SyncActivity` decides when it starts and finishes, so uploads and the syncs that follow them are one spin.
struct SyncIcon: View {
    let activity: SyncActivity.State
    /// The last sync failed. Shown once the arrows have come to rest.
    var hasProblem = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: Phase = .idle
    /// Kept when a new sync interrupts the finish, so the glow carries on from where it is.
    @State private var glowStart = Date()
    @State private var glowTurn = 0.0
    /// Picked anew for every sync, so the glow never moves the same way twice.
    @State private var motion = Motion.random()

    /// `glow` is how the glow looked when the phase began.
    enum Phase: Equatable {
        case idle
        case spinning(since: Date, from: Double, glow: Glow = Glow())
        case finishing(since: Date, from: Double, succeeded: Bool, glow: Glow = Glow(strength: 1))
    }

    /// How the glow drifts and breathes during one sync.
    struct Motion: Equatable {
        /// Where the glow begins, in degrees.
        var start: Double
        /// Average degrees per second.
        var pace: Double
        /// Two waves that make it linger and rush: how fast they go, where they begin, and their share of the pace.
        var slow: Wave, quick: Wave
        /// Two waves for the breathing, whose sizes add up to 1.
        var breathSlow: Wave, breathQuick: Wave

        struct Wave: Equatable {
            var frequency, offset, size: Double
        }

        static func random() -> Motion {
            func wave(_ frequency: ClosedRange<Double>, _ size: Double) -> Wave {
                Wave(frequency: .random(in: frequency), offset: .random(in: 0...(2 * .pi)), size: size)
            }
            // The shares stay below 1 together, or the glow would turn back now and then.
            let share = Double.random(in: 0.35...0.6), breath = Double.random(in: 0.5...0.7)
            return Motion(
                start: .random(in: 0..<360), pace: .random(in: 125...180),
                slow: wave(0.75...1.4, share), quick: wave(1.9...2.9, .random(in: 0.15...(0.92 - share))),
                breathSlow: wave(1.4...2.3, breath), breathQuick: wave(2.7...3.8, 1 - breath)
            )
        }

        func drift(at time: Double) -> Double {
            func sway(_ wave: Wave) -> Double { pace * wave.size / wave.frequency * sin(wave.frequency * time + wave.offset) }
            return start - pace * time + sway(slow) + sway(quick)
        }

        /// Stays within -1...1.
        func breath(at time: Double) -> Double {
            func swell(_ wave: Wave) -> Double { wave.size * sin(wave.frequency * time + wave.offset) }
            return swell(breathSlow) + swell(breathQuick)
        }
    }

    /// Each value goes from 0 to 1.
    struct Glow: Equatable {
        var strength = 0.0
        var green = 0.0
        /// How much wider it is than while syncing.
        var spread = 0.0

        func blended(to other: Glow, by amount: Double) -> Glow {
            let t = min(max(amount, 0), 1)
            return Glow(strength: strength + (other.strength - strength) * t,
                        green: green + (other.green - green) * t,
                        spread: spread + (other.spread - spread) * t)
        }
    }

    /// Degrees per second while syncing.
    static let speed: Double = 230
    /// How long the arrows keep their pace while the glow is already speeding up.
    nonisolated static let arrowDelay: Double = 0.3
    /// How long the glow, and after it the arrows, take to speed up and settle.
    nonisolated static let rushDuration: Double = 0.9
    nonisolated static let finishDuration = arrowDelay + rushDuration
    nonisolated static let greenFadeDuration: Double = 0.45
    /// How long the green glow lingers after the arrows stop.
    nonisolated static let glowFadeDuration: Double = 0.7
    /// Until the icon is back to normal.
    nonisolated static let finishTime = finishDuration + glowFadeDuration + 0.05

    var body: some View {
        TimelineView(.animation(paused: phase == .idle || reduceMotion)) { context in
            if hasProblem, phase == .idle, !activity.isSpinning {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                    .toolbarIconColor(.orange)
            } else if reduceMotion {
                arrows
            } else {
                glowingArrows(at: context.date)
            }
        }
        .opacity(reduceMotion && activity.isSpinning ? 0.5 : 1)
        .onChange(of: activity, initial: true) { _, activity in
            let now = Date()
            let angle = Self.angle(in: phase, at: now)
            let glow = Self.glow(in: phase, at: now)
            if activity.isSpinning {
                if phase == .idle {
                    glowStart = now
                    motion = .random()
                }
                glowTurn += Self.glowBoost(in: phase, at: now)
                phase = .spinning(since: now, from: angle, glow: glow)
            } else if case .finishing(_, let succeeded) = activity, case .spinning = phase {
                phase = .finishing(since: now, from: angle, succeeded: succeeded, glow: glow)
            }
        }
        .task(id: phase) {
            guard case .finishing(_, _, let succeeded, _) = phase else { return }
            let duration = Self.finishDuration + (succeeded ? Self.glowFadeDuration : 0)
            try? await Task.sleep(for: .seconds(duration + 0.05))
            if !Task.isCancelled { phase = .idle }
        }
    }

    private var arrows: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
    }

    private func glowingArrows(at date: Date) -> some View {
        let turned = arrows
            .rotationEffect(.degrees(Self.angle(in: phase, at: date)))
            .scaleEffect(Self.scale(in: phase, at: date))
        let glow = Self.glow(in: phase, at: date)
        let time = date.timeIntervalSince(glowStart)
        let breath = motion.breath(at: time)
        let highlight = highlight(glow, at: time, breath: breath, turn: glowTurn + Self.glowBoost(in: phase, at: date))
            .padding(-6) // The turning arrowheads reach past the icon's edge
            .mask { turned }

        return turned
            .overlay { highlight.opacity(glow.strength) }
            .background {
                // Blurring lines this thin washes them out, so each layer is stacked to read as light
                ZStack {
                    ForEach(0..<4, id: \.self) { _ in highlight.blur(radius: 4.5 + breath + glow.spread) }
                        .opacity(0.75 + 0.25 * breath)
                    ForEach(0..<2, id: \.self) { _ in highlight.blur(radius: 1.5) }
                }
                .opacity(glow.strength)
            }
    }

    /// A soft patch of colour that moves counter-clockwise, against the arrows.
    private func highlight(_ glow: Glow, at time: Double, breath: Double, turn: Double) -> AngularGradient {
        let color = Color.blue.mix(with: .green, by: glow.green)
        let halfWidth = 0.21 + 0.1 * breath + 0.06 * glow.spread
        let bell: [(offset: Double, level: Double)] = [(-1, 0), (-0.5, 0.6), (0, 1), (0.5, 0.6), (1, 0)]
        let stops = bell.map {
            Gradient.Stop(color: color.opacity($0.level), location: 0.5 + halfWidth * $0.offset)
        }
        return AngularGradient(gradient: Gradient(stops: stops), center: .center,
                               angle: .degrees(motion.drift(at: time) - turn))
    }

    /// How far the arrows are in speeding up and settling, from 0 to 1.
    private static func arrowProgress(since: Date, at date: Date) -> Double {
        min(max((date.timeIntervalSince(since) - arrowDelay) / rushDuration, 0), 1)
    }

    /// The extra full turn the glow makes at the finish, ahead of the arrows.
    static func glowBoost(in phase: Phase, at date: Date) -> Double {
        guard case .finishing(let since, _, _, _) = phase else { return 0 }
        let t = min(max(date.timeIntervalSince(since) / rushDuration, 0), 1)
        return 360 * t * t * (3 - 2 * t)
    }

    static func glow(in phase: Phase, at date: Date) -> Glow {
        switch phase {
        case .idle:
            return Glow()
        case .spinning(let since, _, let start):
            return start.blended(to: Glow(strength: 1), by: date.timeIntervalSince(since) / 0.3)
        case .finishing(let since, _, let succeeded, let start):
            let elapsed = date.timeIntervalSince(since)
            var faded = start
            faded.strength = 0
            guard succeeded else { return start.blended(to: faded, by: elapsed / finishDuration) }
            let green = Glow(strength: 1, green: 1, spread: 1)
            let fade = min(max(elapsed / greenFadeDuration, 0), 1)
            return start.blended(to: green, by: fade * fade * (3 - 2 * fade))
                .blended(to: Glow(strength: 0, green: 1, spread: 1), by: (elapsed - finishDuration) / glowFadeDuration)
        }
    }

    static func scale(in phase: Phase, at date: Date) -> Double {
        guard case .finishing(let since, _, _, _) = phase else { return 1 }
        let t = arrowProgress(since: since, at: date)
        return 1 + 0.06 * sin(.pi * t)
    }

    static func angle(in phase: Phase, at date: Date) -> Double {
        switch phase {
        case .idle:
            return 0
        case .spinning(let since, let from, _):
            return (from + speed * max(date.timeIntervalSince(since), 0)).truncatingRemainder(dividingBy: 360)
        case .finishing(let since, let from, _, _):
            let steady = min(max(date.timeIntervalSince(since), 0), arrowDelay)
            let rushStart = from + speed * arrowDelay
            // At least one full turn, ending upright. The curve starts at the spinning speed and ends at rest
            let distance = ((rushStart + 360) / 360).rounded(.up) * 360 - rushStart
            let t = arrowProgress(since: since, at: date)
            let startSlope = speed * rushDuration
            return from + speed * steady + startSlope * (t * t * t - 2 * t * t + t) + distance * (3 * t * t - 2 * t * t * t)
        }
    }
}

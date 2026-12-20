import SwiftUI
import UIKit
import Combine

struct HockeyTeam: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var abbreviation: String
    var colorHex: String
    var logoData: Data? = nil

    var color: Color {
        let hex = colorHex.trimmingCharacters(
            in: CharacterSet.alphanumerics.inverted
        )

        let value = UInt64(hex, radix: 16) ?? 0x333333

        return Color(
            red: Double((value >> 16) & 255) / 255,
            green: Double((value >> 8) & 255) / 255,
            blue: Double(value & 255) / 255
        )
    }
}

@MainActor
final class ScoreboardController: ObservableObject {

    @Published var home = HockeyTeam(
        name: "Home",
        abbreviation: "HOME",
        colorHex: "E87519"
    ) {
        didSet { save() }
    }

    @Published var away = HockeyTeam(
        name: "Away",
        abbreviation: "AWAY",
        colorHex: "A51E32"
    ) {
        didSet { save() }
    }

    @Published var homeScore = 0 {
        didSet { manualChange(); save() }
    }

    @Published var awayScore = 0 {
        didSet { manualChange(); save() }
    }

    @Published var period = "1" {
        didSet { manualChange(); save() }
    }

    @Published var clockSeconds = 900 {
        didSet { save() }
    }

    @Published var clockRunning = false

    @Published var showClock = false {
        didSet { save() }
    }

    @Published var showScoreboard = true {
        didSet { save() }
    }

    @Published var showLogos = true {
        didSet { save() }
    }

    @Published var opacity = 0.95 {
        didSet { save() }
    }

    @Published var savedTeams: [HockeyTeam] = [] {
        didSet { save() }
    }

    @Published var imported: MatchCard?
    @Published var gameSource: GameSource?
    @Published var syncing = false
    @Published var syncNote = "Manual control"
    var applyingFeed = false
    private var timer: Timer?
    private var clockDeadline: Date?
    private var loading = false

    private let storageKey = "RinkReplayScoreboardV1"

    struct SavedGame: Codable {
        var home: HockeyTeam
        var away: HockeyTeam
        var homeScore: Int
        var awayScore: Int
        var period: String
        var clockSeconds: Int
        var showClock: Bool
        var showScoreboard: Bool
        var showLogos: Bool
        var opacity: Double
        var savedTeams: [HockeyTeam]
        var imported: MatchCard?
        var gameSource: GameSource?
    }

    init() {
        load()
    }

    var clockText: String {
        String(
            format: "%02d:%02d",
            clockSeconds / 60,
            clockSeconds % 60
        )
    }

    func changeScore(homeTeam: Bool, amount: Int) {
        if homeTeam {
            homeScore = max(0, homeScore + amount)
        } else {
            awayScore = max(0, awayScore + amount)
        }
    }

    func setScore(homeTeam: Bool, score: Int) {
        if homeTeam {
            homeScore = max(0, score)
        } else {
            awayScore = max(0, score)
        }
    }

    func toggleClock() {
        if clockRunning {
            stopClock()
            return
        }

        guard clockSeconds > 0 else { return }

        clockRunning = true

        clockDeadline = Date().addingTimeInterval(
            Double(clockSeconds)
        )

        timer?.invalidate()

        timer = Timer.scheduledTimer(
            withTimeInterval: 0.25,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      let deadline = self.clockDeadline
                else { return }

                let remaining = max(
                    0,
                    Int(ceil(deadline.timeIntervalSinceNow))
                )

                if self.clockSeconds != remaining {
                    self.clockSeconds = remaining
                }

                if remaining == 0 {
                    self.stopClock()
                }
            }
        }
    }

    func stopClock() {
        timer?.invalidate()
        timer = nil
        clockDeadline = nil
        clockRunning = false
        save()
    }

    func setClock(minutes: Int, seconds: Int) {
        stopClock()

        clockSeconds =
            max(0, min(99, minutes)) * 60 +
            max(0, min(59, seconds))
    }

    func resetGame() {
        stopClock()
        syncing = false; imported = nil; gameSource = nil
        homeScore = 0
        awayScore = 0
        period = "1"
        clockSeconds = 900
    }

    func saveTeam(_ team: HockeyTeam) {
        if let index = savedTeams.firstIndex(
            where: { $0.id == team.id }
        ) {
            savedTeams[index] = team
        } else {
            savedTeams.append(team)
        }
    }

    func loadTeam(_ team: HockeyTeam, homeTeam: Bool) {
        if homeTeam {
            home = team
        } else {
            away = team
        }
    }

    func deleteTeam(_ team: HockeyTeam) {
        savedTeams.removeAll { $0.id == team.id }
    }

    func setLogo(_ image: UIImage, homeTeam: Bool) {
        let size = CGSize(width: 256, height: 256)

        let scale = min(
            size.width / max(image.size.width, 1),
            size.height / max(image.size.height, 1)
        )

        let width = image.size.width * scale
        let height = image.size.height * scale

        let renderer = UIGraphicsImageRenderer(size: size)

        let resized = renderer.image { _ in
            image.draw(in: CGRect(
                x: (size.width - width) / 2,
                y: (size.height - height) / 2,
                width: width,
                height: height
            ))
        }

        let data = resized.pngData()

        if homeTeam {
            home.logoData = data
        } else {
            away.logoData = data
        }
    }

    func removeLogo(homeTeam: Bool) {
        if homeTeam {
            home.logoData = nil
        } else {
            away.logoData = nil
        }
    }

    func save() {
        guard !loading else { return }

        let game = SavedGame(
            home: home,
            away: away,
            homeScore: homeScore,
            awayScore: awayScore,
            period: period,
            clockSeconds: clockSeconds,
            showClock: showClock,
            showScoreboard: showScoreboard,
            showLogos: showLogos,
            opacity: opacity,
            savedTeams: savedTeams, imported: imported, gameSource: gameSource
        )

        if let data = try? JSONEncoder().encode(game) {
            UserDefaults.standard.set(
                data,
                forKey: storageKey
            )
        }
    }

    func load() {
        guard let data = UserDefaults.standard.data(
            forKey: storageKey
        ),
        let game = try? JSONDecoder().decode(
            SavedGame.self,
            from: data
        ) else { return }

        loading = true

        home = game.home
        away = game.away
        homeScore = game.homeScore
        awayScore = game.awayScore
        period = game.period
        clockSeconds = game.clockSeconds
        showClock = game.showClock
        showScoreboard = game.showScoreboard
        showLogos = game.showLogos
        opacity = game.opacity
        savedTeams = game.savedTeams
        imported = game.imported; gameSource = game.gameSource

        loading = false
    }
}

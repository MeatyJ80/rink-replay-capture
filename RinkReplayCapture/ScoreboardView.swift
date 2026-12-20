import SwiftUI
import PhotosUI
import UIKit

struct ScoreboardView: View {
    @ObservedObject var board: ScoreboardController

    @State private var editingHome = false
    @State private var editingAway = false
    @State private var editingClock = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button {
                editingHome = true
            } label: {
                TeamScoreBox(
                    team: board.home,
                    score: board.homeScore,
                    homeTeam: true,
                    showLogo: board.showLogos
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                editingClock = true
            } label: {
                VStack(spacing: 3) {
                    if board.showClock {
                        Text(board.clockText)
                            .font(.system(
                                size: 20,
                                weight: .bold,
                                design: .monospaced
                            ))
                    }

                    Text("PERIOD \(board.period)")
                        .font(.system(
                            size: 10,
                            weight: .semibold
                        ))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    Color.black.opacity(0.85),
                    in: RoundedRectangle(cornerRadius: 8)
                )
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            Button {
                editingAway = true
            } label: {
                TeamScoreBox(
                    team: board.away,
                    score: board.awayScore,
                    homeTeam: false,
                    showLogo: board.showLogos
                )
            }
            .buttonStyle(.plain)
        }
        .opacity(board.opacity)
        .sheet(isPresented: $editingHome) {
            ScoreEditor(board: board, homeTeam: true)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $editingAway) {
            ScoreEditor(board: board, homeTeam: false)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $editingClock) {
            GameClockEditor(board: board)
                .presentationDetents([.medium, .large])
        }
    }
}

struct TeamScoreBox: View {
    let team: HockeyTeam
    let score: Int
    let homeTeam: Bool
    let showLogo: Bool

    private var title: String {
        let name = team.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let short = team.abbreviation.trimmingCharacters(in: .whitespacesAndNewlines)
        let side = homeTeam ? "HOME" : "AWAY"
        if name.isEmpty || name.uppercased() == side { return short.isEmpty ? side : short.uppercased() }
        return name
    }

    private var subtitle: String {
        let side = homeTeam ? "HOME" : "AWAY"
        let short = team.abbreviation.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return short.isEmpty || short == side || short == title.uppercased() ? side : side + " · " + String(short.prefix(5))
    }

    private var ink: Color {
        let hex = UInt64(team.colorHex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted), radix: 16) ?? 0
        let r = Double((hex >> 16) & 255)
        let g = Double((hex >> 8) & 255)
        let b = Double(hex & 255)
        return r * 0.299 + g * 0.587 + b * 0.114 > 148 ? .black : .white
    }

    var body: some View {
        HStack(spacing: 0) {
            if !homeTeam {
                scoreNumber
            }

            HStack(spacing: 6) {
                if showLogo,
                   let data = team.logoData,
                   let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 25, height: 25)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(
                            size: 13,
                            weight: .heavy
                        ))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    Text(title.uppercased() == (homeTeam ? "HOME" : "AWAY")
                         ? "EDIT TEAM" : subtitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .font(.system(
                            size: 8,
                            weight: .medium
                        ))
                        .opacity(0.8)
                }
            }
            .foregroundStyle(ink)
            .padding(.horizontal, 6)
            .padding(.vertical, 7)

            if homeTeam {
                scoreNumber
            }
        }
        .foregroundStyle(.white)
        .background(team.color)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.3), radius: 3)
    }

    private var scoreNumber: some View {
        Text("\(score)")
            .font(.system(
                size: 26,
                weight: .heavy,
                design: .rounded
            ))
            .monospacedDigit()
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .fixedSize()
            .background(Color.black.opacity(0.75))
    }
}

struct ScoreEditor: View {
    @ObservedObject var board: ScoreboardController
    let homeTeam: Bool

    @Environment(\.dismiss) private var dismiss

    private var team: HockeyTeam {
        homeTeam ? board.home : board.away
    }

    private var score: Binding<Int> {
        Binding(
            get: {
                homeTeam
                    ? board.homeScore
                    : board.awayScore
            },
            set: {
                board.setScore(
                    homeTeam: homeTeam,
                    score: $0
                )
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        TeamScoreBox(team: team, score: score.wrappedValue, homeTeam: homeTeam, showLogo: board.showLogos)

                        HStack(spacing: 28) {
                            Button {
                                board.changeScore(
                                    homeTeam: homeTeam,
                                    amount: -1
                                )
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.system(size: 48))
                            }

                            Text("\(score.wrappedValue)")
                                .font(.system(
                                    size: 52,
                                    weight: .heavy
                                ))
                                .monospacedDigit()

                            Button {
                                board.changeScore(
                                    homeTeam: homeTeam,
                                    amount: 1
                                )
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.system(size: 48))
                            }
                        }
                        .foregroundStyle(team.color)

                        TextField(
                            "Enter score",
                            value: score,
                            format: .number
                        )
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 160)

                    }
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.borderless)
                }
                TeamSettingsView(board: board, homeTeam: homeTeam)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(homeTeam ? "Home • Score & Team" : "Away • Score & Team")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }
}

struct GameClockEditor: View {
    @ObservedObject var board: ScoreboardController

    @Environment(\.dismiss) private var dismiss
    @State private var minutes = 15
    @State private var seconds = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("Period") {
                    Picker("Period", selection: $board.period) {
                        ForEach(
                            ["1", "2", "3", "OT", "SO"],
                            id: \.self
                        ) {
                            Text($0).tag($0)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Game Clock") {
                    Toggle(
                        "Show game clock",
                        isOn: $board.showClock
                    )

                    Text(board.clockText)
                        .font(.system(
                            size: 42,
                            weight: .bold,
                            design: .monospaced
                        ))
                        .frame(maxWidth: .infinity)

                    Button(
                        board.clockRunning
                            ? "Pause Clock"
                            : "Start Clock"
                    ) {
                        board.toggleClock()
                    }

                    Stepper(
                        "Minutes: \(minutes)",
                        value: $minutes,
                        in: 0...99
                    )

                    Stepper(
                        "Seconds: \(seconds)",
                        value: $seconds,
                        in: 0...59
                    )

                    Button("Set Clock") {
                        board.setClock(
                            minutes: minutes,
                            seconds: seconds
                        )
                    }
                }
            }
            .navigationTitle("Game Clock")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                minutes = board.clockSeconds / 60
                seconds = board.clockSeconds % 60
            }
        }
    }
}

struct TeamSettingsView: View {
    @ObservedObject var board: ScoreboardController
    let homeTeam: Bool

    @State private var selectedPhoto: PhotosPickerItem?

    private var team: Binding<HockeyTeam> {
        Binding(
            get: {
                homeTeam ? board.home : board.away
            },
            set: {
                if homeTeam {
                    board.home = $0
                } else {
                    board.away = $0
                }
            }
        )
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: { team.wrappedValue.color },
            set: { color in
                var red: CGFloat = 0
                var green: CGFloat = 0
                var blue: CGFloat = 0
                var alpha: CGFloat = 0

                guard UIColor(color).getRed(
                    &red,
                    green: &green,
                    blue: &blue,
                    alpha: &alpha
                ) else { return }

                team.wrappedValue.colorHex = String(
                    format: "%02X%02X%02X",
                    Int(red * 255),
                    Int(green * 255),
                    Int(blue * 255)
                )
            }
        )
    }

    var body: some View {
        Section(homeTeam ? "Home Team" : "Away Team") {
            LabeledContent("Name") {
                TextField("Team name", text: team.name)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
            }

            TextField(
                "Short name (optional)",
                text: team.abbreviation
            )
            .textInputAutocapitalization(.characters)

            ColorPicker(
                "Scoreboard color",
                selection: colorBinding,
                supportsOpacity: false
            )

            if let data = team.wrappedValue.logoData,
               let image = UIImage(data: data) {
                HStack {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 64, height: 64)

                    Spacer()

                    Button("Remove Logo", role: .destructive) {
                        board.removeLogo(homeTeam: homeTeam)
                    }
                }
            }

            PhotosPicker(
                selection: $selectedPhoto,
                matching: .images
            ) {
                Label(
                    "Choose Team Logo",
                    systemImage: "photo"
                )
            }

            Button("Save Team Profile") {
                board.saveTeam(team.wrappedValue)
            }

            if !board.savedTeams.isEmpty {
                Menu("Load Saved Team") {
                    ForEach(board.savedTeams) { saved in
                        Button(saved.name) {
                            board.loadTeam(
                                saved,
                                homeTeam: homeTeam
                            )
                        }
                    }
                }
            }
        }
        .onChange(of: selectedPhoto) { _, item in
            Task {
                guard let item,
                      let data = try? await item.loadTransferable(
                        type: Data.self
                      ),
                      let image = UIImage(data: data)
                else { return }

                board.showLogos = true
                board.setLogo(
                    image,
                    homeTeam: homeTeam
                )
            }
        }
    }
}

struct ScoreboardSettingsView: View {
    @ObservedObject var board: ScoreboardController

    @Environment(\.dismiss) private var dismiss
    @State private var confirmReset = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Game day") {
                    NavigationLink("Import game • GameSheet or JSON") { GameImport(board: board) }
                    if board.imported != nil { Text(board.syncing ? "Sync on • " + board.syncNote : board.syncNote).font(.caption) }
                    ForEach([true,false],id: \.self) { home in
                        Stepper((home ? board.home.name : board.away.name) + "  " + String(home ? board.homeScore : board.awayScore), onIncrement: { board.changeScore(homeTeam:home,amount:1) }, onDecrement: { board.changeScore(homeTeam:home,amount:-1) })
                    }
                }
                Section("Appearance") {
                    Toggle(
                        "Show scoreboard",
                        isOn: $board.showScoreboard
                    )

                    Toggle(
                        "Show team logos",
                        isOn: $board.showLogos
                    )

                    Toggle(
                        "Show game clock",
                        isOn: $board.showClock
                    )

                    VStack(alignment: .leading) {
                        Text("Scoreboard opacity")

                        Slider(
                            value: $board.opacity,
                            in: 0.3...1.0
                        )
                    }
                }

                TeamSettingsView(
                    board: board,
                    homeTeam: true
                )

                TeamSettingsView(
                    board: board,
                    homeTeam: false
                )

                Section("Game Management") {
                    Button("Reset Game", role: .destructive) {
                        confirmReset = true
                    }
                }
            }
            .navigationTitle("Scoreboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "Reset the game score and clock?",
                isPresented: $confirmReset
            ) {
                Button("Reset Game", role: .destructive) {
                    board.resetGame()
                }

                Button("Cancel", role: .cancel) {}
            }
        }
    }
}

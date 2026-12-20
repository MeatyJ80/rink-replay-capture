import SwiftUI
import ImageIO

private final class FixedHost: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
enum GameFeed {
    static func fetch(_ raw: String, image: Bool = false) async throws -> Data {
        guard let url = URL(string:raw), url.scheme == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil,
              host == "gamesheetstats.com" || (image && (host.hasSuffix(".gamesheet.app") || host.hasSuffix(".gamesheetstats.com") || host == "d33v4339jhl8k0.cloudfront.net")) else { throw URLError(.badURL) }
        var req = URLRequest(url:url, cachePolicy:.reloadIgnoringLocalCacheData, timeoutInterval:10)
        req.httpShouldHandleCookies = false
        let session = URLSession(configuration:.ephemeral,delegate:FixedHost(),delegateQueue:nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for:req)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.expectedContentLength <= 2_000_000 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }
    static func card(_ source: GameSource) async throws -> MatchCard {
        let data = try await fetch(source.endpoint)
        guard let result = MatchCard.parse(data,source:source) else { throw URLError(.cannotParseResponse) }
        return result
    }
    static func logo(_ link:String?) async -> Data? {
        guard let link, let data = try? await fetch(link,image:true),
              let source = CGImageSourceCreateWithData(data as CFData,nil),
              let thumb = CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:256] as CFDictionary) else { return nil }
        return UIImage(cgImage:thumb).pngData()
    }
}

@MainActor
extension ScoreboardController {
    func importCard(_ card: MatchCard, source: GameSource?, logos: [Data?]) {
        syncing = false
        stopClock()
        func club(_ team: Lineup, _ fallback: String, _ index: Int) -> HockeyTeam {
            let saved = savedTeams.first { $0.name.caseInsensitiveCompare(team.name) == .orderedSame }
            return HockeyTeam(name:team.name,abbreviation:saved?.abbreviation ?? String(team.name.uppercased().prefix(4)),
                              colorHex:team.color ?? saved?.colorHex ?? fallback,logoData:logos[index] ?? saved?.logoData)
        }
        home = club(card.home,"E87519",0)
        away = club(card.away,"A51E32",1)
        homeScore = card.home.score ?? 0
        awayScore = card.away.score ?? 0
        period = card.period ?? "1"
        showClock = false
        imported = card
        gameSource = source
        syncNote = "Loaded on this device • check the clock before play"
        save()
    }
    func manualChange() {
        if syncing && !applyingFeed { syncing = false; syncNote = "Sync paused for manual edit" }
    }
    func runSync() async {
        guard syncing, let source = gameSource, let original = imported else { return }
        var misses = 0
        while syncing && !Task.isCancelled {
            do {
                let next = try await GameFeed.card(source)
                guard !Task.isCancelled, syncing, source == gameSource else { return }
                guard next.home.name == original.home.name, next.away.name == original.away.name,
                      let h = next.home.score, let a = next.away.score else {
                    syncing = false; syncNote = "Check game or unavailable scores. Manual control active."; return
                }
                applyingFeed = true
                if homeScore != h { homeScore = h }
                if awayScore != a { awayScore = a }
                if let p = next.period, period != p { period = p }
                applyingFeed = false
                misses = 0
                syncNote = "Checked " + Date().formatted(date:.omitted,time:.standard) + (next.period == nil ? " • period manual" : "")
            } catch {
                guard !Task.isCancelled && syncing else { return }
                misses += 1
                syncNote = "Update unavailable • keeping current scores"
                if misses >= 3 { syncing = false; syncNote = "Sync paused • check connection"; return }
            }
            do { try await Task.sleep(for:.seconds(30)) } catch { return }
        }
    }
}

struct GameImport: View {
    @ObservedObject var board: ScoreboardController
    @State private var address = ""
    @State private var season = ""
    @State private var pasted = ""
    @State private var draft: MatchCard?
    @State private var candidate: GameSource?
    @State private var logos: [Data?] = [nil,nil]
    @State private var pending = false
    @State private var note = ""
    @State private var task: Task<Void,Never>?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            Section("GameSheet • public box score") {
                TextField("Game link or numeric game ID",text:$address).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Season ID if using a number",text:$season).keyboardType(.numberPad)
                Button("Preview game") { lookup() }.disabled(pending)
                Text("Use a gamesheetstats.com/seasons/…/games/… link. Public data can be delayed or unavailable. Never enter a scoring key.").font(.caption)
            }.disabled(pending)
            DisclosureGroup("Other scorekeepers • JSON") {
                Text("Paste a public export with home and away objects. Each requires name. Optional fields include score, colorHex and players.")
                TextEditor(text:$pasted).frame(height:88).autocorrectionDisabled()
                Button("Preview offline") {
                    draft = MatchCard.parse(Data(pasted.utf8)); logos = [nil,nil]; candidate = nil
                    note = draft == nil ? "Check the two team names and JSON format." : ""
                }
            }.disabled(pending)
            if pending { ProgressView("Reading game…") }
            if !note.isEmpty { Text(note).foregroundStyle(.orange) }
            if let card = draft {
                Section("Review before replacing scoreboard") {
                    Text(card.details)
                    ForEach(0..<2,id:\.self) { i in
                        let side = i == 0 ? card.home : card.away
                        HStack {
                            if let data = logos[i], let image = UIImage(data:data) { Image(uiImage:image).resizable().scaledToFit().frame(width:38,height:38) }
                            Text((i == 0 ? "Home • " : "Away • ") + side.name)
                            Spacer()
                            Text(String(side.score ?? 0)).bold()
                        }
                    }
                    Text("Period " + (card.period ?? "1") + " • Missing scores start at zero. The clock will pause and hide.").font(.caption)
                    Button("Apply game") { board.importCard(card,source:candidate,logos:logos); dismiss() }.buttonStyle(.borderedProminent)
                }
            }
            if let card = board.imported {
                Section("Last import • saved offline") {
                    Text(card.home.name + " vs " + card.away.name)
                    Text(card.details)
                    if board.gameSource != nil {
                        Toggle("Sync public scores and period",isOn:$board.syncing)
                        Text("Checks every 30 seconds while open. Manual score or period edits pause sync.").font(.caption)
                    }
                    Text(board.syncNote).font(.caption)
                    roster(card.home)
                    roster(card.away)
                    Button("Forget import and rosters",role:.destructive) {
                        board.syncing = false; board.imported = nil; board.gameSource = nil; board.save()
                    }
                }
            }
        }.navigationTitle("Import game").onDisappear { task?.cancel() }
    }
    private func roster(_ side: Lineup) -> some View {
        DisclosureGroup(side.name + " • " + String(side.players.count)) {
            Text(side.players.isEmpty ? "No public lineup" : side.players.joined(separator:"\n"))
        }
    }
    private func lookup() {
        draft = nil
        guard let ref = GameSource(address,season:season) else { note = "Paste a full game URL or enter both numeric IDs."; return }
        pending = true; note = ""
        task = Task { @MainActor in
            defer { pending = false }
            do {
                let card = try await GameFeed.card(ref)
                async let first = GameFeed.logo(card.home.logo)
                async let second = GameFeed.logo(card.away.logo)
                let pair = await (first,second)
                guard !Task.isCancelled else { return }
                logos = [pair.0,pair.1]; candidate = ref; draft = card
            } catch { note = "No public game found. Check IDs and internet or enter teams manually." }
        }
    }
}

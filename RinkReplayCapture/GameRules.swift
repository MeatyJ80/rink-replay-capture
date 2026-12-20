import Foundation
import CoreGraphics

struct GameSource: Codable, Equatable {
    let season: String
    let game: String
    static func number(_ s: String) -> Bool {
        (1...12).contains(s.count) && s.utf8.allSatisfy { (48...57).contains($0) } && Int(s) != 0
    }
    init?(_ raw: String, season fallback: String = "") {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var sid = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        var gid = input
        if !Self.number(input) {
            guard let url = URLComponents(string: input), url.scheme?.lowercased() == "https",
                  ["gamesheetstats.com","www.gamesheetstats.com"].contains(url.host?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { return nil }
            let p = url.path.split(separator: "/").map(String.init)
            if p.count >= 4, ["seasons","leagues"].contains(p[0]), p[2] == "games" {
                sid = p[1]; gid = p[3]
            } else if p.count == 2, p[0] == "games" { gid = p[1] }
            else { return nil }
        }
        guard Self.number(sid), Self.number(gid) else { return nil }
        season = sid; game = gid
    }
    var link: String { "https://gamesheetstats.com/seasons/" + season + "/games/" + game }
    var endpoint: String { "https://gamesheetstats.com/api/useBoxScore/getGameStats/" + season + "/games/" + game }
}

struct Lineup: Codable, Equatable {
    let name: String
    let score: Int?
    let color: String?
    let logo: String?
    let players: [String]
}
struct MatchCard: Codable, Equatable {
    let home: Lineup
    let away: Lineup
    let period: String?
    let details: String
    typealias Object = [String: Any]
    static func parse(_ data: Data, source: GameSource? = nil) -> Self? {
        guard data.count <= 2_000_000, let root = (try? JSONSerialization.jsonObject(with: data)) as? Object else { return nil }
        let game = root["data"] as? Object ?? root
        func field(_ obj: Object, _ keys: String...) -> String {
            for k in keys {
                let s = ((obj[k] as? String) ?? (obj[k] as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return String(s.prefix(256)) }
            }
            return ""
        }
        let id = field(game,"gameId")
        if let source, GameSource.number(id), id != source.game { return nil }
        func team(_ raw: Any?) -> Lineup? {
            guard let obj = raw as? Object else { return nil }
            let title = field(obj,"title","name","teamName")
            guard !title.isEmpty else { return nil }
            let score = Int(field(obj,"score","goals","finalScore")).flatMap { (0...999).contains($0) ? $0 : nil }
            let color = field(obj,"colorHex","primaryColor","color").trimmingCharacters(in: CharacterSet(charactersIn:"#"))
            let logo = field(obj,"logo","logoUrl")
            let roster = obj["roster"] as? Object
            let entries = (roster?["players"] ?? obj["players"] ?? obj["roster"]) as? [Object] ?? []
            let players = entries.prefix(60).compactMap { p -> String? in
                let number = field(p,"number","jerseyNumber")
                let name = [field(p,"firstName"),field(p,"lastName")].filter { !$0.isEmpty }.joined(separator:" ")
                let value = [number.isEmpty ? "" : "#" + number,name.isEmpty ? field(p,"name","title") : name].filter { !$0.isEmpty }.joined(separator:" ")
                return value.isEmpty ? nil : String(value.prefix(80))
            }
            return Lineup(name:String(title.prefix(60)),score:score,color:color.count == 6 && color.allSatisfy({ $0.isHexDigit }) ? color : nil,logo:logo.isEmpty ? nil : logo,players:players)
        }
        guard let home = team(game["home"] ?? game["homeTeam"]),
              let away = team(game["visitor"] ?? game["away"] ?? game["visitorTeam"] ?? game["awayTeam"]) else { return nil }
        let p = field(game,"currentPeriod","period").uppercased()
        let details = [field(game,"gameNumber"),field(game,"date"),field(game,"location","venue"),field(game,"gameStatus","status")].filter { !$0.isEmpty }.joined(separator:" • ")
        return Self(home:home,away:away,period:["1","2","3","OT","OT1","SO"].contains(p) ? p : nil,details:details)
    }
}

enum GameRules {
    static func blocked(busy: Bool, camera: Bool, wide: Bool, rear: Bool, mic: Bool, mapped: Bool, mapValid: Bool, follow: Bool, connected: Bool, broadcast: Bool, keys: Bool, free: Int64?, heat: Int) -> String? {
        if busy { return "Wait for the current recording to finish." }
        if !camera { return "Wait for the camera or check camera permission." }
        if heat >= 3 { return "Cool the phone before starting a new game." }
        if let free, free < 500_000_000 { return "Free at least 500 MB before starting." }
        if mapped || broadcast || follow {
            if !wide || !rear { return "Use the rear camera in landscape." }
            if !mic { return "Enable audio and allow microphone access." }
        }
        if (mapped || follow) && !mapValid { return "Aim at center ice and check the rink outline or remap." }
        if follow && !connected { return "Reconnect the gimbal or turn off Follow." }
        if broadcast && !keys { return "Save keys for selected channels or turn off Record + Live." }
        return nil
    }
    static func previewDelay(heat: Int, latency: Double) -> Double {
        if heat >= 2 { return 0.65 }
        if latency > 0.35 { return 0.32 }
        return heat == 1 ? 0.20 : 0.14
    }
    static func validTarget(_ p: CGPoint) -> Bool {
        p.x.isFinite && p.y.isFinite && (0...1).contains(p.x) && (0...1).contains(p.y)
    }
}

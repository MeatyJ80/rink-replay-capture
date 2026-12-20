let reference = GameSource("https://gamesheetstats.com/seasons/123/games/456?test=1")
precondition(reference != nil && reference == GameSource("456", season:"123"))
precondition(GameSource("456") == nil && GameSource("0",season:"123") == nil)
precondition(GameSource("https://gamesheetstats.com.attacker.invalid/seasons/123/games/456") == nil)
precondition(GameSource("https://gamesheetstats.com/seasons/12/games/../secret") == nil)
let fixture = Data(##"{"gameId":"456","home":{"title":"Waves","finalScore":"3","roster":{"players":[{"number":"9"}]}},"visitor":{"name":"Frost","score":1,"colorHex":"#1234FF"},"period":2}"##.utf8)
let match = MatchCard.parse(fixture,source:reference)
precondition(match?.home.score == 3 && match?.home.players == ["#9"])
precondition(match?.away.color == "1234FF" && match?.away.score == 1 && match?.period == "2")
precondition(MatchCard.parse(fixture,source:GameSource("457",season:"123")) == nil)
precondition(MatchCard.parse(Data("{}".utf8)) == nil)
let offline = Data(##"{"home":{"name":"One"},"away":{"name":"Two","score":-1}}"##.utf8)
precondition(MatchCard.parse(offline)?.away.score == nil && MatchCard.parse(offline)?.home.name == "One")
let encoded = try JSONEncoder().encode(match)
let cached = try JSONDecoder().decode(MatchCard.self,from:encoded)
precondition(cached == match)
for flags in 0..<4096 {
    func bit(_ i:Int) -> Bool { (flags & (1 << i)) != 0 }
    let result = GameRules.blocked(busy:bit(0),camera:bit(1),wide:bit(2),rear:bit(3),mic:bit(4),mapped:bit(5),mapValid:bit(6),follow:bit(7),connected:bit(8),broadcast:bit(9),keys:bit(10),free:bit(11) ? 100 : 5_000_000_000,heat:0)
    var expected = !bit(0) && bit(1) && !bit(11)
    if bit(5) || bit(7) || bit(9) { expected = expected && bit(2) && bit(3) && bit(4) }
    if bit(7) { expected = expected && bit(8) && bit(6) }
    if bit(5) { expected = expected && bit(6) }
    if bit(9) { expected = expected && bit(10) }
    precondition((result == nil) == expected)
}
precondition(GameRules.blocked(busy:false,camera:true,wide:true,rear:true,mic:true,mapped:false,mapValid:false,follow:false,connected:false,broadcast:false,keys:false,free:nil,heat:3) != nil)
precondition(GameRules.previewDelay(heat:2,latency:0) > GameRules.previewDelay(heat:0,latency:0.9))
precondition(GameRules.previewDelay(heat:0,latency:0.9) > GameRules.previewDelay(heat:0,latency:0))
func shot(_ n:Int,_ x:CGFloat,_ d:Double) -> CGPoint? {
    PlayEvidence(time:1,players:n,group:CGPoint(x:x,y:0.5),puck:CGPoint(x:0.99,y:0.5),drift:d,agreement:1,continuous:true,leftBound:0.1,rightBound:0.8).estimate().point
}
precondition(shot(1,0.3,0) == nil && shot(3,CGFloat.nan,0) == nil && shot(4,0.4,Double.infinity) == nil)
precondition(shot(3,0.79,1)?.x == 0.8 && shot(4,0.01,-1)?.x == 0.1)
print("PASS • 4096 readiness combinations plus feed, persistence, heat, link delay and tracking checks")

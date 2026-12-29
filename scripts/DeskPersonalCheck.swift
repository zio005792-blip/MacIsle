import Foundation

@main struct CheckPersonal {
    static func main() throws {
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let clips = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys:nil)
            .filter { $0.lastPathComponent.hasPrefix("gesture-") && $0.pathExtension == "json" }
            .sorted { $0.path < $1.path }
            .map { try JSONDecoder().decode(GestureClip.self, from:Data(contentsOf:$0)) }
        precondition(Set(clips.map(\.flipped)).count == 1)
        let training = PersonalGestures(clips)
        guard let model = training.fit() else { fatalError("Insufficient clips") }
        print(training.summary, model.lateralLimit as Any, model.fistLimit as Any)
        try DeskLibrary.store(model,to:URL(fileURLWithPath:"build/personal/candidate.json"))
        for (i,clip) in clips.enumerated() {
            var rest = clips
            rest.remove(at:i)
            // Relax the production five-cycle minimum only for the small validation folds.
            guard let held = PersonalGestures(rest).fit(minimum:3) else { print("skipped",i); continue }
            let engine = WirelessDouyinEngine(model:held)
            var actions = [String]()
            var fists = 0
            var air = AirControl()
            var pauses = 0
            for frame in clip.frames {
                if let m = frame.motion {
                    let closed = held.acceptsFist(frame.fist,m)
                    if closed { fists += 1 }
                    if closed || m.openPalm {
                        let command = air.input(x:m.x * 0.75,fist:closed,time:frame.seconds,current:0.4)
                        if command == .pause { pauses += 1 }
                    }
                }
                if let dir = engine.update(motion:frame.motion,timeSeconds:frame.seconds) {
                    actions.append(dir == .next ? "+" : "-")
                }
            }
            let cycles = clip.features.map { f -> String in
                let score = held.score(f)
                return score > held.directionThreshold ? "+" : score < -held.directionThreshold ? "-" : "."
            }
            print(i,clip.label.rawValue,cycles.joined(),"replay",actions.joined(),"fist frames",fists,"pauses",pauses)
        }
    }
}

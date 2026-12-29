import Foundation

@main struct DeskRegression {
    static func main() throws {
        let target = DeskWire.address("AA:BB:CC:DD:EE:01")
        precondition(DeskWire.address(" aa-bb-cc-dd-ee-01 ") == target)
        let engine = WirelessDouyinEngine(model: .bundled)
        var actions = 0
        for (i,p) in [0.6,0.59,0.50].enumerated() {
            let m = PalmMotionSample(x:0.3+Double(i)*0.13,y:p,scale:0.16,extensionY:0.1,
              fanA:0.1,fanFX:0,fanArea:0,hasFan:false,openPalm:true,fistRatio:1.9)
            if engine.update(motion:m,timeSeconds:Double(i)*0.08+1) != nil { actions += 1 }
        }
        precondition(actions == 0)
        for i in 0...4 {
            let m = PalmMotionSample(x:0.3,y:0.8-Double(i)*0.105,scale:0.16,extensionY:0.1,
              fanA:0.1,fanFX:0,fanArea:0,hasFan:false,openPalm:true,fistRatio:1.9)
            if engine.update(motion:m,timeSeconds:Double(i)*0.08+3) != nil { actions += 1 }
        }
        precondition(actions == 1)
        var opts = DeskOptions()
        opts.radar = true
        opts.ownerOnlyWake = true
        let decoded = try JSONDecoder().decode(DeskOptions.self,from:JSONEncoder().encode(opts))
        precondition(decoded.radar && decoded.ownerOnlyWake)
        let profile = OwnerProfile(prints:Array(repeating:[0,1],count:5))
        precondition(profile.matches([0.1,0.98]) && !profile.matches([1,0]) && !profile.matches([]))
        var light = LightEngine()
        light.welcomeAt = 20
        var previous = Array(repeating:0,count:180)
        for i in 0...140 {
            let t = Double(i)/50
            light.presenceLevel = min(1,t/0.98)
            let frame = light.render(opts,time:t+20,album:.hue(0.3),beat:0,bands:[]).flatMap { $0.bytes.map(Int.init) }
            precondition(frame.count == 180)
            precondition(zip(previous,frame).allSatisfy { abs($0-$1)<28 })
            previous = frame
        }
        let sample = GestureClip(label:.idle,mirror:true,flipped:false)
        let restored = try JSONDecoder().decode(GestureClip.self,from:JSONEncoder().encode(sample))
        precondition(restored.label.target == 0)
        var next = sample, previousClip = sample, swipe = sample
        next.label = .next
        previousClip.label = .previous
        swipe.label = .left
        var positive = Array(repeating:0.0,count:28)
        positive[6] = 2
        positive[8] = 1
        var negative = positive
        negative[8] = -1
        var sideways = positive
        sideways[6] = 4
        next.features = Array(repeating:positive,count:5)
        previousClip.features = Array(repeating:negative,count:5)
        swipe.features = Array(repeating:sideways,count:3)
        precondition(PersonalGestures([next]).fit() == nil)
        let trained = PersonalGestures([next,previousClip,swipe]).fit()!
        let saved = try JSONDecoder().decode(DeskFanModel.self,from:JSONEncoder().encode(trained))
        precondition(saved.score(positive) > 0.33 && saved.score(negative) < -0.33)
        precondition(saved.score(sideways) == 0 && saved.fistLimit == nil)
        print("Desk regression OK")
    }
}

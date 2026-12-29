import Foundation
import CoreGraphics

@main struct DeskTests {
    @MainActor static func main() throws {
        let empty = (0..<768).map { UInt8(70 + $0 % 49) }
        var person = empty
        for y in 8...12 { for x in 14...16 { person[y*32+x] += 45 } }
        let sampleSet = Array(repeating:empty,count:4)
        let reference = EmptyChair(frames:sampleSet,flipped:true)!
        precondition(reference.matches(empty))
        precondition(reference.matches(empty.map { $0 + 15 }))
        precondition(!reference.matches(person))
        precondition(!reference.matches(person.map { $0 + 12 }))
        precondition(EmptyChair(frames:[empty,person,empty,person],flipped:true) == nil)
        precondition(EmptyChair(frames:Array(repeating:Array(repeating:0,count:768),count:4),flipped:true) == nil)
        let loaded = try JSONDecoder().decode(EmptyChair.self,from:JSONEncoder().encode(reference))
        precondition(loaded.flipped && loaded.matches(empty) && !loaded.matches(person))
        checkStaticSeat(width:18)
        checkStaticSeat(width:6)
        var hand = AirControl()
        for i in 0...8 {
            precondition(hand.input(x:0.5,fist:false,time:Double(i)*0.05,current:0.4) == nil)
        }
        var volume = 0.4
        for i in 9...50 {
            if case let .move(v) = hand.input(x:0.6,fist:false,time:Double(i)*0.05,current:volume) { volume = v }
        }
        precondition(volume == 0.4)
        var quick = AirControl()
        precondition(quick.input(x:0.3,fist:false,time:0,current:0.5) == nil)
        precondition(quick.input(x:0.42,fist:false,time:0.1,current:0.5) == nil)
        precondition(quick.input(x:0.56,fist:false,time:0.2,current:0.5) == nil)
        var close = AirControl()
        for i in 0...8 {
            precondition(close.input(x:0.5,fist:true,time:Double(i)*0.1-2,current:0.5) == nil)
        }
        for t in [-0.2,-0.1] { precondition(close.input(x:0.5,fist:false,time:t,current:0.5) == nil) }
        let pauses = (0...5).compactMap { close.input(x:0.5,fist:true,time:Double($0)*0.1,current:0.5) }
        precondition(pauses == [.pause])
        // Compare all 60 colors with and without a confirmed pinch adjustment.
        var indicator = LightEngine()
        var settings = DeskOptions()
        settings.mode = .still
        func strip(_ t: Double) -> [Glow] {
            indicator.render(settings,time:t,album:.black,beat:0,bands:[])
        }
        let normal = strip(10)
        var heldPinch = PinchDrag()
        for i in 0...12 {
            let t = 10 + Double(i)*0.04
            if let v = heldPinch.input(FingerContact(x:0.5,gap:0.1),time:t,current:0.45) {
                indicator.showAdjustment(v, at:t)
            }
            precondition(strip(t) == normal)
        }
        let value = heldPinch.input(FingerContact(x:0.62,gap:0.1),time:10.52,current:0.45)!
        indicator.showAdjustment(value,at:10.52)
        precondition(strip(10.55) != normal && strip(10.9) == normal)
        indicator.clearAdjustment()
        precondition(strip(10.55) == normal)
        var shortDrag = PinchDrag()
        precondition(shortDrag.input(FingerContact(x:0.5,gap:0.21),time:0,current:0.4) == nil)
        precondition((shortDrag.input(FingerContact(x:0.55,gap:0.22),time:0.07,current:0.4) ?? 0) > 0.4)
        var drag = PinchDrag()
        func pinch(_ x: Double, _ gap: Double, _ t: Double) -> Double? {
            drag.input(FingerContact(x:x,gap:gap),time:t,current:0.4)
        }
        precondition(pinch(0.5,0.6,0) == nil)
        precondition(pinch(0.5,0.1,0.1) == nil)
        precondition(pinch(0.51,0.12,0.22) == nil && drag.held)
        precondition((pinch(0.62,0.21,0.3) ?? 0) > 0.4)
        precondition(pinch(0.3,0.52,0.4) == nil && !drag.held)
        precondition(pinch(0.7,0.08,1.0) == nil)
        precondition((pinch(0.58,0.08,1.12) ?? 1) < 0.4)
        precondition(drag.input(nil,time:1.2,current:0.4) == nil && drag.held)
        precondition(drag.input(nil,time:1.5,current:0.4) == nil && !drag.held)
        // A distant still user may only show up on every third crop.
        let small = SeatEvidence.Signal.rectangle(confidence:0.42,pixels:16,face:true)
        let shoulders = SeatEvidence.Signal.rectangle(confidence:0.32,pixels:42,face:false)
        precondition(small == .tentative && shoulders == .tentative)
        precondition(SeatEvidence.Signal.rectangle(confidence:0.03,pixels:28,face:true) == .empty)
        var evidence = SeatEvidence()
        var visit = SeatVisit()
        func observe(_ time: Int, _ signal: SeatEvidence.Signal, match: Bool = false,
                     motion: Bool = false, active: Bool = false) {
            let t = Double(time) * 0.8
            if let seen = evidence.sample(signal,at:t,seated:visit.admitted,activity:active,motion:motion) {
                visit.observe(person:seen,matched:match,time:t,delay:10)
            }
        }
        observe(0,.empty,motion:true,active:true)
        observe(1,.clear,match:true)
        for i in 2...151 {
            observe(i,i % 3 == 0 ? (i < 76 ? small : shoulders) : .empty)
            precondition(visit.admitted)
        }
        for i in 152...160 { observe(i,.empty) }
        precondition(visit.admitted)
        observe(161,.clear)
        for i in 162...181 { observe(i,.empty,motion:true) }
        precondition(!visit.admitted)
        observe(182,small)
        observe(183,small)
        precondition(!visit.admitted)
        observe(184,.clear,match:true)
        precondition(visit.admitted)
        var ordinary = SeatEvidence()
        precondition(ordinary.sample(small,at:1,seated:false,activity:false,motion:false) == nil)
        precondition(ordinary.sample(small,at:2,seated:false,activity:false,motion:false) == true)
        precondition(ordinary.sample(.empty,at:8,seated:true,activity:false,motion:false) == nil)
        precondition(ordinary.sample(.empty,at:9,seated:true,activity:false,motion:false) == false)
        var seat = SeatVisit()
        func seatSample(_ t: Int, person: Bool, match: Bool = false) {
            seat.observe(person:person,matched:match,time:Double(t),delay:10)
        }
        seatSample(0,person:true)
        precondition(!seat.admitted)
        seatSample(1,person:true,match:true)
        for t in 2...80 { seatSample(t,person:true) }
        precondition(seat.admitted)
        for t in 81...90 { seatSample(t,person:false) }
        precondition(seat.admitted)
        seatSample(91,person:true)
        precondition(seat.admitted && seat.emptySince == nil)
        for t in 92...102 { seatSample(t,person:false) }
        precondition(!seat.admitted)
        seatSample(103,person:true)
        precondition(!seat.admitted)
        seatSample(104,person:true,match:true)
        precondition(seat.admitted)
        let old = try JSONDecoder().decode(DeskOptions.self,from:Data(#"{"seek":true}"#.utf8))
        precondition(!old.seek && !old.swipeTracks)
        var updated = old
        updated.seek = true
        let saved = try JSONDecoder().decode(DeskOptions.self,from: JSONEncoder().encode(updated))
        precondition(saved.seek)
        for dir in [-1,1] {
            var h = AirControl(), disabled = AirControl()
            var events = [HandCommand]()
            for i in 0...10 {
                let x = 0.5 + Double(dir)*(Double(i%5)-2)*0.17
                precondition(disabled.input(x:x,fist:false,time:Double(i)*0.06,current:0) == nil)
                if let e = h.input(x:x,fist:false,time:Double(i)*0.06,current:0,swipeTracks:true) { events.append(e) }
            }
            precondition(events == [.skip(dir)])
        }
        for t in [3.8,3.9] { _ = hand.input(x:0.5,fist:false,time:t,current:0) }
        let fist = (0...18).compactMap { hand.input(x:0.5,fist:true,time:4+Double($0)*0.05,current:0) }
        precondition(fist == [.pause])
        var radar = DeskRadar()
        func sample(_ t:Int,_ db:Double) -> Bool {
            radar.sample(db,time:Double(t),reference:-59,delay:5)
        }
        for i in 0...12 { precondition(!sample(i,-86)) }
        for i in 13...24 { precondition(!sample(i,-50)) }
        precondition(radar.state == .near)
        precondition(!sample(25,-95))
        precondition(!sample(26,-50) && radar.remaining == nil)
        precondition((27...50).filter { sample($0,-86) }.count == 1)
        precondition(radar.state == .away)
        radar.expire(56)
        precondition(radar.state == .unknown)
        var held = AirControl()
        for i in 0...10 {
            precondition(held.input(x:0.3,fist:false,time:Double(i)*0.04,current:0.2) == nil)
        }
        precondition(held.input(x:0.47,fist:false,time:0.46,current:0.2) == nil)
        precondition(held.input(x:0.65,fist:false,time:0.52,current:0.2) == nil)
        for i in 60...64 { precondition(!sample(i,-45)) }
        for i in 65...68 { precondition(!sample(i,-88)) }
        precondition(radar.remaining != nil)
        radar.expire(71)
        precondition(radar.remaining == nil)
        precondition(!sample(72,-88) && radar.remaining == 5)
        var engine = LightEngine()
        var options = DeskOptions()
        for mode in LightMode.allCases {
            options.mode = mode
            let output = engine.render(options,time:1,album:.hue(0.3),beat:0,bands:[])
            precondition(output.count == 60 && output.contains { $0.r > 0 })
        }
        engine.dark = true
        precondition(engine.render(options,time:1,album:.black,beat:0,bands:[]).allSatisfy { $0.bytes == [0,0,0] })
        let target = DeskWire.address("AA:BB:CC:DD:EE:01")
        for invalid in ["ABC","00:00:00:00:00:00","FFFFffffFFFF"] {
            precondition(DeskWire.address(invalid) == nil)
        }
        precondition(DeskReply(Data([77,73,1,4,0]))?.rssi == nil)
        precondition(DeskReply(Data([77,73,1,5,198,7,50]))?.ledFPS == 50)
        let reply = DeskReply(Data([77,73,1,5,198,7]))
        precondition(reply?.flags == 7 && reply?.sequence == 5 && reply?.rssi == -58)
        precondition(DeskReply(Data([77,73,2,5,198,7])) == nil)
        var lights = Array(repeating:Glow.black,count:60)
        lights[0].r = 1
        lights[59].b = 1
        let packet = DeskWire.frame(lights,beacon:target,sequence:255)
        precondition(packet.count == 191 && packet[3] == 255)
        try packet.write(to:URL(fileURLWithPath:"build/desk-test.bin"))
        for global in [false,true] {
            for video in [false,true] {
                precondition(DeskPlayback.target(front:true,global:global,video:video) == (video ? .douyin : nil))
                precondition(DeskPlayback.target(front:false,global:global,video:video) == (global ? .music : nil))
            }
        }
        let musicID = "com.apple.Music", spotifyID = "com.spotify.client"
        precondition(DeskPlayback.musicApp(current:DeskPlayback.douyinID,running:[musicID]) == musicID)
        precondition(DeskPlayback.musicApp(current:DeskPlayback.douyinID,running:[spotifyID,musicID]) == nil)
        precondition(DeskPlayback.musicApp(current:spotifyID,running:[musicID,spotifyID]) == spotifyID)
        precondition(DeskPlayback.musicApp(current:nil,running:[]) == nil)
        for mode in LightMode.allCases {
            var settings = DeskOptions()
            settings.mode = mode
            var strip = LightEngine()
            func frame(_ time: Double) -> [[UInt8]] {
                strip.render(settings,time:time,album:.hue(0.6),beat:0,bands:[]).map { $0.bytes }
            }
            let base = frame(11)
            let original = frame(10.25)
            strip.feedbackAt = 10
            let gold = frame(10.25)
            strip.feedbackSource = .douyin
            precondition(frame(10.25) != gold && gold != original)
            precondition(frame(11) == base)
            for j in 0...40 {
                precondition(frame(10 + Double(j)/40).joined().contains { $0 > 0 })
            }
            strip.dark = true
            precondition(frame(10.25).joined().allSatisfy { $0 == 0 })
        }
        print("Desk gestures, radar, lighting, playback routing and wire passed")
    }
}

extension DeskTests {
    static func checkStaticSeat(width: Int) {
        var evidence = SeatEvidence()
        var visit = SeatVisit()
        let box = CGRect(x:Double(32-width/2)/64,y:0.5,width:Double(width)/64,height:0.25)
        func scene(_ person: Bool, _ annotated: Bool, _ shift: Int = 0, _ bias: UInt8 = 0) -> SeatScene {
            var grid = [UInt8](repeating:150+bias,count:64*48)
            for y in 24..<36 {
                for x in 20..<44 { grid[y*64+x] = 100+bias }
                if person {
                    for x in (33-width/2+shift)..<(31+width/2+shift) {
                        grid[y*64+x] = 45+bias
                    }
                }
            }
            return SeatScene(grid:grid,torso:annotated ? box : nil)
        }
        func frame(_ i:Int,_ signal: SeatEvidence.Signal,_ scene:SeatScene, match:Bool = false) {
            let t = Double(i)*0.8
            if let occupied = evidence.sample(signal,at:t,seated:visit.admitted,activity:false,
                                               motion:false,scene:scene) {
                visit.observe(person:occupied,matched:match,time:t,delay:10)
            }
        }
        frame(0,.clear,scene(true,true),match:true)
        for i in 1...150 {
            // No face, body detection, hand, keyboard or motion for two minutes.
            frame(i,.empty,scene(true,false,i > 100 ? 1 : 0,12))
            precondition(visit.admitted && visit.emptySince == nil)
        }
        for i in 151...157 { frame(i,.empty,scene(false,false)) }
        precondition(visit.admitted)
        frame(158,.empty,scene(true,false))
        precondition(visit.emptySince == nil)
        for i in 159...175 { frame(i,.empty,scene(false,false)) }
        precondition(!visit.admitted)
        frame(176,.empty,scene(true,false))
        frame(177,.clear,scene(true,true))
        precondition(!visit.admitted)
        frame(178,.clear,scene(true,true),match:true)
        precondition(visit.admitted)
    }
}

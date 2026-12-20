import Foundation

@main struct DeskTests {
    @MainActor static func main() throws {
        var hand = AirControl()
        for i in 0...8 {
            precondition(hand.input(x:0.5,fist:false,time:Double(i)*0.05,current:0.4) == nil)
        }
        var volume = 0.4
        for i in 9...50 {
            if case let .move(v) = hand.input(x:0.6,fist:false,time:Double(i)*0.05,current:volume) { volume = v }
        }
        precondition((0.53...0.55).contains(volume))
        for dir in [-1,1] {
            var h = AirControl()
            var events = [HandCommand]()
            for i in 0...10 {
                let x = 0.5 + Double(dir)*(Double(i%5)-2)*0.17
                if let e = h.input(x:x,fist:false,time:Double(i)*0.06,current:0) { events.append(e) }
            }
            precondition(events == [.skip(dir)])
        }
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
        precondition(held.input(x:0.65,fist:false,time:0.52,current:0.2) == .skip(1))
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
        let reply = DeskReply(Data([77,73,1,5,198,7]))
        precondition(reply?.flags == 7 && reply?.sequence == 5 && reply?.rssi == -58)
        precondition(DeskReply(Data([77,73,2,5,198,7])) == nil)
        var lights = Array(repeating:Glow.black,count:60)
        lights[0].r = 1
        lights[59].b = 1
        let packet = DeskWire.frame(lights,beacon:target,sequence:255)
        precondition(packet.count == 191 && packet[3] == 255)
        try packet.write(to:URL(fileURLWithPath:"build/desk-test.bin"))
        print("Desk gestures, radar, lighting and wire passed")
    }
}

import Foundation
import CoreGraphics

@main struct RhythmTests {
    static func main() {
        let red = Glow(r:0.92,g:0.15,b:0.08), cyan = Glow(r:0.04,g:0.74,b:0.85)
        let pink = Glow(r:0.93,g:0.61,b:0.75)
        let pixels = [red,cyan,pink,.black].flatMap { Array(repeating:$0,count:256) }
        let palette = CoverPalette.select(pixels)
        precondition(palette.count == 3 && [red,cyan,pink].allSatisfy(palette.contains))
        precondition(CoverPalette.select([pink,pink]) == [pink])
        precondition(CoverPalette.select([.black]).isEmpty)
        let rgb = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data:nil,width:64,height:64,bitsPerComponent:8,bytesPerRow:256,
                            space:rgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        for (i,c) in [red,cyan].enumerated() {
            ctx.setFillColor(red:c.r,green:c.g,blue:c.b,alpha:1)
            ctx.fill(CGRect(x:i*32,y:0,width:32,height:64))
        }
        let found = CoverPalette.extract(ctx.makeImage()!)
        precondition(found.count == 2 && found.contains { $0.r > 0.85 } && found.contains { $0.b > 0.8 })
        var engine = LightEngine()
        engine.palette = palette
        var opts = DeskOptions()
        opts.brightness = 1
        for n in 1...6 {
            engine.strike(time:Double(n),strength:0.95)
            let frame = engine.render(opts,time:Double(n),album:red,beat:1,bands:[0.8])
            precondition(frame.count == 60)
            let settled = engine.render(opts,time:Double(n)+0.5,album:red,beat:1,bands:[0.8])
            precondition(abs(settled[30].hsv.h - palette[n%3].hsv.h) < 0.001)
            var prior = frame
            for tick in 1...25 {
                let next = engine.render(opts,time:Double(n)+Double(tick)*0.02,album:red,beat:1,bands:[0.8])
                for (a,b) in zip(prior,next) {
                    precondition(abs(a.r-b.r)<0.1 && abs(a.g-b.g)<0.1 && abs(a.b-b.b)<0.1)
                }
                prior = next
            }
            precondition(frame[30] != frame[0])
        }
        // Scalar energy traces, not audio samples. Check across input rates.
        for rate in [44100.0,48000.0,96000.0] {
            var detector = KickOnset()
            func feed(_ bass:Float,_ total:Float,_ ms:Double) -> Int {
                let dt = 128/rate
                var count = 0
                for _ in 0..<Int(ms/(1000*dt)) {
                    if detector.process(bass:bass,level:total,duration:dt) > 0 { count += 1 }
                }
                return count
            }
            precondition(feed(0,0,250) == 0)
            precondition(feed(0.009,0.2,300) == 0)
            precondition(feed(0,0,200) == 0)
            precondition(feed(0.12,0.15,1500) == 1)
            precondition(feed(0,0,300) == 0)
            precondition(feed(0.12,0.15,30) == 1)
            precondition(feed(0,0,60) == 0)
            precondition(feed(0.09,0.11,30) == 0)
            precondition(feed(0,0,115) == 0)
            precondition(feed(0.1,0.13,30) == 1)
        }
        precondition(KickOnset.displacement(age:0.028,strength:1) == 1)
        precondition(KickOnset.displacement(age:0.25,strength:1) == 0)
        print("Cover colors, LED rotation, energy detection and island response passed")
    }
}

// Hardware regression. Quit MacIsle first. Black LED frames, no media commands or image storage.
import Foundation
@main struct CameraRate {
    static func main() {
        let usb = DeskUSBBridge(), vision = DeskVisionHand()
        let lock = NSLock()
        var times = [Double](), sizes = 0, led = [Int](), costs = [Double]()
        func clock() -> Double { ProcessInfo.processInfo.systemUptime }
        usb.onJPEG = { data in
            lock.lock()
            times.append(clock())
            sizes += data.count
            lock.unlock()
            vision.process(jpeg:data,wantPreview:true,detectHand:true,detectPresence:true,matchFace:false,flipVertical:false)
        }
        vision.onPose = { p in
            lock.lock()
            costs.append(clock()-p.timestamp)
            lock.unlock()
        }
        usb.onError = { print($0) }
        usb.onReply = { data in
            lock.lock()
            if let rate = DeskReply(data)?.ledFPS, rate > 0 { led.append(rate) }
            lock.unlock()
        }
        let fast = CommandLine.arguments.contains("--fast")
        if fast { usb.setCameraMode(4) }
        usb.start()
        var frame = Data([77,73,1]) + Data(repeating:0,count:188)
        let start = clock()
        for i in 0..<550 {
            frame[3] = UInt8(truncatingIfNeeded:i)
            usb.sendFrame(frame, video:true)
            Thread.sleep(until:Date(timeIntervalSinceNow:max(0,start+Double(i+1)*0.02-clock())))
        }
        usb.stop()
        lock.lock()
        guard times.count > 5, !led.isEmpty, !costs.isEmpty else { print("No stream"); exit(2) }
        let seconds = times.last! - times.first!
        let gaps = zip(times.dropFirst(),times).map { $0 - $1 }.sorted()
        let fps = Double(gaps.count)/seconds, processed = Double(costs.count-1)/seconds
        let p95 = gaps[gaps.count*95/100], rate = led.sorted()[led.count/2]
        print("JPEG FPS",fps,"bytes/frame",sizes/times.count,"p95 gap ms",Int(p95*1000),
              "Vision FPS",processed,"p95 ms",Int(costs.sorted()[costs.count*95/100]*1000),"LED median",rate)
        exit(processed >= (fast ? 40 : 18) && p95 < (fast ? 0.055 : 0.10) && rate >= 45 ? 0 : 1)
    }
}

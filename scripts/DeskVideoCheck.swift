import AVFoundation
import Vision

// Offline replay. No system commands, live camera, images on disk or media output.
@main struct VideoCheck {
    static func main() throws {
        let asset = AVURLAsset(url: URL(fileURLWithPath:CommandLine.arguments[1]))
        let generator = AVAssetImageGenerator(asset:asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for h in [640,320,240] {
            generator.maximumSize = CGSize(width:h,height:h)
            let vision = DeskVisionHand()
            var pinch = PinchDrag()
            var air = AirControl()
            var level = 0.4
            var times = [Double]()
            var pauses = 0
            var frames = 0
            vision.onPose = { pose in
                let t = pose.timestamp
                if let v = pinch.input(pose.contact,time:t,current:level) {
                    times.append(t)
                    level = v
                }
                if pinch.reservesInput(at:t) {
                    air = AirControl()
                } else if let palm = pose.palm, let motion = pose.motion, motion.openPalm || pose.isFist {
                    if air.input(x:palm.x,fist:pose.isFist,time:t,current:level) == .pause { pauses += 1 }
                }
            }
            for k in 0..<112 {
                autoreleasepool {
                    let time = CMTime(value:Int64(k*3),timescale:30)
                    guard let cg = try? generator.copyCGImage(at:time,actualTime:nil) else { return }
                    frames += 1
                    vision.runVision(cgImage:cg,flipVertical:false,timestamp:time.seconds)
                }
            }
            // Annotated intervals from the supplied two-drag reference clip.
            let ranges = [0.0..<3.1,3.1..<6.35,6.35..<7.95,7.95..<10.0,10..<11.2]
            let counts = ranges.map { range in times.filter { range.contains($0) }.count }
            print(h, frames, counts, "pauses", pauses)
            precondition(frames >= 105 && pauses == 0 && counts[0]+counts[2]+counts[4] == 0 &&
                         counts[1] > 5 && counts[3] > 5)
        }
    }
}

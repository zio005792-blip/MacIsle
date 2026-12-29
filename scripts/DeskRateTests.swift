import Foundation
@main struct DeskRateTests {
    static func main() {
        var link = DeskLinkRate()
        // Healthy but large JPEGs at 10 fps must never downshift.
        for _ in 0..<120 { precondition(!link.window(images:50, corrupt:0)) }
        precondition(link.baud == 1500000)
        precondition(!link.window(images:20, corrupt:60))
        precondition(!link.window(images:115, corrupt:1))
        precondition(!link.window(images:20, corrupt:60))
        precondition(link.window(images:18, corrupt:60))
        precondition(link.baud == 1000000)
        for _ in 0..<3 { precondition(!link.window(images:80, corrupt:12)) }
        precondition(link.window(images:80, corrupt:12) && link.baud == 1500000)
        link.failure()
        precondition(link.baud == 1500000)
        link.failure()
        precondition(link.baud == 1000000)
        link.failure()
        link.failure()
        precondition(link.baud == 460800)
        for _ in 0..<3 { precondition(!link.window(images:50,corrupt:0)) }
        precondition(link.window(images:50,corrupt:0))
        precondition(link.baud == 1000000)
        for _ in 0..<60 { precondition(!link.window(images:90,corrupt:0)) }
        print("PASS low fps, burst loss, sustained errors, retry and compatibility")
    }
}

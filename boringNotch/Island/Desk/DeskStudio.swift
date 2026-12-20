import SwiftUI

@MainActor final class DeskWindow: NSObject, NSWindowDelegate {
    static let shared = DeskWindow()
    let desk = DeskSession()
    var window: NSWindow?
    func show() {
        if window == nil {
            let w = NSWindow(contentRect:NSRect(x:0,y:0,width:720,height:640),
                             styleMask:[.titled,.closable,.miniaturizable,.fullSizeContentView],
                             backing:.buffered,defer:false)
            w.title = "MacIsle · 光轨工作台"
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.appearance = NSAppearance(named:.darkAqua)
            w.contentView = NSHostingView(rootView:DeskStudio(d:desk))
            w.delegate = self
            w.center()
            window = w
        }
        desk.start()
        NSApp.activate(ignoringOtherApps:true)
        window?.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        // Keep LED & gesture bridge running in background; only stop live preview UI when window closes.
        desk.cameraPreviewOn = false
    }
}

struct DeskStudio: View {
    @ObservedObject var d: DeskSession
    @State var page = 0
    @State private var confirm = false
    let accent = Color(red:0.38,green:0.93,blue:0.87)
    let tabs = ["氛围灯","隔空手势","离席感知","设备"]
    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Label("光轨工作台",systemImage:"waveform.path").font(.title2.bold())
                Spacer()
                Circle().fill(d.online ? accent : (d.live ? Color.orange : Color.secondary)).frame(width:7,height:7)
                Text(d.status).foregroundStyle(.secondary)
                Toggle("灯带",isOn:$d.power).toggleStyle(.switch).controlSize(.small)
                    .onChange(of:d.power) { _,on in if on { d.paused = false } }
            }
            strip
            HStack(spacing:6) {
                ForEach(tabs.indices,id:\.self) { i in
                    Button { page = i } label: {
                        Text(tabs[i]).font(.headline).frame(maxWidth:.infinity).padding(.vertical,9)
                            .foregroundStyle(page == i ? accent : Color.secondary)
                            .background(page == i ? accent.opacity(0.12) : .clear,in:RoundedRectangle(cornerRadius:10))
                    }.buttonStyle(.plain)
                }
            }
            Group {
                switch page {
                case 1: gestures
                case 2: radar
                case 3: device
                default: lamps
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            Spacer(minLength:0)
            HStack {
                Image(systemName:d.live ? "dot.radiowaves.left.and.right" : "shield.lefthalf.filled")
                Text(d.live ? "关闭窗口后灯带与手势继续在后台运行" : "配置保存在本机，连接后生效")
                Spacer()
                Button(d.live ? "断开连接" : "连接设置") {
                    if d.live { d.disconnect() } else { page = 3 }
                }
            }.foregroundStyle(.secondary).font(.callout)
        }
        .padding(.horizontal,30).padding(.top,44).padding(.bottom,20)
        .frame(width:720,height:640)
        .background(Color(red:0.067,green:0.074,blue:0.099))
        .preferredColorScheme(.dark).tint(accent)
    }

    var strip: some View {
        VStack(spacing:0) {
            HStack {
                Text(d.options.mode.rawValue).font(.title3.bold())
                Spacer()
                Text(d.track).lineLimit(1).truncationMode(.tail).foregroundStyle(.secondary)
                Text(d.audio).foregroundStyle(.secondary).fixedSize()
            }
            Canvas { context,size in
                let pitch = size.width/60
                let y = size.height/2
                if !d.online {
                    for i in 0..<60 {
                        let x = pitch*(CGFloat(i)+0.5)
                        context.fill(Path(ellipseIn:CGRect(x:x-2,y:y-2,width:4,height:4)),with:.color(.white.opacity(0.18)))
                    }
                }
                for (i,c) in d.lights.enumerated() {
                    let x = pitch*(CGFloat(i)+0.5)
                    let color = Color(red:min(1,sqrt(c.r)*1.75),green:min(1,sqrt(c.g)*1.75),blue:min(1,sqrt(c.b)*1.75))
                    let p = CGPoint(x:x,y:y)
                    context.fill(Path(ellipseIn:CGRect(x:x-42,y:y-40,width:84,height:80)),
                                 with:.radialGradient(Gradient(colors:[color.opacity(0.32),.clear]),center:p,startRadius:0,endRadius:42))
                    context.fill(Path(roundedRect:CGRect(x:x-3.5,y:y-6,width:7,height:12),cornerRadius:3),
                                 with:.color(color.opacity(0.95)))
                }
            }
            HStack {
                Text("01").monospacedDigit()
                Spacer()
                Text(!d.online ? d.action : d.away ? (d.action.contains("锁屏") ? d.action : "已离开 · 灯带关闭") : (!d.power ? "灯带已关闭" : d.action))
                Spacer()
                Text("60").monospacedDigit()
            }.font(.callout).foregroundStyle(.secondary)
        }.padding(20).frame(height:164)
        .background(LinearGradient(colors:[Color.white.opacity(0.07),Color.black.opacity(0.24)],startPoint:.topLeading,endPoint:.bottomTrailing),in:RoundedRectangle(cornerRadius:20))
        .overlay(RoundedRectangle(cornerRadius:20).stroke(.white.opacity(0.09)))
    }

    var lamps: some View {
        VStack(alignment:.leading,spacing:17) {
            Picker("场景",selection:$d.options.mode) {
                ForEach(LightMode.allCases,id:\.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            HStack {
                Slider(value:$d.options.brightness) { Text("亮度") }
                Text("\(Int(d.options.brightness*100))%").monospacedDigit().frame(width:45)
            }
            HStack {
                Text("色相")
                Slider(value:$d.options.hue).tint(Color(hue:d.options.hue,saturation:0.85,brightness:1))
                Circle().fill(Color(hue:d.options.hue,saturation:0.85,brightness:1)).frame(width:18)
            }.disabled([.tide,.sunset].contains(d.options.mode))
            HStack {
                Toggle("反转灯带方向",isOn:$d.options.reverse)
                Spacer()
                if d.diagnostics.map({ $0 & 8 != 0 }) == true {
                    Label("板端已限亮",systemImage:"sun.min")
                }
            }
            Text("专辑律动跟随封面主色和真实鼓点，频谱从中央向两侧展开。没有音频时保留底光。").foregroundStyle(.secondary)
        }
    }
    var gestures: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(alignment:.top,spacing:14) {
                cameraPreviewBox
                VStack(alignment:.leading,spacing:9) {
                    Toggle("摄像头实时预览",isOn:$d.cameraPreviewOn).disabled(!d.online)
                    Toggle("光轨隔空手势（音量/切歌/暂停继续）",isOn:$d.options.gestures).disabled(!d.online)
                    Toggle("抖音前台联动（翻掌切视频/握拳暂停继续/横移音量）",isOn:$d.options.douyinGestures).disabled(!d.online)
                    HStack(spacing:14) {
                        Toggle("左右镜像",isOn:$d.options.mirror)
                        Toggle("上下翻转",isOn:$d.options.flipVertical)
                    }
                    Picker("滑动控制",selection:$d.options.seek) {
                        Text("系统音量").tag(false)
                        Text("播放进度").tag(true)
                    }.pickerStyle(.segmented)
                    HStack {
                        Text(d.online ? d.handStatus : "未连接").foregroundStyle(accent)
                        Spacer()
                        if d.previewFPS > 0.5 {
                            Text(String(format:"%.1f FPS", d.previewFPS)).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }.font(.callout)
                    if !AXIsProcessTrusted() {
                        Button("授权「辅助功能」（抖音切视频必需）") {
                            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(opts)
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }.buttonStyle(.bordered).controlSize(.small)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            // In-app Flip Calibration + Diagnostics bar
            HStack(spacing:10) {
                switch d.calibration {
                case .idle:
                    Button("校准翻掌（10 次）") { d.startCalibration() }
                        .buttonStyle(.bordered).controlSize(.small).disabled(!d.online)
                    if d.isCustomFanModel {
                        Button("恢复默认") { d.resetFanModel() }
                            .buttonStyle(.borderless).controlSize(.small).foregroundStyle(.secondary)
                    }
                case .collectNext(let n):
                    Label("请翻掌「下一个」 \(n)/5",systemImage:"hand.wave.fill").foregroundStyle(.orange).font(.callout.bold())
                    Button("取消") { d.cancelCalibration() }.buttonStyle(.bordered).controlSize(.small)
                case .collectPrevious(let n):
                    Label("请翻掌「上一个」 \(n)/5",systemImage:"hand.wave.fill").foregroundStyle(accent).font(.callout.bold())
                    Button("取消") { d.cancelCalibration() }.buttonStyle(.bordered).controlSize(.small)
                case .done(let msg):
                    Text(msg).font(.callout).foregroundStyle(accent)
                    Button("重新校准") { d.startCalibration() }.buttonStyle(.bordered).controlSize(.small).disabled(!d.online)
                }
                Spacer()
                Button(d.isRecordingTrace ? "录制中…" : "录制诊断 10s") {
                    if !d.isRecordingTrace { d.startRecordingTrace(seconds: 10) }
                }.buttonStyle(.bordered).controlSize(.small).disabled(!d.online || d.isRecordingTrace)
            }
            HStack(spacing:10) {
                Text(d.telemetryLine).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !d.lastTraceSummary.isEmpty {
                    Text(d.lastTraceSummary).font(.caption).foregroundStyle(accent).lineLimit(1)
                } else if let latest = d.recentEvents.first {
                    Text(latest).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
    }
    var cameraPreviewBox: some View {
        ZStack {
            RoundedRectangle(cornerRadius:14).fill(Color.black.opacity(0.55))
            if let img = d.previewImage {
                Image(nsImage:img)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(x: d.options.mirror ? -1 : 1, y: d.options.flipVertical ? -1 : 1)
                    .overlay {
                        GeometryReader { geo in
                            Canvas { ctx, size in
                                for pt in d.previewLandmarks {
                                    let px = (d.options.mirror ? (1 - pt.x) : pt.x) * size.width
                                    let py = pt.y * size.height
                                    ctx.fill(Path(ellipseIn:CGRect(x:px-3,y:py-3,width:6,height:6)),
                                             with:.color(d.previewFist ? .orange : accent))
                                }
                                if let palm = d.previewPalm {
                                    let px = (d.options.mirror ? (1 - palm.x) : palm.x) * size.width
                                    let py = palm.y * size.height
                                    ctx.stroke(Path(ellipseIn:CGRect(x:px-12,y:py-12,width:24,height:24)),
                                               with:.color(d.previewFist ? .orange : accent),lineWidth:2.5)
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius:14))
            } else {
                VStack(spacing:8) {
                    Image(systemName: d.online ? "video.fill" : "video.slash")
                        .font(.title2).foregroundStyle(.secondary)
                    Text(d.online ? (d.cameraPreviewOn ? "正在接收画面…" : "打开右侧开关查看画面") : "连接设备后可看画面")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width:248,height:186)
        .overlay(RoundedRectangle(cornerRadius:14).stroke(.white.opacity(0.12)))
    }
    var radar: some View {
        VStack(alignment:.leading,spacing:11) {
            // Camera presence detection (works without BLE / unaffected by iPhone MAC rotation)
            HStack {
                Toggle("摄像头离席感知（纯本地，免蓝牙）",isOn:$d.options.cameraPresence).disabled(!d.online)
                Spacer()
                Text(d.presenceStatus).font(.callout).foregroundStyle(d.options.cameraPresence ? accent : .secondary)
                Stepper("\(Int(d.options.presenceDelay))s",value:$d.options.presenceDelay,in:10...120,step:10)
                    .fixedSize()
            }
            Divider().opacity(0.2)
            HStack {
                Label(d.radar.state.rawValue,systemImage:"antenna.radiowaves.left.and.right").foregroundStyle(accent)
                Text(d.radar.meters.map { String(format:"约 %.1f 米", $0) } ?? "—")
                Text(d.radar.filtered.map { String(format:"%.0f dBm",$0) } ?? "—")
                Spacer()
                if let left = d.radar.remaining { Text("\(Int(ceil(left))) 秒后熄灯").foregroundStyle(.orange) }
                Button("校准为 1 米") { if let f = d.radar.filtered { d.options.reference = f } }
                    .disabled(d.radar.filtered == nil)
            }.monospacedDigit()
            HStack {
                TextField("自有设备的 BLE 地址  AA:BB:CC:DD:EE:FF",text:$d.options.beacon)
                    .disabled(d.options.radar)
                if !d.options.beacon.isEmpty && DeskWire.address(d.options.beacon) == nil {
                    Text("请检查地址").foregroundStyle(.orange)
                }
                Toggle("启用雷达",isOn:$d.options.radar).disabled(!d.online || (DeskWire.address(d.options.beacon) == nil && !d.options.radar))
            }
            HStack {
                Text("信号趋势").foregroundStyle(.secondary)
                Canvas { ctx,size in
                    let samples = d.radar.trace
                    func y(_ db:Double) -> Double { min(size.height,max(0,(-db-30)/65*size.height)) }
                    for db in [d.options.reference,d.options.reference-10.5] {
                        var line = Path()
                        line.move(to:.init(x:0,y:y(db)))
                        line.addLine(to:.init(x:size.width,y:y(db)))
                        ctx.stroke(line,with:.color(.white.opacity(0.25)),style:StrokeStyle(lineWidth:1,dash:[4,4]))
                    }
                    var path = Path()
                    for (i,db) in samples.enumerated() {
                        let p = CGPoint(x:Double(45-samples.count+i)/44*size.width,y:y(db))
                        if i==0 { path.move(to:p) } else { path.addLine(to:p) }
                    }
                    ctx.stroke(path,with:.color(accent),lineWidth:2)
                }.frame(height:36)
                if d.radar.trace.isEmpty { Text("暂无采样").foregroundStyle(.secondary) }
            }
            HStack {
                Stepper("离开延时 \(Int(d.options.awayDelay)) 秒",value:$d.options.awayDelay,in:5...60)
                Spacer()
                Text("基准 \(Int(d.options.reference)) dBm")
                Button(d.lockEnabled ? "取消自动锁屏" : "离开时锁屏…") {
                    if d.lockEnabled { d.lockEnabled = false } else { confirm = true }
                }.disabled(!d.lockEnabled && (!d.live || !d.options.radar || d.radar.state != .near))
            }
            Text("1 米内亮灯，持续超过 3 米熄灯。地址轮换或失联时不锁屏。串口发 P 可辅助查地址。").foregroundStyle(.secondary)
        }.alert("本次连接允许离开锁屏？",isPresented:$confirm) {
            Button("取消",role:.cancel) {}
            Button("允许") {
                if d.online && d.options.radar && d.radar.state == .near && AXIsProcessTrusted() { d.lockEnabled = true }
                else { d.action = "辅助功能不可用，未启用锁屏" }
            }
        } message: { Text("蓝牙信号可能受遮挡。锁屏会发送 Control + Command + Q，最近 5 秒有键盘或鼠标移动则跳过，不会自动解锁。") }
    }
    var device: some View {
        VStack(alignment:.leading,spacing:15) {
            Label("ESP32-CAM   /   WS2812B   ·   1 米   ·   60 像素   ·   GPIO 14",systemImage:"cpu").font(.headline)
            Text("MacIsle 原生 USB 直连 ESP32-CAM（已完整集成挥掌，请先退出旧版「挥掌」避免抢占串口）。")
            Text("灯带、实时摄像头画面、光轨手势、抖音刷视频与 BLE 雷达全部合一。")
            Text("USB 直连 460800  ·  60 RGB  ·  Apple Vision 手势  ·  BLE 雷达").monospaced().foregroundStyle(.secondary)
            if let flags = d.diagnostics, let latency = d.latency {
                HStack(spacing:22) {
                    Label("\(latency) ms 往返",systemImage:"timer")
                    Label(flags & 1 == 0 ? "相机不可用" : flags & 2 != 0 ? "视频传输中" : "相机就绪",systemImage:"video")
                    Label(flags & 4 != 0 ? "蓝牙扫描中" : "蓝牙待机",systemImage:"antenna.radiowaves.left.and.right")
                }.foregroundStyle(accent)
            }
            Toggle("启动 MacIsle 时自动连接并后台保活",isOn:$d.options.autoConnect)
            HStack(spacing:12) {
                Button(d.live ? "停止连接" : "连接 ESP32-CAM") {
                    if d.live { d.disconnect() } else { d.connect() }
                }.buttonStyle(.borderedProminent)
                if d.online {
                    Button("查看摄像头画面") {
                        d.cameraPreviewOn = true
                        page = 1
                    }.buttonStyle(.bordered)
                }
            }
        }
    }
}

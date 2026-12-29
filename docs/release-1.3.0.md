## MacIsle 1.3.0

- **Dynamic Island Synced Lyrics**: Minimalist single-line synced lyrics in the compact pill with Apple Music-style Gaussian-blur transitions, album-tinted progress sheen, smooth marquee for long lines, and automatic hiding during long instrumental gaps. Toggle the expanded Music card into a 3-line depth-blurred lyrics view (tap previous/next line to seek). Multi-source matching (LRCLIB + NetEase Cloud Music fallback) with local caching, automatic Simplified Chinese conversion, and a Settings toggle (`Compact & Expanded` / `Expanded Only` / `Off`).
- **Multi-Activity Bubble Swap**: When multiple Live Activities run simultaneously (AI Tasks, Music, Keep Awake), tap the detached secondary bubble to smoothly swap it into the main island pill (iOS Dynamic Island style; urgent AI attention requests keep priority).
- **Light Studio (Optional ESP32-CAM + WS2812B Integration)**: Native USB serial bridge, album-color aurora music sync sharing real-time kick-onset events with the island, Apple Vision air gestures (pinch to adjust volume/seek, fist to pause/resume Music or Douyin, palm flick to switch videos/tracks, plus on-device personal gesture recording & training), and camera/BLE presence detection with optional owner wake and silky welcome/away curtain animations.
- **Sharper Beat Vibration & Lower Overhead**: Tightened kick-onset detection with fast-attack response and significantly reduced idle CPU & memory usage.

Requires macOS 14+. The app is ad-hoc signed and not notarized by Apple. Review the installation instructions before opening.

---

## MacIsle 1.3.0

- **灵动岛同步歌词**：收起态胶囊支持极简单行同步歌词，内置 Apple Music 风格高斯模糊渐变切换、专辑色进度光泽与长句平滑滚动，间奏自动隐去；展开音乐卡片可一键切换三行景深模糊歌词（点击上一句/下一句直接跳转进度）。支持 LRCLIB + 网易云音乐多源匹配、自动转简体中文与本地缓存，可在设置中自由切换「收起与展开 / 仅展开卡片 / 关闭」。
- **多任务双岛一键切换**：同时运行 AI 任务、音乐、防休眠等多项实时活动时，点击右侧分离出的小圆点即可与主岛平滑互换显示（参考 iOS 灵动岛多任务交互，等待确认的 AI 任务仍保持最高优先级）。
- **光轨工作台（可选 ESP32-CAM + WS2812B 硬件联动）**：原生 USB 串口直连，支持专辑代表色极光律动、Apple Vision 隔空手势（捏合调音量/进度、握拳区分抖音与音乐暂停继续、翻掌切视频、本机录制训练校准），以及摄像头/人脸特征与蓝牙雷达综合在座感知、本人唤醒与丝滑欢迎/离席灯效。
- **鼓点震动与性能优化**：收紧低频起音判定与快起响应，大幅降低常驻 CPU 与内存占用。

需要 macOS 14 及以上。安装包采用临时签名，未经 Apple 公证，请先阅读安装说明。

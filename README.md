# PanchoControl

**iOS Ground Control Station & Autonomous Mission Flight Controller** built with **SwiftUI** and **Swift 6** for DJI drones (tuned for the 151 g **DJI Neo 2** + **RC-N3**) over native **MFi External Accessory** transport and the **DUML** protocol — with zero third-party SDK dependencies.

---

## Key Features

- **Direct MFi / DUML Control:** Communicates natively with DJI controllers over iOS `ExternalAccessory` protocols (`logiclink`, `protocol`, `common`, `fly`, `video`) without relying on proprietary SDKs.
- **Autonomous Waypoint & Relative Missions:** Flies GPS waypoint routes (`.kmz` / `.kml` / DJI WPML) as well as **No-GPS relative scripts** (meters/centimeters, altitude steps, turns, waits, camera actions).
- **Scratch-Style Visual Block Editor:** Build autonomous missions visually using interlocking blocks (**Movement**, **Altitude**, **Rotation**, **Camera**, and **AI**), with a live 2D + altitude trajectory simulator, starter templates, and a bidirectional text-script codec.
- **Built-In Mission Generators:** Generate **Mapping Grids** (lawnmower surveys), **Orbits / POI**, and **Cable Cam** A-to-B rails directly in the app.
- **Lossless KMZ / KML / WPML Editor:** Edit waypoints, altitudes, speeds, headings, and actions while preserving the original archive and XML metadata.
- **Smart Route Recorder & Library:** Record live flights with smart GPS + altitude sampling, persist routes locally, and export to standard KML.
- **Flexible Launch & Resume:** Choose entry point (**WP 1**, **Nearest WP**, or **Custom WP**), enable **Safe Climb First**, override altitude/speed/yaw on the fly, trigger **photo capture at every waypoint** (timelapse/ghost mode), configure finish actions (**Hover**, **RTH**, **Land**), and resume paused missions from checkpoints.
- **Live FPV Video & On-Device Vision AI:** Hardware-accelerated **HEVC (H.265) / H.264** decoding with photo capture, video recording to Photos, real-time **Person / Animal detection**, **Object Tracking**, and **AI-triggered autonomous actions** (take photo, record 5s, drop GPS pin + photo, or hover & alert).
- **Blackbox, SRT & Diagnostics:** High-rate flight blackbox recording with an in-app viewer, synchronized `.srt` telemetry subtitles for recorded videos, audible/haptic flight alerts, and categorized log export.

---

## How It Works (Architecture)

PanchoControl decouples real-time flight control from UI rendering so SwiftUI updates never stall stick transmission or failsafe checks:

```text
  RC-N3 (USB / MFi ExternalAccessory)
       │                               ▲
       ▼ (RX: OSD, RC sticks, Video)   │ (TX: 20 Hz Sticks, Gimbal, Discrete Cmds)
┌──────────────────────┐       ┌──────────────────────┐
│  DUML / RCLink Stack │       │  DUML / Stick Codec  │
└──────────┬───────────┘       └──────────▲───────────┘
           │                              │
           ▼                              │
┌─────────────────────────────────────────────────────┐
│           Dedicated 20 Hz Flight Core Loop          │
│  Telemetry Sanity Filter ─▶ Safety Supervisor (FSM) │
│             │                       │               │
│             ▼                       ▼               │
│   Closed-Loop Guidance  ─▶  Slew-Limited Stick Out  │
│        (Pure Pursuit + Body-Frame PID)              │
└──────────┬──────────────────────────────┬───────────┘
           │ (~10 Hz Immutable Snapshots) │ (High-Rate Logs)
           ▼                              ▼
   SwiftUI Flight Map & HUD       Blackbox & SRT Writers
           ▲
           │ (Normalized Bounding Boxes)
   Hardware Video Decoder (HEVC/H.264) ─▶ Apple Vision AI
```

1. **Transport Layer:** Opens native `EASession` input/output streams over MFi, wraps/unwraps RCLink envelopes, maintains link keepalives, and routes telemetry, command responses, and raw video streams.
2. **20 Hz Flight Core:** Runs on a dedicated background loop. Every 50 ms tick sanitizes incoming OSD telemetry, evaluates the tiered safety supervisor, computes guidance stick outputs, writes blackbox samples, and transmits the next virtual stick frame.
3. **UI & Vision Pipeline:** Receives immutable `FlightCoreSnapshot` updates at ~10 Hz (and immediately on state transitions, failsafes, or waypoint arrivals). In parallel, the video decoder feeds decoded frames to the on-device Apple Vision engine for detection/tracking overlays and AI block triggers.

---

## Core Algorithms

### 1. Pure Pursuit & Body-Frame Closed-Loop Guidance
Autonomous waypoint navigation combines **Pure Pursuit** path tracking with a **body-frame closed-loop controller**:
- **Geodesic Projection (NED):** Converts GPS coordinates into local North-East-Down (NED) distances and bearings using geodesic math.
- **Cross-Track & Lookahead Aim Point:** Projects the drone's position onto the active segment (`previous → target`) to compute signed cross-track error and places a speed-adaptive lookahead target (`3 m – 8 m`, scaled by `2 × cruiseSpeed`) along the path so the drone converges smoothly back onto the line instead of oscillating.
- **Body-Frame Rotation:** Rotates NED position error, velocity (`vx`, `vy`, `vz`), and wind-compensation integral into the drone's body frame (**Forward**, **Right**, **Up**) using the current heading (`cos(yaw)` / `sin(yaw)`).
- **Flight Profiles & Smoothing:** Applies profile-specific gains and stick slew-rate limiting tuned for the ultralight 151 g DJI Neo 2 (**Indoor / Smooth**, **Normal**, **Windy Outdoor**), plus arrival radius, altitude/yaw tolerance, and dwell-time confirmation before advancing waypoints.

### 2. Telemetry Sanity Filter
Before telemetry reaches guidance, a kinematic glitch filter protects the loop from multipath GPS jumps and barometric spikes:
- Rejects horizontal teleports exceeding **40 m** in a single frame or implied horizontal speeds above **35 m/s** (when jump > 3.5 m).
- Rejects vertical spikes exceeding **12 m** or implied vertical speeds above **15 m/s** (when jump > 2 m).
- Automatically re-anchors after **5 consecutive rejected frames** (handling genuine GPS re-acquisition) or stream pauses longer than **3 seconds**.

### 3. Tiered Runtime Safety Supervisor & Flight State Machine
Flight execution is governed by an explicit finite state machine (`idle`, `running`, `hovering`, `paused`, `completed`, `emergencyStopped`):
- **Pre-Flight Validation:** Verifies OSD freshness, battery threshold, GPS lock (for GPS missions), geofence bounds, and mission validity prior to launch.
- **Graduated Runtime Failsafes:** Evaluates every tick and issues one of four decisions — `allow`, `pauseHover`, `nativeRTH`, or `emergencyStop` — monitoring:
  - **Physical RC Override:** Immediately yields control when the pilot moves the physical RC sticks.
  - **Link & Telemetry Health:** Aborts in `< 0.1 s` on physical USB/MFi disconnect and triggers failsafe on OSD timeout (`2.5 s`, tuned for brief OSD dips under 20 Hz TX + HEVC video load).
  - **Battery & Geofences:** Enforces configurable low-battery thresholds, maximum relative altitude, and maximum distance from Home.

The approach to the selected entry waypoint and each subsequent horizontal leg can be up to **1 km**. The separate Home geofence defaults to a 1 km radius and can be reduced in **Misiones**.

The launch screen estimates battery demand using the app’s distance heuristic of 1% per 18 m plus the configured reserve (20% by default). GPS missions include the approach, all remaining legs, and a direct return to Home. Relative missions without GPS use commanded horizontal distances. When the estimate exceeds the available charge or 100%, the pilot can cancel or confirm that launch. The app rechecks flight conditions on confirmation, warns when a battery reading is missing, and checks the remaining route during flight. Critical battery responses stay active. The estimate does not model wind, climbs, hover time, or battery health.

### 4. DUML Wire Protocol & 11-Bit Packed Stick Encoding
- **DUML v1 Framing (`0x55`):** Encodes and verifies frames with **CRC-8** header checksums (reflected polynomial `0x8C`, init `0x77`) and **CRC-16** payload checksums (reflected polynomial `0x8408`, init `0x3692`), plus incremental stream parsing and `0x51/0x01` transparent-transmission tunnel wrapping for Flight Controller commands.
- **Virtual Stick Packets (`0x01/0x0a`):** Packs four 11-bit little-endian channels (`roll`, `pitch`, `throttle`, `yaw`) mapped from `[-1.0, +1.0]` into `364..1024..1684` starting at bit 24 of a 28-byte payload, accompanied by a 24-bit rolling counter.
- **Discrete Flight Commands (`0x03/0x2a`) & Gimbal Pitch:** Encodes native Takeoff (`0x01`), Land (`0x02`), FC Return-to-Home (`0x05`), Force Land (`0x1E`), and timed gimbal pitch commands.

### 5. Hardware Video NAL Assembly & Vision AI Pipeline
- **Annex-B NAL Parser:** Incrementally parses incoming byte streams in **HEVC** (`VPS/SPS/PPS/IDR/TRAIL`), **H.264** (`SPS/PPS/IDR/non-IDR`), or **Auto-detect** mode, assembling access units for low-latency hardware decoding.
- **On-Device Vision AI:** Runs Apple `Vision` detection and object tracking on decoded video frames, projecting detections into normalized top-left UI coordinates (`[0..1]`) and feeding match events into the mission engine's `ifDetectAI` triggers.

### 6. Mission Generators & Visual Block Simulator
- **Procedural Routes:** Generates georeferenced **Mapping Grids**, **Orbits**, and **Cable Cam** legs with automatic heading/altitude interpolation.
- **Kinematic Preview Simulator:** Simulates visual block programs step-by-step in 2D + altitude space to render the expected trajectory before takeoff.

---

## Requirements

- **Xcode 16+**
- **iOS 17.0+**
- **Swift 6.0** (`SWIFT_STRICT_CONCURRENCY = complete`)
- An **Apple Developer account** to sign and deploy to a physical iPhone/iPad (required for MFi External Accessory communication)

## Getting Started

1. Clone the repository:
   ```bash
   git clone https://github.com/luisbarrasandoval/PanchoControl.git
   cd PanchoControl
   ```
2. Open `PanchoControl.xcodeproj` in Xcode.
3. Select the **PanchoControl** target → **Signing & Capabilities**, choose your **Team**, and update the **Bundle Identifier** if needed.
4. Build and run on a physical iOS device, or run the unit test suite (`Cmd + U`, covering DUML, guidance, sanity filtering, KMZ parsing/editing, and safety rules).

---

## Safety Disclaimer

This software is provided for **educational and experimental purposes**. Always fly responsibly, maintain visual line of sight (VLOS), keep the physical remote controller ready to take manual override at all times, test new missions in open areas, and comply with all local aviation laws and regulations.

## Author

**Luis Francisco Barra Sandoval**

## License

This project is licensed under the **MIT License** — see the [LICENSE](LICENSE) file for details.

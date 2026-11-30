# Rink Replay Capture (experimental iOS starter)

Native SwiftUI prototype for controlling a DockKit-compatible iPhone gimbal. Developed as a proof of concept for hockey-specific camera capture.

## Current scope

- Listen for DockKit accessory connection/disconnection.
- Toggle Apple system tracking on/off.
- Manually pan and tilt using hold-to-move buttons with stop-on-release.
- Adjust manual motion speed.

**Not yet implemented:** real camera preview, video recording, livestreaming, custom hockey AI tracking, 4K60, automatic uploads. UI explicitly labels these as future work.

## How to build

1. Open Xcode on a Mac (or compatible hosted macOS build machine).
2. Create a new **iOS App** project named `RinkReplayCapture`, selecting **SwiftUI**, **Swift** and an iOS deployment target of 18.0 or later.
3. Replace the generated `RinkReplayCaptureApp.swift` and `ContentView.swift` with the files from `RinkReplayCapture/`; add `DockController.swift` to the app target.
4. Run on a physical iPhone with a DockKit-compatible accessory. A simulator cannot test the motors.
5. If the accessory is detected, disable system tracking, then press and hold a direction. Release to stop.
6. Re-enable system tracking after the test.

An Apple Developer Program membership and a valid signing/distribution method may be needed to distribute builds via TestFlight. Do not purchase a subscription until we decide on build and signing workflow.

## Safety and limitations

Test with the gimbal on a stable surface, clear of people and obstacles. Use low initial motion speed. DockKit APIs and accessory support may differ; **this prototype has not yet been compiled with Xcode or tested against your actual hardware**. Button presses use motor velocity and release should send a zero command; the implementation may need adjustment after hardware validation. The app uses only Apple's public DockKit interfaces, not proprietary Bluetooth or modified FoloCam code.

## Apple sources

- https://developer.apple.com/documentation/dockkit
- https://developer.apple.com/documentation/dockkit/controlling-a-dockkit-accessory-using-your-camera-app

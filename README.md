<img src="docs/icon.png" width="88" alt="">

# Steady Audio

Steady Audio is a local Mac menu bar app for music that gets quieter whenever someone speaks on a call. It routes eligible playback at unity gain on the default stereo output. It leaves FaceTime and microphone input alone.

## Build and run

Use a current Xcode installation with Swift 6 and the macOS 26 SDK or newer. The app targets macOS 15 or later.

```sh
bash qa/checks.sh
bash steady/build.sh
open "steady/build/Steady Audio.app"
```

Start playback and choose **Test for 60 Seconds** from the waveform menu. Allow system audio recording when macOS asks. The helper processes sound in memory and never saves or transmits it. To use the app after login, move it to Applications first, then enable **Launch at Login**.

## Scope

The first version detects FaceTime and a selection of native call apps. It routes active media sources on supported outputs. Applications accessing the microphone are excluded in this version. Brief system alerts may finish before selection. The call detection and mixer behavior were tested in local simulations.

It uses [Core Audio process taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) and a Core Audio playback exemption [described in a proposed FineTune change](https://github.com/ronitsingh10/FineTune/pull/482). The exemption relies on an undocumented system function and can stop working after an OS update.

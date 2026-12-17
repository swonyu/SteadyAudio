<img src="docs/icon.png" width="88" alt="">

# Steady Audio

If your music goes quiet when someone speaks on a call, Steady Audio can keep it at the volume you chose. It lives in the Mac menu bar and uses the current stereo output. You can still adjust volume as usual.

Version 1.1 prepares idle apps and the macOS system sound service before they make a sound. An app can use the microphone and still have its speaker output protected. FaceTime and microphone input stay outside the mix.

## Build and run

Use Xcode with Swift 6 and the macOS 26 SDK or newer. The deployment target is macOS 15. The tests also need Python 3. From the repository root, you can check the playback logic without opening the app or giving it access to system audio.

```sh
bash qa/checks.sh
```

Look for `AudioBridge offline checks passed` and `PASS 55 policy cases`. One [policy check](qa/PolicyCheck.swift#L42-L48) simulates music playing while the alert service is idle. When the alert starts, the list of playing sources changes and the route plan stays the same. [`MediaPolicy.evaluate`](steady/Policy.swift#L105-L128) already included the idle service in the plan.

To build and open the menu bar app, run these commands.

```sh
bash steady/build.sh
open "steady/build/Steady Audio.app"
```

For a permanent install, quit the test copy, move **Steady Audio.app** into Applications and open it there. Choose **Launch at Login** from the waveform menu if you want it to start automatically. The build script signs the app locally. A new build can cause macOS to ask for system audio permission again.

## Try it

1. Choose **Test for 60 Seconds** from the waveform menu. Allow **System Audio Recording Only** when prompted.
2. Play some music or a sound effect. **Ready for playback** means the route is open and waiting. A filled waveform and **Testing audio playback** indicate detected sound during the test.
3. Check **Audio Details** for advancing frames, detected signal and faults. The test checks audio flow without placing a call or simulating a volume drop.
4. During a detected call, use **Pause Protection** and **Resume Protection** to compare. The app returns to ordinary playback when the call and any manual test end.

If you see **Test detected no audio**, check the selected output and system audio permission, then play a continuous track during the next test. **Frames** can advance during silence. Look for **Signal seen** in [Audio Details](steady/main.swift).

If the app detects a call during the test, **End Test** leaves protection running for that call. The [cancellation checks](qa/CheckCancellation.py#L147-L158) cover that case and what happens when you pause while a route is opening.

## What is covered

- FaceTime call detection watches Apple's call audio service. Recognized native call apps can trigger protection when they use input and the selected output together. A browser call alone may not trigger it.
- Music, games, browser playback, system sounds and output from apps using a mic can share the protected route. This can include incoming speech in third-party apps. The app cannot separate music and speech an app has already mixed.
- The device must be a supported physical stereo output with a single output stream and no input streams on that same device. The built-in MacBook speakers were tested. Other devices, protected content and apps that manage their own volume may behave differently.
- An alert can slip through at startup or as a new audio process registers. If a source disappears or changes identity unexpectedly, the app may temporarily return to direct playback while it verifies the new route.

## How it works

[Apple describes speech-driven ducking](https://developer.apple.com/videos/play/wwdc2023/10235/?time=199) in voice processing. Steady Audio uses [Core Audio process taps](https://developer.apple.com/documentation/coreaudio/capturing-system-audio-with-core-audio-taps) restricted to selected processes and the current output stream. A short, near-silent calibration signal checks the path when playback is idle. The build generates it locally.

The app copies playback at unity gain. It uses an undocumented mixer request described in [a proposed FineTune change](https://github.com/ronitsingh10/FineTune/pull/482). While active it requests a factor of 0.999 for other mixer clients, which exempts its own output from ducking on the tested system. It releases the request on stop. A future macOS release could change that behavior.

## Privacy and checks

The sandboxed app processes playback in memory. It has no network entitlement, never writes or transmits audio and never opens the microphone. It reads audio client and device metadata for call detection. To remove it, turn off **Launch at Login**, choose **Quit Steady Audio**, delete the app and revoke its system audio permission under **Privacy & Security**.

The offline checks cover source selection, stereo buffer copying, simulated microphone use, startup, cancellation and process changes. They do not request system audio permission, open the mic or place a call. A real conversation remains a separate listening check.

import AppKit
import ServiceManagement

private enum Copy {
    static let arabic = Locale.preferredLanguages.first?.lowercased().hasPrefix("ar") == true
    static func text(_ english: String, _ arabic: String) -> String { self.arabic ? arabic : english }
    static func number<T: BinaryInteger>(_ n: T) -> String {
        String(n).map { digit in
            guard arabic, let i = digit.wholeNumberValue else { return String(digit) }
            return String(Array("٠١٢٣٤٥٦٧٨٩")[i])
        }.joined()
    }
    static func yes(_ value: Bool) -> String { value ? text("yes", "نعم") : text("no", "لا") }
    static func fault(_ code: Int32) -> String {
        switch code {
        case -2, -9: text("Choose a stereo output such as Mac speakers", "اختر مخرج ستيريو مثل سماعات الماك")
        case -3, -16, -100: text("Audio sources changed", "تغيّرت مصادر الصوت")
        case -4, -10: text("Volume protection unavailable", "تعذر تثبيت مستوى الصوت")
        case -5: text("Allow System Audio Recording Only", "اسمح بتسجيل صوت النظام فقط")
        case -6, -12: text("Couldn’t start audio. Check system audio access.", "تعذّر تشغيل الصوت. تحقق من إذن تسجيل صوت النظام.")
        case -7, -8, -11: text("Couldn’t connect to the audio output", "تعذّر الاتصال بمخرج الصوت")
        case -13, -14: text("Audio stopped. Using normal playback.", "توقف الصوت. عاد التشغيل العادي.")
        case -15: text("Couldn’t release the audio route. Try again.", "تعذّر تحرير مسار الصوت. حاول مرة أخرى.")
        case -17: text("Waiting for sound. Play audio or check access.", "بانتظار الصوت. شغّل مقطعًا أو تحقّق من الإذن.")
        case -18, -19: text("Couldn’t update the audio sources.", "تعذّر تحديث مصادر الصوت.")
        case -20: text("The call, test or output changed.", "تغيّرت المكالمة أو حالة الاختبار أو مخرج الصوت.")
        case -21: text("Couldn’t verify playback. Using normal audio.", "تعذّر التحقّق من الصوت. عاد التشغيل العادي.")
        default: text("Protection unavailable", "تعذّر تثبيت مستوى الصوت")
        }
    }
    static func status(_ state: AudioState) -> String {
        switch state.mode {
        case .paused: return text("Protection paused", "تثبيت الصوت متوقف مؤقتًا")
        case .sleeping: return text("Waiting for wake", "بانتظار تنبيه الماك")
        case .waiting: return text("Waiting for a call", "بانتظار مكالمة")
        case .noMedia: return text("Waiting for an audio source", "بانتظار مصدر صوت")
        case .pending: return text("Checking audio sources…", "جارٍ فحص مصادر الصوت…")
        case .failure: return fault(state.code)
        case .active:
            if !state.held || state.frames == 0 {
                return text("Preparing playback…", "جارٍ تجهيز الصوت…")
            }
            if !state.heard || state.playing == 0 {
                return text("Ready for playback", "جاهز لتثبيت الصوت")
            }
            return state.call ? text("Playback protection active", "تثبيت الصوت مفعّل")
                              : text("Testing audio playback", "جارٍ اختبار تشغيل الصوت")
        }
    }
    static func lastTest(_ test: TrialResult) -> String {
        let label: String
        if test.interrupted { label = text("Test stopped", "أُوقف الاختبار") }
        else if test.error != 0 { label = text("Test error", "خطأ في الاختبار") + " \u{2066}\(test.error)\u{2069}" }
        else if test.faults > 0 { label = text("Test had audio errors", "حدثت أخطاء صوتية أثناء الاختبار") }
        else if test.heard && test.held && test.frames > 0 { label = text("Test detected audio", "رُصد صوت أثناء الاختبار") }
        else { label = text("Test detected no audio", "لم يُرصد صوت أثناء الاختبار") }
        return label + text(" · \(number(test.frames)) frames", " · عدد الإطارات \(number(test.frames))")
    }
}

@MainActor
private final class MenuApp: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let playback = Playback()
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let status = NSMenuItem()
    private let info = NSMenuItem()
    private let countdown = NSMenuItem()
    private let previous = NSMenuItem()
    private let pause = NSMenuItem()
    private let test = NSMenuItem()
    private let retry = NSMenuItem()
    private let privacy = NSMenuItem()
    private let login = NSMenuItem()
    private let loginHelp = NSMenuItem()
    private let detail = NSMenu()
    private let counts = NSMenuItem()
    private let frames = NSMenuItem()
    private let health = NSMenuItem()
    private let engine = NSMenuItem()
    private let trial = NSMenuItem()
    private var state = AudioState()
    private var monitor: Task<Void, Never>?
    private var terminating = false
    private var currentIcon = ""
    private var loginFailed = false

    private func add(_ row: NSMenuItem, _ title: String = "", to parent: NSMenu? = nil,
                     action: Selector? = nil, symbol: String? = nil) {
        row.title = title
        row.target = self
        row.action = action
        row.isEnabled = action != nil
        if let symbol { row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
        (parent ?? menu).addItem(row)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let t = Copy.text
        menu.autoenablesItems = false
        detail.autoenablesItems = false
        menu.delegate = self
        menu.minimumWidth = 290
        menu.addItem(.sectionHeader(title: "Steady Audio"))
        add(status)
        add(info)
        add(countdown)
        add(previous)
        menu.addItem(.separator())
        add(pause, action: #selector(togglePause))
        add(test, action: #selector(toggleTest))
        add(retry, t("Try Again", "إعادة المحاولة"), action: #selector(tryAgain), symbol: "arrow.clockwise")
        add(privacy, t("Allow System Audio Only in Settings…", "السماح بصوت النظام فقط في الإعدادات…"), action: #selector(openPrivacy), symbol: "lock")
        let more = NSMenuItem()
        add(more, t("Audio Details", "تفاصيل الصوت"), symbol: "waveform")
        more.submenu = detail
        more.isEnabled = true
        add(counts, to: detail)
        add(frames, to: detail)
        add(health, to: detail)
        add(engine, to: detail)
        add(trial, to: detail)
        detail.addItem(.separator())
        add(NSMenuItem(), t("Audio stays on this Mac and isn’t saved.", "يبقى الصوت على هذا الماك من دون حفظه."), to: detail)
        add(NSMenuItem(), t("FaceTime and microphone input are excluded.", "لا يشمل التطبيق صوت فيس تايم أو مدخل الميكروفون."), to: detail)
        add(NSMenuItem(), t("Playback includes alerts and apps using the mic.", "يشمل التشغيل التنبيهات وصوت التطبيقات التي تستخدم الميكروفون."), to: detail)
        menu.addItem(.separator())
        add(login, t("Launch at Login", "فتح عند تسجيل الدخول"), action: #selector(toggleLogin))
        add(loginHelp, action: #selector(openLogin), symbol: "gearshape")
        let quit = NSMenuItem()
        add(quit, t("Quit Steady Audio", "إنهاء Steady Audio"), action: #selector(quitApp))
        quit.keyEquivalent = "q"
        item.menu = menu
        item.button?.setAccessibilityLabel("Steady Audio")
        render(state)
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        let requestTest = CommandLine.arguments.dropFirst().contains("test")
        let worker = playback
        monitor = Task.detached(priority: .userInitiated) { [weak self] in
            if requestTest { await worker.perform(.test) }
            var previous: AudioState?
            while !Task.isCancelled, let update = await worker.tick() {
                if update != previous {
                    previous = update
                    Task { @MainActor [weak self] in self?.render(update) }
                }
                let delay: Int = (!update.call && update.testSeconds == 0) ? 500 : 250
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { break }
            }
        }
    }

    private func render(_ next: AudioState) {
        guard !terminating else { return }
        let needsPauseIcon = pause.image == nil || state.paused != next.paused
        let needsTestIcon = test.image == nil || (state.testSeconds > 0) != (next.testSeconds > 0)
        state = next
        let t = Copy.text
        let sources = Copy.number(next.sources)
        let available = Copy.number(next.eligible)
        let playing = Copy.number(next.playing)
        let testing = next.testSeconds > 0
        let icon: String
        switch next.mode {
        case .active: icon = next.held && next.heard && next.playing > 0 ? "waveform.circle.fill" : "waveform.circle"
        case .failure: icon = next.code == -17 ? "waveform" : "exclamationmark.triangle"
        case .paused, .sleeping: icon = "pause.circle"
        default: icon = "waveform"
        }
        if icon != currentIcon {
            item.button?.image = NSImage(systemSymbolName: icon, accessibilityDescription: "Steady Audio")
            currentIcon = icon
        }
        status.title = Copy.status(next)
        info.title = next.sources > 0
            ? t("Sources ready \(sources) · Playing \(playing)", "المصادر الجاهزة \(sources) · قيد التشغيل \(playing)")
            : t("Eligible sources \(available) · Playing \(playing)", "المصادر المتاحة \(available) · قيد التشغيل \(playing)")
        info.isHidden = !next.call && !testing
        let seconds = Copy.number(next.testSeconds)
        let retryTime = Copy.number(next.retrySeconds)
        countdown.title = testing ? t("Test · \(seconds)s remaining", "الاختبار · المتبقي \(seconds) ث")
                                   : t("Trying again in \(retryTime)s", "المحاولة التالية بعد \(retryTime) ث")
        countdown.isHidden = !testing && next.retrySeconds == 0
        previous.title = next.lastTest.map(Copy.lastTest) ?? ""
        previous.isHidden = testing || next.lastTest == nil
        pause.title = next.paused ? t("Resume Protection", "استئناف تثبيت الصوت") : t("Pause Protection", "إيقاف تثبيت الصوت مؤقتًا")
        if needsPauseIcon {
            pause.image = NSImage(systemSymbolName: next.paused ? "play" : "pause", accessibilityDescription: nil)
        }
        test.title = testing ? t("End Test", "إنهاء الاختبار") : t("Test for 60 Seconds", "اختبار لمدة ٦٠ ثانية")
        if needsTestIcon {
            test.image = NSImage(systemSymbolName: testing ? "stop" : "timer", accessibilityDescription: nil)
        }
        test.isEnabled = testing || (!next.paused && next.mode != .sleeping && next.sources == 0 && next.code != -15)
        retry.isHidden = next.mode != .failure || next.code == -4
        privacy.isHidden = ![-5, -6, -12, -17].contains(next.code)
        let call = Copy.yes(next.call), held = Copy.yes(next.held), signal = Copy.yes(next.heard)
        let n = Copy.number(next.frames), d = Copy.number(next.delta), f = Copy.number(next.faults)
        counts.title = info.isHidden
            ? t("Sources ready \(sources)", "المصادر الجاهزة \(sources)")
            : t("Call \(call) · Sources ready \(sources)", "مكالمة \(call) · المصادر الجاهزة \(sources)")
        frames.title = t("Frames \(n) · Change +\(d)", "الإطارات \(n) · الزيادة \(d)")
        health.title = t("Guard \(held) · Signal seen \(signal)", "الحماية \(held) · رُصد صوت \(signal)")
        engine.title = t("Faults \(f) · Status \(next.code)", "الأخطاء \(f) · الحالة \u{2066}\(next.code)\u{2069}")
        if let last = next.lastTest {
            let lf = Copy.number(last.faults)
            trial.title = t("Last test · Faults \(lf) · Signal \(Copy.yes(last.heard)) · Guard \(Copy.yes(last.held))",
                            "آخر اختبار · الأخطاء \(lf) · الإشارة \(Copy.yes(last.heard)) · الحماية \(Copy.yes(last.held))")
        }
        trial.isHidden = next.lastTest == nil
        let lines = [status, info, countdown, previous, counts, frames, health, engine, trial]
            .filter { !$0.isHidden }.map(\.title)
        let help = (["Steady Audio"] + lines).joined(separator: "\n")
        if item.button?.toolTip != help {
            item.button?.toolTip = help
            item.button?.setAccessibilityHelp(help)
            item.button?.setAccessibilityValue(lines.joined(separator: " · "))
        }
    }

    func menuWillOpen(_ menu: NSMenu) { updateLogin() }
    private func updateLogin() {
        let t = Copy.text
        let setting = SMAppService.mainApp.status
        login.state = setting == .enabled ? .on : setting == .requiresApproval ? .mixed : .off
        loginHelp.title = loginFailed ? t("Couldn’t change login items. Open Settings…", "تعذّر تغيير عناصر الدخول. افتح الإعدادات…")
                                      : t("Allow in Login Items…", "السماح في عناصر الدخول…")
        loginHelp.isHidden = !loginFailed && setting != .requiresApproval && setting != .notFound
    }
    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if [.enabled, .requiresApproval].contains(service.status) { try service.unregister() }
            else { try service.register() }
            loginFailed = false
        } catch { loginFailed = true }
        updateLogin()
    }
    @objc private func openLogin() { SMAppService.openSystemSettingsLoginItems() }
    @objc private func openPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    private func send(_ command: PlaybackCommand) {
        let request = PlaybackRequest(command)
        Task { [playback] in await playback.perform(request) }
    }
    @objc private func togglePause() { send(state.paused ? .resume : .pause) }
    @objc private func toggleTest() { send(state.testSeconds == 0 ? .test : .endTest) }
    @objc private func tryAgain() { send(.retry) }
    @objc private func willSleep() { send(.sleep) }
    @objc private func didWake() { send(.wake) }
    @objc private func quitApp() { NSApp.terminate(nil) }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminating { return .terminateLater }
        terminating = true
        let shutdown = PlaybackRequest(.shutdown)
        monitor?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        Task { [playback] in
            await playback.perform(shutdown)
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
private let delegate = MenuApp()
application.delegate = delegate
application.run()

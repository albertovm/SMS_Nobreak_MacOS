import AppKit
import Foundation
import UserNotifications
import WebKit
import SwiftUI

final class SMSNobreakApp: NSObject, NSApplicationDelegate, ObservableObject, NSWindowDelegate {
    private let dashboardURL = Bundle.main.url(forResource: "mac-dashboard", withExtension: "html")
    private let policyURL = URL(string: "http://127.0.0.1:18080/api/state")!
    private let iso8601 = ISO8601DateFormatter()
    private let sshDiagnosticURL = URL(fileURLWithPath: "/tmp/SMSNobreak-ssh.log")

    @Published private(set) var menuState = "Monitoramento parado"
    private var statusItem: NSStatusItem?
    private var menuStateItem: NSMenuItem?
    private var detailsMenuItem: NSMenuItem?
    private var dashboardWindow: NSWindow?
    private var webView: WKWebView?
    private var tunnel: Process?
    private var usingExistingTunnel = false
    private var connecting = false
    private var pendingActions: [() -> Void] = []
    private var expectedExits = Set<Int32>()
    private var monitorTimer: Timer?
    private var dashboardReadoutTimer: Timer?
    private var policyPollInFlight = false
    private var lastConnectionAttempt: Date?
    private var failedPolls = 0
    private var communicationLost = false
    private var authenticatedThisSession = false
    private var shuttingDown = false
    private let retryInterval: TimeInterval = 600
    private var shutdownDeadline: Date?
    private var timerPolicy: (threshold: Double, delay: TimeInterval)?
    private var previousUPSState: String?
    private var latestReadout = "Aguardando leitura do SMS"
    private var latestUPSDetails = "Aguardando conexão com o NAS…"
    private var localNotice: String?
    private var warnedOneMinute = false
    private var warnedTenSeconds = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let existingInstance = NSRunningApplication.runningApplications(
            withBundleIdentifier: Bundle.main.bundleIdentifier ?? ""
        ).first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            existingInstance.activate(options: [.activateIgnoringOtherApps])
            NSApp.terminate(nil)
            return
        }
#if MACOS_BELOW_13
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.async { [weak self] in
            self?.installStatusMenu()
        }
#else
        NSApp.setActivationPolicy(.accessory)
#endif
        iso8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        UNUserNotificationCenter.current().delegate = self
        rebuildMenu()
        let openDetails = ProcessInfo.processInfo.arguments.contains("--open-dashboard")
#if MACOS_BELOW_13
        let showDetailsAtLaunch = true
#else
        let showDetailsAtLaunch = openDetails
#endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.startMonitoring()
            if showDetailsAtLaunch { self.openDashboard() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openDashboard() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) { stopAll() }

    private var tunnelIsRunning: Bool { tunnel?.isRunning == true }
    private var tunnelIsConnected: Bool { tunnelIsRunning || usingExistingTunnel }
    private var monitorIsRunning: Bool { monitorTimer != nil }
    var dashboardIsVisible: Bool { dashboardWindow?.isVisible == true }
    private let devicesURL = URL(string: "http://127.0.0.1:18080/api/devices")!
    private var availableDevices: [[String: String]] = []
    private var referenceKey: String {
        UserDefaults.standard.string(forKey: "upsReferenceKey") ?? ""
    }

    private func deviceKey(_ device: [String: Any]) -> String {
        let profile = device["profile"] as? String ?? ""
        let serial = device["serial"] as? String ?? ""
        let identity = serial.isEmpty
            ? "port:" + (device["port"] as? String ?? "") + ":" + (device["vendor"] as? String ?? "") + ":" + (device["product_id"] as? String ?? "")
            : "serial:" + serial
        return profile + "|" + identity
    }

    private func selectReference(_ key: String) {
        guard key.isEmpty || availableDevices.contains(where: { $0["key"] == key }) else { return }
        UserDefaults.standard.set(key, forKey: "upsReferenceKey")
        previousUPSState = nil
        cancelCountdown(reason: "Referência alterada; contagem cancelada.")
        latestUPSDetails = "Aguardando leitura do nobreak selecionado."
        updateDashboardControls()
        if monitorIsRunning { pollNAS() }
    }

    private var shutdownThreshold: Double {
        UserDefaults.standard.object(forKey: "shutdownThreshold") == nil
            ? 80 : UserDefaults.standard.double(forKey: "shutdownThreshold")
    }
    private var shutdownDelayMinutes: Double {
        UserDefaults.standard.object(forKey: "shutdownDelayMinutes") == nil
            ? 5 : UserDefaults.standard.double(forKey: "shutdownDelayMinutes")
    }

    private func rebuildMenu() {
        let state = connecting ? "Conectando ao NAS…" :
                    (monitorIsRunning ? "Monitoramento ativo" :
                     (tunnelIsConnected ? "Conectado ao NAS" : "Monitoramento parado"))
        menuState = state
#if MACOS_BELOW_13
        menuStateItem?.title = state
        detailsMenuItem?.title = dashboardIsVisible ? "Fechar Detalhes" : "Abrir Detalhes"
#endif
        updateDashboardControls()
    }

    private func installStatusMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.isVisible = true
        item.length = NSStatusItem.squareLength
        if let button = item.button {
            let icon = menuBarPlug
            icon.isTemplate = true
            button.image = icon
            button.imagePosition = .imageOnly
            button.title = ""
            button.toolTip = "SMS Nobreak"
            button.setAccessibilityLabel("SMS Nobreak")
        }
        let menu = NSMenu()
        let state = NSMenuItem(title: menuState, action: nil, keyEquivalent: "")
        state.isEnabled = false
        let details = NSMenuItem(title: "Abrir Detalhes", action: #selector(toggleDashboardAction(_:)), keyEquivalent: "")
        details.target = self
        let quit = NSMenuItem(title: "Sair do app", action: #selector(quitFromMenu), keyEquivalent: "")
        quit.target = self
        menu.addItem(state)
        menu.addItem(.separator())
        menu.addItem(details)
        menu.addItem(.separator())
        let reset = NSMenuItem(title: "Redefinir senha SSH…", action: #selector(resetSSHPassword), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        menu.addItem(quit)
        item.menu = menu
        statusItem = item
        menuStateItem = state
        detailsMenuItem = details
        rebuildMenu()
    }

    private var menuBarPlug: NSImage {
        if let url = Bundle.main.url(forResource: "SMSNobreak-menubar", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            return image
        }
        let fallback = NSImage(systemSymbolName: "powerplug.fill",
                               accessibilityDescription: "SMS Nobreak") ?? NSImage()
        fallback.isTemplate = true
        return fallback
    }

    @objc private func openDashboard() {
        showDashboardWindow()
        startMonitoring()
    }

    func toggleDashboardFromMenu() {
        if let window = dashboardWindow, window.isVisible {
            window.orderOut(nil)
            rebuildMenu()
        }
        else { openDashboard() }
    }
    @objc private func toggleDashboardAction(_ sender: NSMenuItem) { toggleDashboardFromMenu() }
    @objc func quitFromMenu() { quitApp() }

    private func showDashboardWindow() {
        if let window = dashboardWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            rebuildMenu()
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "SMS Nobreak"
        window.delegate = self
        window.minSize = NSSize(width: 860, height: 600)
        window.titlebarAppearsTransparent = false
        window.titleVisibility = .visible
        window.center()

        // Keep the standard macOS close, minimize, and zoom controls visible.
        for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            window.standardWindowButton(kind)?.isHidden = false
        }
        window.standardWindowButton(.documentIconButton)?.isHidden = true
        window.standardWindowButton(.documentVersionsButton)?.isHidden = true

        let webConfiguration = WKWebViewConfiguration()
        webConfiguration.userContentController.add(self, name: "smsApp")
        let web = WKWebView(frame: .zero, configuration: webConfiguration)
        web.navigationDelegate = self

        web.translatesAutoresizingMaskIntoConstraints = false
        let root = NSView()
        root.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: root.topAnchor),
            web.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            web.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        window.contentView = root
        dashboardWindow = window
        webView = web
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        guard let dashboardURL else {
            showMessage("O app não contém a página local mac-dashboard.html.")
            return
        }
        web.loadFileURL(dashboardURL, allowingReadAccessTo: dashboardURL.deletingLastPathComponent())
        dashboardReadoutTimer?.invalidate()
        dashboardReadoutTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.tunnelIsConnected else { return }
            self.pollNAS()
        }
        rebuildMenu()
    }

    @objc private func startMonitoring() {
        shuttingDown = false
        beginMonitoring()
        attemptReconnectIfDue()
    }

    private func beginMonitoring() {
        guard monitorTimer == nil else {
            pollNAS()
            return
        }
        latestReadout = "Monitoramento ativo · aguardando leitura do SMS"
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.attemptReconnectIfDue()
            self.pollNAS()
        }
        pollNAS()
        rebuildMenu()
    }

    private func attemptReconnectIfDue() {
        guard monitorIsRunning, !shuttingDown, !connecting, !tunnelIsConnected else { return }
        if let lastConnectionAttempt, Date().timeIntervalSince(lastConnectionAttempt) < retryInterval { return }
        lastConnectionAttempt = Date()
        recordSSHEvent("Attempting NAS connection")
        ensureTunnel {}
    }

    private func markCommunicationLost(_ reason: String) {
        guard !shuttingDown, monitorIsRunning else { return }
        if !communicationLost {
            communicationLost = true
            notify(reason + " Nova tentativa automática a cada 10 minutos.")
            recordSSHEvent("Communication lost; retry every 10 minutes")
        }
        cancelCountdown(reason: shutdownDeadline == nil ? nil : "Comunicação perdida; contagem cancelada.")
        latestReadout = "Sem comunicação · nova tentativa automática a cada 10 min"
        latestUPSDetails = reason
        updateDashboardControls()
        rebuildMenu()
    }

    private func discardTunnel() {
        usingExistingTunnel = false
        if let process = tunnel, process.isRunning {
            expectedExits.insert(process.processIdentifier)
            process.terminate()
        }
        tunnel = nil
    }

    @objc private func stopMonitoring() {
        monitorTimer?.invalidate()
        monitorTimer = nil
        lastConnectionAttempt = nil
        failedPolls = 0
        policyPollInFlight = false
        if shutdownDeadline != nil {
            notify("Contagem de desligamento do Mac cancelada porque o monitor foi parado.")
        }
        shutdownDeadline = nil
        timerPolicy = nil
        warnedOneMinute = false
        warnedTenSeconds = false
        latestReadout = "Monitoramento parado"
        updateDashboardControls()
        rebuildMenu()
    }

    private func saveLocalSettings(threshold: Double, delay: Double) {
        guard (1...100).contains(threshold), (1...120).contains(delay) else {
            localNotice = "Informe bateria de 1 a 100% e atraso de 1 a 120 minutos."
            updateDashboardControls()
            return
        }
        UserDefaults.standard.set(threshold, forKey: "shutdownThreshold")
        UserDefaults.standard.set(delay, forKey: "shutdownDelayMinutes")
        localNotice = "Configuração local salva."
        updateDashboardControls()
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.localNotice == "Configuração local salva." else { return }
            self.localNotice = nil
            self.updateDashboardControls()
        }
        if monitorIsRunning { pollNAS() }
    }

    @objc func resetSSHPassword() {
        let alert = NSAlert()
        alert.messageText = "Redefinir senha SSH?"
        alert.informativeText = "A senha será removida das Chaves do macOS e solicitada na próxima conexão."
        alert.addButton(withTitle: "Redefinir")
        alert.addButton(withTitle: "Cancelar")
        guard alert.runModal() == .alertFirstButtonReturn,
              let helper = Bundle.main.url(forResource: "sms-keychain", withExtension: nil) else { return }
        let process = Process()
        process.executableURL = helper
        process.arguments = ["delete"]
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                showMessage("Não foi possível remover a senha das Chaves do macOS.")
                return
            }
        } catch {
            showMessage("Não foi possível remover a senha: \(error.localizedDescription)")
            return
        }
        discardTunnel()
        authenticatedThisSession = false
        lastConnectionAttempt = nil
        communicationLost = false
        if !monitorIsRunning { beginMonitoring() }
        attemptReconnectIfDue()
    }

    @objc private func quitApp() {
        if monitorIsRunning || tunnelIsRunning {
            let alert = NSAlert()
            alert.messageText = "Sair do SMS Nobreak?"
            alert.informativeText = "Sair encerra o monitor local e a conexão SSH com o NAS."
            alert.addButton(withTitle: "Sair")
            alert.addButton(withTitle: "Cancelar")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        stopAll()
        NSApp.terminate(nil)
    }

    private func ensureTunnel(_ action: @escaping () -> Void) {
        if tunnelIsConnected {
            action()
            return
        }
        pendingActions.append(action)
        guard !connecting else { return }
        connecting = true
        rebuildMenu()

        // A previous app instance may have left an SSH child alive. Reuse a
        // listener only when it answers this app's expected NAS API shape.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let existingForwardWorks = self.localNASAPIResponds()
            DispatchQueue.main.async {
                guard self.connecting else { return }
                if existingForwardWorks {
                    self.usingExistingTunnel = true
                    self.recordSSHEvent("Reusing verified existing NAS tunnel on 127.0.0.1:18080")
                    self.finishConnection(success: true, message: nil)
                } else {
                    self.startTunnelProcess()
                }
            }
        }
    }

    private func startTunnelProcess() {
        guard let askpass = Bundle.main.url(forResource: "askpass", withExtension: "sh") else {
            finishConnection(success: false, message: "O app não encontrou o auxiliar de autenticação SSH.")
            return
        }
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = [
            "-N", "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3",
            "-o", "NumberOfPasswordPrompts=1",
            "-L", "18080:127.0.0.1:18080",
            "root@iomega-nas.local"
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["SMS_ALLOW_PASSWORD_PROMPT"] = authenticatedThisSession ? "0" : "1"
        environment["SSH_ASKPASS"] = askpass.path
        environment["SSH_ASKPASS_REQUIRE"] = "force"
        environment["DISPLAY"] = environment["DISPLAY"] ?? "sms-nobreak"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        process.terminationHandler = { [weak self] ended in
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            let errorText = String(data: errorData, encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                if self.tunnel === ended { self.tunnel = nil }
                self.recordSSHExit(ended, diagnostics: errorText)
                if self.expectedExits.remove(ended.processIdentifier) != nil {
                    self.rebuildMenu()
                    return
                }
                if self.connecting {
                    self.finishConnection(success: false,
                        message: self.sshExitMessage(ended, diagnostics: errorText))
                } else if self.monitorIsRunning {
                    self.markCommunicationLost("A conexão SSH com o NAS foi encerrada.")
                }
                self.rebuildMenu()
            }
        }
        do {
            try process.run()
            tunnel = process
            // Authentication uses a native password prompt. Give the user up
            // to two minutes to complete it before declaring the NAS offline.
            pollTunnel(process, attemptsLeft: 120)
        } catch {
            finishConnection(success: false, message: "Falha ao iniciar o SSH: \(error.localizedDescription)")
        }
    }

    private func pollTunnel(_ process: Process, attemptsLeft: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let ready = self?.localNASAPIResponds() ?? false
            DispatchQueue.main.async {
                guard let self else { return }
                guard process.isRunning else {
                    self.finishConnection(success: false, message: "A conexão SSH ao NAS não foi estabelecida.")
                    return
                }
                if ready {
                    self.recordSSHEvent("HTTP tunnel ready pid=\(process.processIdentifier)")
                    self.finishConnection(success: true, message: nil)
                } else if attemptsLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.pollTunnel(process, attemptsLeft: attemptsLeft - 1)
                    }
                } else {
                    self.finishConnection(success: false, message: "O NAS não respondeu pela conexão SSH.")
                    if let tunnel = self.tunnel, tunnel.isRunning {
                        self.expectedExits.insert(tunnel.processIdentifier)
                    }
                    self.tunnel?.terminate()
                }
            }
        }
    }

    private func localNASAPIResponds() -> Bool {
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        probe.arguments = ["--silent", "--fail", "--max-time", "1", policyURL.absoluteString]
        let output = Pipe()
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = output
        probe.standardError = FileHandle.nullDevice
        do {
            try probe.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            guard probe.terminationStatus == 0,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let status = root["status"] as? [String: Any],
                  status["communication"] is String,
                  status["timestamp"] is String else { return false }
            return true
        } catch { return false }
    }

    private func recordSSHExit(_ process: Process, diagnostics: String) {
        let reason = process.terminationReason == .exit ? "exit" : "signal"
        let detail = diagnostics.isEmpty ? "(sem saída do SSH)" : diagnostics
        let record = "\(ISO8601DateFormatter().string(from: Date())) pid=\(process.processIdentifier) \(reason)=\(process.terminationStatus)\n\(detail)\n"
        guard let data = record.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: sshDiagnosticURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: sshDiagnosticURL, options: .atomic)
        }
    }

    private func recordSSHEvent(_ text: String) {
        let record = "\(ISO8601DateFormatter().string(from: Date())) \(text)\n"
        guard let data = record.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: sshDiagnosticURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: sshDiagnosticURL, options: .atomic)
        }
    }

    private func sshExitMessage(_ process: Process, diagnostics: String) -> String {
        let reason = process.terminationReason == .exit ? "código" : "sinal"
        let details = diagnostics
            .split(whereSeparator: \.isNewline)
            .suffix(6)
            .joined(separator: "\n")
        let detailText = details.isEmpty ? "Sem detalhes fornecidos pelo SSH." : String(details)
        return "A conexão SSH com o NAS foi encerrada (\(reason) \(process.terminationStatus)).\n\(detailText)\n\nDiagnóstico salvo em /tmp/SMSNobreak-ssh.log."
    }

    private func finishConnection(success: Bool, message: String?) {
        guard connecting else { return }
        connecting = false
        let actions = pendingActions
        pendingActions.removeAll()
        if !success {
            latestUPSDetails = "Sem leitura do NAS. Verifique a conexão SSH e tente abrir os detalhes novamente."
            if monitorIsRunning { latestReadout = "Monitoramento ativo · sem comunicação com o NAS" }
        }
        rebuildMenu()
        if success {
            authenticatedThisSession = true
            actions.forEach { $0() }
        }
        else if let message {
            if monitorIsRunning {
                markCommunicationLost(message)
            } else { showMessage(message) }
        }
    }

    private func fetchJSON(_ url: URL, completion: @escaping ([String: Any]?) -> Void) {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 4
        URLSession.shared.dataTask(with: request) { data, response, error in
            let http = response as? HTTPURLResponse
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            DispatchQueue.main.async {
                completion(error == nil && http?.statusCode == 200 ? json : nil)
            }
        }.resume()
    }

    private func pollNAS() {
        guard tunnelIsConnected, !policyPollInFlight else { return }
        policyPollInFlight = true
        fetchJSON(devicesURL) { [weak self] root in
            guard let self else { return }
            guard let devices = root?["devices"] as? [[String: Any]] else {
                self.policyPollInFlight = false
                self.handlePollFailure()
                return
            }
            let supported = devices.filter { ($0["supported"] as? NSNumber)?.boolValue == true }
            self.availableDevices = supported.compactMap { device in
                guard let name = device["name"] as? String, let id = device["id"] as? String else { return nil }
                return ["key": self.deviceKey(device), "name": name, "id": id]
            }
            let key = self.referenceKey
            guard let device = self.availableDevices.first(where: { $0["key"] == key }),
                  let id = device["id"] else {
                self.policyPollInFlight = false
                self.cancelCountdown(reason: "Nobreak de referência indisponível; contagem cancelada.")
                self.latestUPSDetails = key.isEmpty ? "Selecione o nobreak de referência." : "Nobreak de referência indisponível."
                self.latestReadout = self.latestUPSDetails
                self.updateDashboardControls()
                return
            }
            var url = URLComponents(string: "http://127.0.0.1:18080/api/device-state")!
            url.queryItems = [URLQueryItem(name: "device", value: id)]
            guard let stateURL = url.url else { self.policyPollInFlight = false; return }
            self.fetchJSON(stateURL) { [weak self] root in
                guard let self else { return }
                self.policyPollInFlight = false
                guard self.referenceKey == key else { return }
                guard let record = root?["status"] as? [String: Any] else {
                    self.handlePollFailure()
                    return
                }
                self.failedPolls = 0
                let timestamp = record["timestamp"] as? String ?? ""
                let age = self.iso8601.date(from: timestamp).map { Date().timeIntervalSince($0) }
                let maxAge: Double = id == "apc" ? 75 : 12
                let fresh = age.map { $0 >= -5 && $0 <= maxAge } ?? false
                let healthy = fresh && record["communication"] as? String == "ok"
                    && record["measurements"] is [String: Any]
                if !healthy {
                    self.markCommunicationLost("A leitura do nobreak de referência está indisponível.")
                } else if self.communicationLost {
                    self.communicationLost = false
                    self.notify("Comunicação com o nobreak de referência restabelecida.")
                }
                self.updateReadings(record: record, isFresh: healthy)
                if self.monitorIsRunning { self.apply(record: record, maxAge: maxAge) }
                else { self.updateDashboardControls() }
            }
        }
    }

    private func handlePollFailure() {
        latestUPSDetails = "Sem comunicação com o NAS."
        cancelCountdown(reason: "Comunicação perdida; contagem cancelada.")
        if monitorIsRunning {
            latestReadout = "Monitoramento ativo · sem comunicação com o NAS"
            failedPolls += 1
            if failedPolls >= 2 {
                markCommunicationLost("O NAS não respondeu ao monitor.")
                discardTunnel()
            }
        }
        updateDashboardControls()
    }

    private func updateReadings(record: [String: Any], isFresh: Bool) {
        let measurements = record["measurements"] as? [String: Any] ?? [:]
        let online = !((measurements["on_battery"] as? NSNumber)?.boolValue ?? false)
        let charge = (measurements["battery_charge"] as? NSNumber)?.doubleValue
        let usbOK = (measurements["ups_ok"] as? NSNumber)?.boolValue ?? false
        let input = (measurements["last_input_voltage"] as? NSNumber)?.doubleValue
        let output = ((measurements["output_voltage"] ?? measurements["last_output_voltage"]) as? NSNumber)?.doubleValue
        let frequency = ((measurements["output_frequency"] ?? measurements["line_frequency"] ?? measurements["frequency"]) as? NSNumber)?.doubleValue
        let timestamp = record["timestamp"] as? String ?? "—"
        let status = isFresh ? (online ? "Rede elétrica" : "Em bateria") : "Sem comunicação recente"
        latestUPSDetails = "USB: \(usbOK ? "OK" : "indisponível")\nEstado: \(status)\nBateria: \(charge.map { String(format: "%.0f%%", $0) } ?? "—")\nEntrada: \(input.map { String(format: "%.0f V", $0) } ?? "—")\nSaída: \(output.map { String(format: "%.0f V", $0) } ?? "—")\nFrequência: \(frequency.map { String(format: "%.0f Hz", $0) } ?? "—")\nLeitura: \(timestamp)"
    }

    private func apply(record: [String: Any], maxAge: Double) {
        let threshold = shutdownThreshold
        let delayMinutes = shutdownDelayMinutes
        let delaySeconds = delayMinutes * 60
        let timestamp = record["timestamp"] as? String ?? ""
        let sampleDate = iso8601.date(from: timestamp)
        let isFresh = sampleDate.map { Date().timeIntervalSince($0) >= -5 && Date().timeIntervalSince($0) <= maxAge } ?? false
        let measurements = record["measurements"] as? [String: Any] ?? [:]
        let batteryState = (measurements["on_battery"] as? NSNumber)?.boolValue
        let communicationOK = record["communication"] as? String == "ok" && isFresh && batteryState != nil
        let onBattery = batteryState ?? false
        let charge = (measurements["battery_charge"] as? NSNumber)?.doubleValue
        let current = communicationOK ? (onBattery ? "ONBATT" : "ONLINE") : "COMMLOST"

        if current != previousUPSState {
            if current == "COMMLOST", previousUPSState == "ONLINE" || previousUPSState == "ONBATT" {
                notify("Sem comunicação com o nobreak pelo NAS.")
            } else if current == "ONLINE", previousUPSState == "ONBATT" {
                notify("Energia da rede restabelecida; contagem cancelada.")
            }
            previousUPSState = current
        }

        let chargeText = charge.map { String(format: " · bateria %.0f%%", $0) } ?? ""
        latestReadout = "Monitoramento ativo · \(current == "ONBATT" ? "em bateria" : current == "ONLINE" ? "rede elétrica" : "sem comunicação")\(chargeText)"

        guard current != "COMMLOST" else {
            cancelCountdown(reason: shutdownDeadline == nil ? nil : "Leitura do nobreak vencida ou indisponível; contagem cancelada.")
            updateDashboardControls()
            return
        }
        guard current == "ONBATT", let charge else {
            cancelCountdown(reason: nil)
            updateDashboardControls()
            return
        }
        guard charge.isFinite, charge >= 0, charge <= 100, charge < threshold else {
            cancelCountdown(reason: shutdownDeadline == nil ? nil : "A bateria está acima do limite; contagem cancelada.")
            updateDashboardControls()
            return
        }

        let policyChanged = timerPolicy?.threshold != threshold || timerPolicy?.delay != delaySeconds
        if shutdownDeadline == nil || policyChanged {
            shutdownDeadline = Date().addingTimeInterval(delaySeconds)
            timerPolicy = (threshold, delaySeconds)
            warnedOneMinute = false
            warnedTenSeconds = false
            notify("Nobreak em bateria (\(String(format: "%.0f", charge))%). O Mac desligará em \(Int(delayMinutes)) minutos se a energia não voltar.")
        }
        updateDashboardControls()
        updateCountdown()
    }

    private func updateCountdown() {
        guard let deadline = shutdownDeadline else { return }
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 {
            shutdownDeadline = nil
            timerPolicy = nil
            let result = Process()
            result.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            result.arguments = ["-e", "tell application \"System Events\" to shut down"]
            result.standardOutput = FileHandle.nullDevice
            result.standardError = Pipe()
            result.terminationHandler = { [weak self] process in
                DispatchQueue.main.async {
                    if process.terminationStatus != 0 {
                        self?.showMessage("O macOS recusou o pedido de desligamento. Verifique a permissão de Automação do SMS Nobreak.")
                    }
                }
            }
            do { try result.run() }
            catch { showMessage("Não foi possível solicitar o desligamento: \(error.localizedDescription)") }
            return
        }
        if remaining <= 60 && !warnedOneMinute {
            notify("Desligamento do Mac em 1 minuto, a menos que a energia volte.")
            warnedOneMinute = true
        }
        if remaining <= 10 && !warnedTenSeconds {
            notify("Desligamento do Mac em 10 segundos.")
            warnedTenSeconds = true
        }
    }

    private func cancelCountdown(reason: String?) {
        guard shutdownDeadline != nil else { return }
        shutdownDeadline = nil
        timerPolicy = nil
        warnedOneMinute = false
        warnedTenSeconds = false
        if let reason { notify(reason) }
    }

    private func notify(_ message: String) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let deliver = {
                let content = UNMutableNotificationContent()
                content.title = "SMS Nobreak"
                content.body = message
                let request = UNNotificationRequest(identifier: UUID().uuidString,
                                                    content: content, trigger: nil)
                center.add(request) { error in
                    if let error { print("SMS Nobreak notification failed: \(error)") }
                }
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                deliver()
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, error in
                    if granted { deliver() }
                    else if let error { print("SMS Nobreak notification permission failed: \(error)") }
                }
            default:
                print("SMS Nobreak: \(message)")
            }
        }
    }

    private func updateDashboardControls() {
        let status = connecting ? "Conectando ao NAS…" : latestReadout
        let state: [String: Any] = [
            "state": status,
            "active": monitorIsRunning,
            "connecting": connecting,
            "readings": latestUPSDetails,
            "threshold": shutdownThreshold,
            "delay": shutdownDelayMinutes,
            "devices": availableDevices,
            "reference": referenceKey,
            "notice": localNotice ?? ""
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state),
              let value = String(data: data, encoding: .utf8) else { return }
        let script = "if(window.smsNobreakUpdate){window.smsNobreakUpdate(\(value));}"
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === dashboardWindow else { return }
        dashboardReadoutTimer?.invalidate()
        dashboardReadoutTimer = nil
        dashboardWindow = nil
        webView = nil
        rebuildMenu()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === dashboardWindow else { return true }
        sender.orderOut(nil)
        rebuildMenu()
        return false
    }

    private func stopAll() {
        shuttingDown = true
        monitorTimer?.invalidate()
        monitorTimer = nil
        dashboardReadoutTimer?.invalidate()
        dashboardReadoutTimer = nil
        shutdownDeadline = nil
        timerPolicy = nil
        if let tunnel, tunnel.isRunning {
            expectedExits.insert(tunnel.processIdentifier)
            tunnel.terminate()
            tunnel.waitUntilExit()
        }
        tunnel = nil
        usingExistingTunnel = false
        pendingActions.removeAll()
        connecting = false
        rebuildMenu()
    }

    private func showMessage(_ text: String) {
        let alert = NSAlert()
        alert.messageText = "SMS Nobreak"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

extension SMSNobreakApp: UNUserNotificationCenterDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        recordSSHEvent("Local dashboard loaded from the app bundle")
        updateDashboardControls()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        recordSSHEvent("Dashboard WebView failed: \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        recordSSHEvent("Dashboard WebView provisional load failed: \(error.localizedDescription)")
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.isFileURL == true,
              let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        if action == "selectReference", let key = body["reference"] as? String { selectReference(key) }
        else if action == "start" { startMonitoring() }
        else if action == "stop" { stopMonitoring() }
        else if action == "saveSettings",
                let threshold = body["threshold"] as? Double,
                let delay = body["delay"] as? Double {
            saveLocalSettings(threshold: threshold, delay: delay)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url,
              url.isFileURL || (url.scheme == "http" && url.host == "127.0.0.1" && url.port == 18080) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

#if MACOS_BELOW_13
@main
enum SMSNobreakLegacyEntry {
    static func main() {
        let application = NSApplication.shared
        let delegate = SMSNobreakApp()
        application.delegate = delegate
        application.run()
    }
}
#endif

#if !MACOS_BELOW_13
@main
struct SMSNobreakApplication: App {
    @NSApplicationDelegateAdaptor(SMSNobreakApp.self) private var delegate

    private var menuBarPlug: NSImage {
        if let url = Bundle.main.url(forResource: "SMSNobreak-menubar", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 18, height: 18)
            image.isTemplate = true
            return image
        }
        let fallback = NSImage(systemSymbolName: "powerplug.fill",
                               accessibilityDescription: "SMS Nobreak") ?? NSImage()
        fallback.isTemplate = true
        return fallback
    }

    var body: some Scene {
        MenuBarExtra {
            SMSNobreakMenu(delegate: delegate)
        } label: {
            Image(nsImage: menuBarPlug)
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .accessibilityLabel("SMS Nobreak")
            .help("SMS Nobreak — clique para abrir o painel")
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct SMSNobreakMenu: View {
    @ObservedObject var delegate: SMSNobreakApp

    var body: some View {
        Text(delegate.menuState)
            .disabled(true)
        Divider()
        Button(delegate.dashboardIsVisible ? "Fechar Detalhes" : "Abrir Detalhes") {
            delegate.toggleDashboardFromMenu()
        }
        Divider()
        Button("Redefinir senha SSH…") { delegate.resetSSHPassword() }
        Button("Sair do app") {
            delegate.quitFromMenu()
        }
    }
}
#endif

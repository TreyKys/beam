import SwiftUI
import Photos
import CoreImage.CIFilterBuiltins
import BeamCore

@main
struct BeamApp: App {
    @StateObject private var engine = BeamEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .preferredColorScheme(.dark)
        }
    }
}

@MainActor
final class BeamEngine: ObservableObject {
    enum Phase: Equatable {
        case needsPermission
        case indexing
        case ready
        case permissionDenied
    }

    @Published var phase: Phase = .needsPermission
    @Published var endpoints: [LocalEndpoint] = []
    @Published var selectedEndpointIndex: Int = 0
    @Published var summary = PhotoVault.LibrarySummary()
    @Published var metrics = BeamHTTPServer.LiveMetrics()
    @Published var pin: String = ""
    @Published var requirePIN: Bool = true {
        didSet { restartServerIfReady() }
    }
    @Published var allowCloudOriginals: Bool = false {
        didSet { server.setAllowCloudOriginals(allowCloudOriginals) }
    }
    /// User choice: false = Copy Only (never offer deletion on iPhone);
    /// true = Track PC-verified files and unlock one-tap Space Cleanup afterward.
    @Published var enableSpaceCleanup: Bool = UserDefaults.standard.bool(forKey: "beam.enableSpaceCleanup") {
        didSet {
            UserDefaults.standard.set(enableSpaceCleanup, forKey: "beam.enableSpaceCleanup")
            server.setCleanupEnabled(enableSpaceCleanup)
            if !enableSpaceCleanup {
                verifiedCount = 0
                verifiedBytes = 0
            }
        }
    }
    @Published var preferDirectHTTPS: Bool = true
    @Published var verifiedCount: Int = 0
    @Published var verifiedBytes: Int64 = 0
    @Published var statusBanner: String? = nil

    let vault = PhotoVault()
    lazy var server = BeamHTTPServer(vault: vault)
    private var networkPollTimer: Timer?

    init() {
        pin = String(format: "%04d", Int.random(in: 1000...9999))
        server.setCleanupEnabled(enableSpaceCleanup)
        refreshNetwork()
        checkInitialPermission()

        server.onMetricsUpdate = { [weak self] m in
            guard let self = self else { return }
            self.metrics = m
            if self.enableSpaceCleanup {
                self.verifiedCount = self.vault.verifiedCount()
                self.verifiedBytes = self.vault.verifiedBytes()
            } else {
                self.verifiedCount = 0
                self.verifiedBytes = 0
            }
        }

        server.onCleanupModeChanged = { [weak self] enabled in
            guard let self = self else { return }
            if self.enableSpaceCleanup != enabled {
                self.enableSpaceCleanup = enabled
            }
        }

        vault.onLibraryChanged = { [weak self] in
            guard let self = self, self.phase == .ready, self.metrics.activeStreams == 0 else { return }
            Task { await self.rescanLibrary() }
        }

        networkPollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNetwork()
            }
        }
    }

    var activeEndpoint: LocalEndpoint? {
        guard !endpoints.isEmpty else { return nil }
        let idx = min(max(0, selectedEndpointIndex), endpoints.count - 1)
        return endpoints[idx]
    }

    var primaryURL: String {
        guard let ep = activeEndpoint else { return "Turn on Wi‑Fi or Personal Hotspot" }
        let pinSuffix = requirePIN ? "?pin=\(pin)" : ""
        if preferDirectHTTPS && metrics.tlsAvailable {
            return "https://\(ep.ip):\(metrics.httpsPort)\(pinSuffix)"
        }
        return "http://\(ep.ip):\(metrics.httpPort)\(pinSuffix)"
    }

    var instantHTTPURL: String {
        guard let ep = activeEndpoint else { return "" }
        let pinSuffix = requirePIN ? "?pin=\(pin)" : ""
        return "http://\(ep.ip):\(metrics.httpPort)\(pinSuffix)"
    }

    func checkInitialPermission() {
        let st = PhotoVault.authorizationStatus()
        switch st {
        case .authorized, .limited:
            Task { await startEverything() }
        case .denied, .restricted:
            phase = .permissionDenied
        case .notDetermined:
            phase = .needsPermission
        @unknown default:
            phase = .needsPermission
        }
    }

    func requestPhotoPermission() {
        Task {
            let st = await PhotoVault.requestAuthorization()
            if st == .authorized || st == .limited {
                await startEverything()
            } else {
                phase = .permissionDenied
            }
        }
    }

    func startEverything() async {
        phase = .indexing
        AwakeGuardian.shared.activate()
        refreshNetwork()
        summary = await vault.rebuildIndex(deviceName: UIDevice.current.name, allowNetworkOriginals: allowCloudOriginals)
        phase = .ready
        restartServerIfReady()
    }

    func rescanLibrary() async {
        summary = await vault.rebuildIndex(deviceName: UIDevice.current.name, allowNetworkOriginals: allowCloudOriginals)
        verifiedCount = vault.verifiedCount()
        verifiedBytes = vault.verifiedBytes()
    }

    func refreshNetwork() {
        let found = NetworkDiscovery.activeEndpoints()
        if found != endpoints {
            let oldIPs = endpoints.map(\.ip)
            endpoints = found
            if selectedEndpointIndex >= endpoints.count { selectedEndpointIndex = 0 }
            if phase == .ready && found.map(\.ip) != oldIPs {
                restartServerIfReady()
            }
        }
    }

    func restartServerIfReady() {
        guard phase == .ready else { return }
        let ips = endpoints.map(\.ip)
        let activePIN = requirePIN ? pin : ""
        server.start(ips: ips, pin: activePIN)
    }

    func rotatePIN() {
        pin = String(format: "%04d", Int.random(in: 1000...9999))
        restartServerIfReady()
    }

    func freeUpVerifiedSpace() {
        guard enableSpaceCleanup else { return }
        Task {
            do {
                let count = try await vault.deleteVerifiedItems()
                if count > 0 {
                    statusBanner = "Moved \(count) verified items to Recently Deleted."
                    await rescanLibrary()
                }
            } catch {
                statusBanner = "Deletion cancelled or not permitted."
            }
        }
    }

    func dismissVerifiedCleanup() {
        vault.clearVerified()
        verifiedCount = 0
        verifiedBytes = 0
        statusBanner = "Kept all originals on iPhone."
    }
}

// MARK: - Main iPhone Interface

struct ContentView: View {
    @EnvironmentObject private var engine: BeamEngine
    @State private var showConfirmDelete = false
    @State private var showSettings = false
    @State private var copiedToast = false

    private let bg = Color(red: 0.045, green: 0.05, blue: 0.065)
    private let card = Color(red: 0.095, green: 0.105, blue: 0.13)
    private let border = Color.white.opacity(0.09)
    private let amber = Color(red: 0.98, green: 0.73, blue: 0.22)
    private let mint = Color(red: 0.20, green: 0.86, blue: 0.58)

    var body: some View {
        NavigationStack {
            ZStack {
                bg.ignoresSafeArea()

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 16) {
                        headerBar
                        switch engine.phase {
                        case .needsPermission:
                            permissionCard(denied: false)
                        case .permissionDenied:
                            permissionCard(denied: true)
                        case .indexing:
                            indexingCard
                        case .ready:
                            connectionCard
                            afterTransferModeCard
                            liveTelemetryCard
                            librarySummaryCard
                            if engine.enableSpaceCleanup && engine.verifiedCount > 0 {
                                freeSpaceCard
                            }
                            offlineHotspotTipCard
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 32)
                }
            }
            .sheet(isPresented: $showSettings) {
                settingsSheet
            }
            .confirmationDialog(
                "Free up \(ByteCountFormatter.string(fromByteCount: engine.verifiedBytes, countStyle: .file))?",
                isPresented: $showConfirmDelete,
                titleVisibility: .visible
            ) {
                Button("Move \(engine.verifiedCount) Verified Items to Recently Deleted", role: .destructive) {
                    engine.freeUpVerifiedSpace()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only photos and videos verified byte-for-byte on your PC will be removed. iOS keeps them in Recently Deleted for 30 days as a safety net.")
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(amber.opacity(0.16))
                    .frame(width: 42, height: 42)
                Image(systemName: "bolt.horizontal.fill")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(amber)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Beam")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("100% Offline iPhone → PC Bulk Transfer")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            if engine.phase == .ready {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 38, height: 38)
                        .background(card)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(border, lineWidth: 1))
                }
            }
        }
    }

    private func permissionCard(denied: Bool) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "photo.stack.fill")
                .font(.system(size: 32))
                .foregroundStyle(amber)
            Text(denied ? "Photo Access Needed" : "Move 80+ GB to Windows Without Internet")
                .font(.system(size: 21, weight: .bold))
                .foregroundStyle(.white)
            Text(denied
                 ? "Open iOS Settings → Beam → Photos and select Full Access so Beam can stream your original photos and videos."
                 : "Beam starts a high-speed local server right on your iPhone. Open the address in Edge or Chrome on your laptop — works on Wi‑Fi or Personal Hotspot with zero internet.")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)

            Button {
                if denied, let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                } else {
                    engine.requestPhotoPermission()
                }
            } label: {
                HStack {
                    Spacer()
                    Text(denied ? "Open iOS Settings" : "Grant Full Photo Library Access")
                        .font(.system(size: 16, weight: .bold))
                    Spacer()
                }
                .padding(.vertical, 14)
                .background(amber)
                .foregroundStyle(.black)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(20)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }

    private var indexingCard: some View {
        VStack(spacing: 14) {
            ProgressView()
                .tint(amber)
                .scaleEffect(1.25)
            Text("Indexing full-resolution originals…")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
            Text("Grouping by Year / Month and computing byte-exact sizes")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 7) {
                    Circle()
                        .fill(engine.activeEndpoint != nil ? mint : .orange)
                        .frame(width: 8, height: 8)
                    Text(engine.activeEndpoint.map { "\($0.kind.rawValue) · Zero Internet Used" } ?? "No Wi‑Fi or Hotspot Yet")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(engine.activeEndpoint != nil ? mint : .orange)
                }
                Spacer()
                if engine.requirePIN {
                    Text("PIN \(engine.pin)")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.08))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
            }

            if engine.endpoints.count > 1 {
                Picker("Interface", selection: $engine.selectedEndpointIndex) {
                    ForEach(Array(engine.endpoints.enumerated()), id: \.offset) { idx, ep in
                        Text("\(ep.kind.rawValue) (\(ep.ip))").tag(idx)
                    }
                }
                .pickerStyle(.segmented)
            }

            if engine.activeEndpoint != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text("TYPE THIS IN EDGE OR CHROME ON YOUR PC")
                        .font(.system(size: 11, weight: .bold))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.48))

                    Button {
                        UIPasteboard.general.string = engine.instantHTTPURL
                        copiedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { copiedToast = false }
                    } label: {
                        HStack {
                            Text(engine.instantHTTPURL)
                                .font(.system(size: 17, weight: .bold, design: .monospaced))
                                .foregroundStyle(amber)
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                            Spacer()
                            Image(systemName: copiedToast ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.7))
                        }
                        .padding(13)
                        .background(Color.black.opacity(0.38))
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(amber.opacity(0.35), lineWidth: 1))
                    }
                }

                HStack(spacing: 16) {
                    if let qr = QRGenerator.make(from: engine.instantHTTPURL) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 108, height: 108)
                            .padding(8)
                            .background(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Label("1. Open the link above on your laptop", systemImage: "laptopcomputer")
                        Label("2. Click Direct Folder Mode (or ZIP)", systemImage: "folder.fill")
                        Label("3. Unplug nothing — resumes anytime", systemImage: "arrow.clockwise.circle.fill")
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                }
            } else {
                Text("Connect both your iPhone and Windows PC to the same Wi‑Fi — OR turn on **Settings → Personal Hotspot** on this iPhone and connect your PC to it (uses zero mobile data).")
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(18)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }

    private var liveTelemetryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("LIVE LINK TELEMETRY")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.48))
                Spacer()
                Text(engine.metrics.connectedClient ?? "Waiting for PC browser…")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(engine.metrics.connectedClient != nil ? mint : .white.opacity(0.45))
            }

            HStack(spacing: 12) {
                metricBox(
                    title: "SPEED",
                    value: String(format: "%.1f MB/s", engine.metrics.throughputBytesPerSec / 1_048_576.0),
                    accent: engine.metrics.throughputBytesPerSec > 0 ? mint : .white
                )
                metricBox(
                    title: "SENT THIS SESSION",
                    value: ByteCountFormatter.string(fromByteCount: engine.metrics.bytesSentSession, countStyle: .file),
                    accent: .white
                )
                metricBox(
                    title: "STREAMS",
                    value: "\(engine.metrics.activeStreams) active",
                    accent: engine.metrics.activeStreams > 0 ? amber : .white.opacity(0.8)
                )
            }

            if let banner = engine.statusBanner {
                Text(banner)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(mint)
            }
        }
        .padding(18)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }

    private func metricBox(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.white.opacity(0.42))
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(Color.black.opacity(0.28))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var librarySummaryCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("READY ON IPHONE")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.48))
                Text("\(engine.summary.photoCount) photos · \(engine.summary.videoCount) videos")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text("Original HEIC / MOV / ProRes · \(ByteCountFormatter.string(fromByteCount: engine.summary.totalBytes, countStyle: .file))")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.58))
            }
            Spacer()
            Button {
                Task { await engine.rescanLibrary() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.07))
                    .clipShape(Circle())
            }
        }
        .padding(18)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }

    private var afterTransferModeCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("AFTER TRANSFER")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.48))
                Spacer()
                Text(engine.enableSpaceCleanup ? "Cleanup Optional" : "Read-Only Safe")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(engine.enableSpaceCleanup ? mint : amber)
            }

            HStack(spacing: 8) {
                modeChoiceButton(
                    title: "Copy Only",
                    subtitle: "Keep all files on iPhone",
                    icon: "lock.shield",
                    selected: !engine.enableSpaceCleanup,
                    accent: amber
                ) {
                    engine.enableSpaceCleanup = false
                }

                modeChoiceButton(
                    title: "Copy + Free Space",
                    subtitle: "Offer verified cleanup",
                    icon: "sparkles",
                    selected: engine.enableSpaceCleanup,
                    accent: mint
                ) {
                    engine.enableSpaceCleanup = true
                }
            }

            Text(engine.enableSpaceCleanup
                 ? "Beam will track files verified byte-for-byte on your PC and let you move them to Recently Deleted (30-day safety net) when you tap Free Up Space."
                 : "Copy Only mode: Beam never deletes or offers to delete anything from your iPhone.")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.58))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(border, lineWidth: 1))
    }

    private func modeChoiceButton(
        title: String,
        subtitle: String,
        icon: String,
        selected: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 12.5, weight: .bold))
                        .foregroundStyle(selected ? accent : .white.opacity(0.55))
                    Text(title)
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(11)
            .background(selected ? accent.opacity(0.14) : Color.black.opacity(0.28))
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(selected ? accent.opacity(0.55) : Color.white.opacity(0.07), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var freeSpaceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(mint)
                Text("\(engine.verifiedCount) items verified on your PC")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                Spacer()
            }
            Text("Your laptop confirmed \(ByteCountFormatter.string(fromByteCount: engine.verifiedBytes, countStyle: .file)) written cleanly to disk. Want to free up space or keep them on iPhone?")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.68))

            HStack(spacing: 10) {
                Button {
                    showConfirmDelete = true
                } label: {
                    HStack {
                        Spacer()
                        Text("Free Up \(ByteCountFormatter.string(fromByteCount: engine.verifiedBytes, countStyle: .file))")
                            .font(.system(size: 14.5, weight: .bold))
                        Spacer()
                    }
                    .padding(.vertical, 12)
                    .background(mint)
                    .foregroundStyle(.black)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }

                Button {
                    engine.dismissVerifiedCleanup()
                } label: {
                    Text("Keep on iPhone")
                        .font(.system(size: 13.5, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color.white.opacity(0.08))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                }
            }
        }
        .padding(18)
        .background(card)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(mint.opacity(0.35), lineWidth: 1))
    }

    private var offlineHotspotTipCard: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "personalhotspot")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(amber)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("Fastest Trick (No Router, Zero Data)")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(.white)
                Text("Turn OFF Mobile Data if you want, turn ON Personal Hotspot, and connect your Windows laptop directly to your iPhone's Wi‑Fi. Direct radio link = 45–80 MB/s (~15 min for 77 GB) with 0 KB of internet used.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.62))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(card.opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(border, lineWidth: 1))
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Verified-Only Space Cleanup", isOn: $engine.enableSpaceCleanup)
                } header: {
                    Text("After Transfer")
                } footer: {
                    Text("OFF by default (Copy Only — Beam never deletes anything). Turn ON if you want Beam to track files verified on your PC and offer a button to move them to Recently Deleted.")
                }
                Section("Security") {
                    Toggle("Require 4-digit PIN", isOn: $engine.requirePIN)
                    if engine.requirePIN {
                        HStack {
                            Text("Current PIN")
                            Spacer()
                            Text(engine.pin)
                                .font(.system(.body, design: .monospaced).bold())
                            Button("Rotate") { engine.rotatePIN() }
                                .buttonStyle(.bordered)
                        }
                    }
                    if engine.metrics.tlsAvailable {
                        LabeledContent("Offline TLS Cert SHA‑256", value: engine.metrics.tlsFingerprint)
                            .font(.caption.monospaced())
                    }
                }
                Section {
                    Toggle("Fetch iCloud-offloaded originals", isOn: $engine.allowCloudOriginals)
                } header: {
                    Text("iCloud Originals")
                } footer: {
                    Text("Keep OFF for 100% offline local transfers. Turn ON only if some older videos are offloaded to iCloud and you want Beam to pull full originals.")
                }
            }
            .navigationTitle("Beam Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showSettings = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

enum QRGenerator {
    static func make(from string: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

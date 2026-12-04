import SwiftUI
import Photos
import PhotosUI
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

// MARK: - Stitch Carbon & Neon Green Palette

private enum BeamPalette {
    static let surface = Color(red: 0x0B / 255.0, green: 0x0B / 255.0, blue: 0x0D / 255.0)             // #0B0B0D
    static let containerLowest = Color(red: 0x14 / 255.0, green: 0x14 / 255.0, blue: 0x17 / 255.0)     // #141417
    static let containerLow = Color(red: 0x18 / 255.0, green: 0x18 / 255.0, blue: 0x1C / 255.0)        // #18181C
    static let container = Color(red: 0x20 / 255.0, green: 0x20 / 255.0, blue: 0x26 / 255.0)           // #202026
    static let containerHigh = Color(red: 0x27 / 255.0, green: 0x27 / 255.0, blue: 0x2E / 255.0)       // #27272E
    static let containerHighest = Color(red: 0x32 / 255.0, green: 0x32 / 255.0, blue: 0x3B / 255.0)    // #32323B
    static let outlineVariant = Color(red: 0x2E / 255.0, green: 0x2E / 255.0, blue: 0x36 / 255.0)      // #2E2E36
    static let onSurface = Color.white
    static let onSurfaceVariant = Color(red: 0xA1 / 255.0, green: 0xA1 / 255.0, blue: 0xAA / 255.0)    // #A1A1AA
    static let neon = Color(red: 0x39 / 255.0, green: 0xFF / 255.0, blue: 0x14 / 255.0)                // #39FF14
    static let onNeon = Color(red: 0x09 / 255.0, green: 0x09 / 255.0, blue: 0x0B / 255.0)              // #09090B
    static let successContainer = Color(red: 0x13 / 255.0, green: 0x2A / 255.0, blue: 0x13 / 255.0)    // #132A13
    static let error = Color(red: 0xF8 / 255.0, green: 0x71 / 255.0, blue: 0x71 / 255.0)               // #F87171
    static let errorContainer = Color(red: 0x3B / 255.0, green: 0x12 / 255.0, blue: 0x12 / 255.0)      // #3B1212
}

// MARK: - Beam Engine

@MainActor
final class BeamEngine: ObservableObject {
    enum Phase: Equatable {
        case needsPermission
        case indexing
        case ready
        case permissionDenied
    }

    @Published var phase: Phase = .needsPermission
    @Published var isLimitedAccess: Bool = false
    @Published var isRescanning: Bool = false
    @Published var isCheckingControl: Bool = false
    @Published var endpoints: [LocalEndpoint] = []
    @Published var selectedEndpointIndex: Int = 0
    @Published var indexingProgress = PhotoVault.IndexingProgress()
    @Published var summary = PhotoVault.LibrarySummary()
    @Published var metrics = BeamHTTPServer.LiveMetrics()
    @Published var pin: String = ""
    @Published var requirePIN: Bool = true {
        didSet { restartServerIfReady() }
    }
    @Published var allowCloudOriginals: Bool = false {
        didSet { server.setAllowCloudOriginals(allowCloudOriginals) }
    }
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
    @Published var verifiedCount: Int = 0
    @Published var verifiedBytes: Int64 = 0
    @Published var toastMessage: String? = nil

    // ND Labs Remote Control & Kill-Switch / Live Update state
    @Published var controlEvaluation: ControlEvaluation = .allowed(
        updateAvailable: false,
        banner: nil,
        downloadURL: "https://neurodevlabs.cloud/beam/",
        latestVersion: "1.0.0"
    )
    @Published var controlConfig = AppControlConfig()

    let vault = PhotoVault()
    let remoteControl = RemoteControlManager()
    lazy var server = BeamHTTPServer(vault: vault, remoteControl: remoteControl)
    private var networkPollTimer: Timer?
    private var controlPollTimer: Timer?

    init() {
        pin = String(format: "%04d", Int.random(in: 1000...9999))
        let (initialEval, initialCfg) = remoteControl.currentSnapshot()
        controlEvaluation = initialEval
        controlConfig = initialCfg

        server.setCleanupEnabled(enableSpaceCleanup)
        refreshNetwork()
        checkInitialPermission()

        remoteControl.onEvaluationChanged = { [weak self] eval, cfg in
            Task { @MainActor in
                guard let self = self else { return }
                self.controlEvaluation = eval
                self.controlConfig = cfg
                if self.isBlockedByNDLabs {
                    self.server.stop()
                    AwakeGuardian.shared.deactivate()
                } else if self.phase == .ready && !self.metrics.isRunning {
                    self.restartServerIfReady()
                }
            }
        }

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

        // Background ND Labs check on launch and every 3 minutes when internet is reachable
        Task { await remoteControl.refreshFromNDLabs() }
        controlPollTimer = Timer.scheduledTimer(withTimeInterval: 180.0, repeats: true) { [weak self] _ in
            guard let rc = self?.remoteControl else { return }
            Task { await rc.refreshFromNDLabs() }
        }
    }

    var isBlockedByNDLabs: Bool {
        if case .allowed = controlEvaluation { return false }
        return true
    }

    var activeEndpoint: LocalEndpoint? {
        guard !endpoints.isEmpty else { return nil }
        let idx = min(max(0, selectedEndpointIndex), endpoints.count - 1)
        return endpoints[idx]
    }

    var instantHTTPURL: String {
        guard let ep = activeEndpoint else { return "" }
        let pinSuffix = requirePIN ? "?pin=\(pin)" : ""
        return "http://\(ep.ip):\(metrics.httpPort)\(pinSuffix)"
    }

    func showToast(_ msg: String) {
        toastMessage = msg
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if self.toastMessage == msg {
                self.toastMessage = nil
            }
        }
    }

    func checkInitialPermission() {
        let st = PhotoVault.authorizationStatus()
        isLimitedAccess = (st == .limited)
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

    func handleSceneActive() {
        refreshNetwork()
        let st = PhotoVault.authorizationStatus()
        let wasLimited = isLimitedAccess
        isLimitedAccess = (st == .limited)

        if st == .authorized || st == .limited {
            if phase == .permissionDenied || phase == .needsPermission {
                Task { await startEverything() }
            } else if phase == .ready && wasLimited != isLimitedAccess && metrics.activeStreams == 0 {
                Task { await rescanLibrary() }
            }
        } else if st == .denied || st == .restricted {
            if phase != .permissionDenied {
                server.stop()
                AwakeGuardian.shared.deactivate()
                phase = .permissionDenied
            }
        }
    }

    func requestPhotoPermission() {
        Task {
            let st = await PhotoVault.requestAuthorization()
            isLimitedAccess = (st == .limited)
            if st == .authorized || st == .limited {
                await startEverything()
            } else {
                phase = .permissionDenied
            }
        }
    }

    func presentLimitedPhotoPicker() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
              let rootVC = scene.windows.first(where: \.isKeyWindow)?.rootViewController
                ?? scene.windows.first?.rootViewController else {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
            return
        }
        var topVC = rootVC
        while let presented = topVC.presentedViewController {
            topVC = presented
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: topVC)
    }

    func startEverything() async {
        guard !isBlockedByNDLabs else { return }
        phase = .indexing
        AwakeGuardian.shared.activate()
        refreshNetwork()
        summary = await vault.rebuildIndex(
            deviceName: UIDevice.current.name,
            allowNetworkOriginals: allowCloudOriginals
        ) { prog in
            Task { @MainActor [weak self] in
                self?.indexingProgress = prog
            }
        }
        phase = .ready
        restartServerIfReady()
    }

    func rescanLibrary() async {
        guard !isRescanning else { return }
        isRescanning = true
        defer { isRescanning = false }

        isLimitedAccess = (PhotoVault.authorizationStatus() == .limited)
        summary = await vault.rebuildIndex(
            deviceName: UIDevice.current.name,
            allowNetworkOriginals: allowCloudOriginals
        ) { prog in
            Task { @MainActor [weak self] in
                self?.indexingProgress = prog
            }
        }
        verifiedCount = enableSpaceCleanup ? vault.verifiedCount() : 0
        verifiedBytes = enableSpaceCleanup ? vault.verifiedBytes() : 0
        showToast("Library rescanned: \((summary.photoCount + summary.videoCount).formatted()) originals")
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
        guard phase == .ready, !isBlockedByNDLabs else { return }
        let ips = endpoints.map(\.ip)
        let activePIN = requirePIN ? pin : ""
        server.start(ips: ips, pin: activePIN)
    }

    func rotatePIN() {
        pin = String(format: "%04d", Int.random(in: 1000...9999))
        restartServerIfReady()
        showToast("Rotated pairing PIN to \(pin)")
    }

    func refreshControlNow() {
        guard !isCheckingControl else { return }
        isCheckingControl = true
        Task { @MainActor in
            defer { self.isCheckingControl = false }
            let online = await remoteControl.refreshFromNDLabs()
            let (eval, cfg) = remoteControl.currentSnapshot()
            controlEvaluation = eval
            controlConfig = cfg
            if online {
                showToast("Synced live with ND Labs (v\(cfg.latestVersion))")
            } else {
                showToast("Offline — using cached ND Labs policy (v\(cfg.latestVersion))")
            }
        }
    }

    func freeUpVerifiedSpace() {
        guard enableSpaceCleanup else { return }
        Task {
            do {
                let count = try await vault.deleteVerifiedItems()
                if count > 0 {
                    showToast("Moved \(count.formatted()) verified items to Recently Deleted")
                    await rescanLibrary()
                }
            } catch {
                showToast("Deletion cancelled or not permitted")
            }
        }
    }

    func dismissVerifiedCleanup() {
        vault.clearVerified()
        verifiedCount = 0
        verifiedBytes = 0
        showToast("Kept all originals on iPhone")
    }
}

// MARK: - Main Stitch Carbon & Neon Green iPhone Cockpit

struct ContentView: View {
    @EnvironmentObject private var engine: BeamEngine
    @State private var showConfirmDelete = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            ZStack {
                BeamPalette.surface.ignoresSafeArea()

                if engine.isBlockedByNDLabs {
                    ndLabsLockoutView
                        .padding(16)
                } else {
                    switch engine.phase {
                    case .needsPermission:
                        permissionScreen(denied: false)
                    case .permissionDenied:
                        permissionScreen(denied: true)
                    case .indexing:
                        indexingScreen
                    case .ready:
                        readyCockpitScreen
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                engine.handleSceneActive()
            }
            .sheet(isPresented: $showSettings) {
                settingsSheet
            }
            .confirmationDialog(
                "Move \(engine.verifiedCount.formatted()) Verified Items to Recently Deleted?",
                isPresented: $showConfirmDelete,
                titleVisibility: .visible
            ) {
                Button(
                    "Move \(engine.verifiedCount.formatted()) Items (\(ByteCountFormatter.string(fromByteCount: engine.verifiedBytes, countStyle: .file)))",
                    role: .destructive
                ) {
                    engine.freeUpVerifiedSpace()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("\(ByteCountFormatter.string(fromByteCount: engine.verifiedBytes, countStyle: .file)) of PC-verified originals will move to iOS Recently Deleted, where they remain recoverable for 30 days.")
            }
        }
    }

    // MARK: - Shared Header & ND Labs Footer

    private func topHeader(showSettingsButton: Bool, trailingBadge: String? = nil) -> some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(BeamPalette.neon)
                    .frame(width: 36, height: 36)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 17, weight: .black))
                    .foregroundStyle(BeamPalette.onNeon)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Beam")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(BeamPalette.onSurface)
                    Text("ND LABS")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .tracking(0.6)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(BeamPalette.containerHigh)
                        .foregroundStyle(BeamPalette.neon)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                Text("100% Offline · 0 KB Internet")
                    .font(.system(size: 12))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
            }
            Spacer()
            if let badge = trailingBadge {
                Text(badge)
                    .font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(BeamPalette.containerHigh)
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                    .clipShape(Capsule())
            }
            if showSettingsButton {
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(BeamPalette.onSurface)
                        .frame(width: 36, height: 36)
                        .background(BeamPalette.containerLowest)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(BeamPalette.outlineVariant, lineWidth: 1)
                        )
                }
            }
        }
    }

    private var ndLabsSignatureFooter: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(BeamPalette.neon)
                .frame(width: 5, height: 5)
            Text("Product of ND Labs · v\(engine.remoteControl.versionString)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(BeamPalette.onSurfaceVariant)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
    }

    // MARK: - Screen 1: Stitch Permission Gate

    private func permissionScreen(denied: Bool) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            topHeader(showSettingsButton: false)

            Spacer()

            VStack(alignment: .leading, spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(denied ? BeamPalette.errorContainer : BeamPalette.containerLow)
                        .frame(width: 56, height: 56)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(BeamPalette.outlineVariant, lineWidth: 1)
                        )
                    Image(systemName: denied ? "eye.slash" : "photo.on.rectangle.angled")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(denied ? BeamPalette.error : BeamPalette.neon)
                }

                if denied {
                    Text("Photo Access Required")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(BeamPalette.errorContainer)
                        .foregroundStyle(BeamPalette.error)
                        .clipShape(Capsule())
                }

                Text(denied ? "Full Access is off in iOS Settings" : "Read raw originals")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(BeamPalette.onSurface)

                Text(denied
                     ? "Limited or denied access blocks Beam from reading raw HEIC/MOV originals and exact byte sizes. Switch Photo Access to Full Access in Settings to start transferring."
                     : "Beam needs Full Photo Library Access to stream unmodified HEIC, ProRAW, and 4K MOV files directly over your local Wi‑Fi or Personal Hotspot.")
                    .font(.system(size: 14))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)

                if denied {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Path in iOS Settings")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BeamPalette.onSurfaceVariant)
                        Text("Settings → Beam → Photos → Full Access")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(BeamPalette.onSurface)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(BeamPalette.containerLowest)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(BeamPalette.neon)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Zero Cloud · Copy Only Default")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(BeamPalette.onSurface)
                                Text("Your photos never leave your local radio link. Nothing is modified or deleted unless you explicitly opt in.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                            }
                        }
                        Divider().background(BeamPalette.outlineVariant)
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "sparkles.tv")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(BeamPalette.neon)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Exact Byte-for-Byte Originals")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(BeamPalette.onSurface)
                                Text("Streams raw PHAssetResource chunks with flat memory pressure and pairs Live Photos automatically.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                            }
                        }
                    }
                    .padding(16)
                    .background(BeamPalette.containerLowest)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                }
            }

            Spacer()

            VStack(spacing: 8) {
                Button {
                    if denied, let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    } else {
                        engine.requestPhotoPermission()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: denied ? "gearshape" : "checkmark.shield")
                        Text(denied ? "Open iOS Settings" : "Grant Full Photo Library Access")
                            .font(.system(size: 14.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(BeamPalette.neon)
                    .foregroundStyle(BeamPalette.onNeon)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                ndLabsSignatureFooter
            }
        }
        .padding(16)
    }

    // MARK: - Screen 2: Stitch Live Indexing Screen (Zero Hardcoded Values)

    private var indexingScreen: some View {
        let prog = engine.indexingProgress
        let pct = prog.totalAssets > 0
            ? min(100.0, (Double(prog.scannedAssets) / Double(prog.totalAssets)) * 100.0)
            : 0.0

        return VStack(alignment: .leading, spacing: 18) {
            topHeader(showSettingsButton: false, trailingBadge: "PhotoKit Scan")

            Spacer()

            VStack(alignment: .leading, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(BeamPalette.containerLow)
                        .frame(width: 48, height: 48)
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                    ProgressView()
                        .tint(BeamPalette.neon)
                }

                Text("Indexing full-resolution originals…")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(BeamPalette.onSurface)

                Text("Reading exact PHAssetResource byte sizes, pairing Live Photos, and planning YYYY/MM Month folders.")
                    .font(.system(size: 14))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("\(prog.scannedAssets.formatted()) / \(prog.totalAssets.formatted()) assets")
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(BeamPalette.onSurface)
                        Spacer()
                        Text(String(format: "%.1f%%", pct))
                            .font(.system(size: 13, weight: .semibold, design: .monospaced))
                            .foregroundStyle(BeamPalette.neon)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(BeamPalette.containerHighest)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(BeamPalette.neon)
                                .frame(width: geo.size.width * CGFloat(pct / 100.0))
                        }
                    }
                    .frame(height: 10)

                    HStack(spacing: 8) {
                        statTile(label: "Photos", value: prog.photos.formatted(), highlight: false)
                        statTile(label: "Videos", value: prog.videos.formatted(), highlight: false)
                        statTile(
                            label: "Indexed",
                            value: ByteCountFormatter.string(fromByteCount: prog.indexedBytes, countStyle: .file),
                            highlight: true
                        )
                    }
                }
                .padding(16)
                .background(BeamPalette.containerLowest)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))

                if !prog.topFolders.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Planned PC Folders")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(BeamPalette.onSurface)
                            Spacer()
                            Text("FilePlanner")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(BeamPalette.onSurfaceVariant)
                        }
                        ForEach(prog.topFolders) { f in
                            HStack {
                                Text("\(f.folder)/")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(BeamPalette.onSurface)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: f.bytes, countStyle: .file))
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(16)
                    .background(BeamPalette.containerLowest)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                }
            }

            Spacer()

            ndLabsSignatureFooter
        }
        .padding(16)
    }

    // MARK: - Screen 3: Stitch Ready-to-Beam Cockpit

    private var readyCockpitScreen: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 12) {
                topHeader(showSettingsButton: true)

                if let toast = engine.toastMessage {
                    HStack {
                        Text(toast)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(BeamPalette.onNeon)
                        Spacer()
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(BeamPalette.onNeon)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                // Optional ND Labs update / announcement banner
                if case .allowed(let updateAvail, let banner, let dlURL, let latestVer) = engine.controlEvaluation,
                   (updateAvail || banner != nil) {
                    ndLabsAnnouncementBanner(
                        updateAvailable: updateAvail,
                        banner: banner,
                        downloadURL: dlURL,
                        latestVersion: latestVer
                    )
                }

                if engine.isLimitedAccess {
                    limitedAccessBannerCard
                }

                networkPairingCard
                afterTransferModeCard

                if engine.enableSpaceCleanup && engine.verifiedCount > 0 {
                    verifiedCleanupCard
                }

                liveTelemetryCard
                librarySummaryCard
                hotspotProTipCard
                ndLabsSignatureFooter
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 28)
        }
    }

    private var limitedAccessBannerCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(BeamPalette.neon)
                Text("Limited Photo Access Active")
                    .font(.system(size: 13.5, weight: .bold))
                    .foregroundStyle(BeamPalette.onSurface)
                Spacer()
            }
            Text("Beam can currently see only the photos you selected. Pick more items or switch to Full Access in iOS Settings to transfer your entire camera roll.")
                .font(.system(size: 12))
                .foregroundStyle(BeamPalette.onSurfaceVariant)

            HStack(spacing: 8) {
                Button {
                    engine.presentLimitedPhotoPicker()
                } label: {
                    Text("Select More Photos")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(BeamPalette.containerLow)
                        .foregroundStyle(BeamPalette.onSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                }

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Text("Grant Full Access")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(BeamPalette.neon)
                        .foregroundStyle(BeamPalette.onNeon)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
        .padding(14)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.neon.opacity(0.45), lineWidth: 1))
    }

    private func ndLabsAnnouncementBanner(
        updateAvailable: Bool,
        banner: String?,
        downloadURL: String,
        latestVersion: String
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: updateAvailable ? "arrow.down.circle.fill" : "megaphone.fill")
                .foregroundStyle(BeamPalette.neon)
            VStack(alignment: .leading, spacing: 2) {
                Text(updateAvailable ? "Beam v\(latestVersion) Available from ND Labs" : "ND Labs Notice")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(BeamPalette.onSurface)
                if let b = banner {
                    Text(b)
                        .font(.system(size: 11.5))
                        .foregroundStyle(BeamPalette.onSurfaceVariant)
                }
            }
            Spacer()
            if updateAvailable, let u = URL(string: downloadURL) {
                Link("Update", destination: u)
                    .font(.system(size: 11.5, weight: .bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(BeamPalette.neon)
                    .foregroundStyle(BeamPalette.onNeon)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .padding(12)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.neon.opacity(0.45), lineWidth: 1))
    }

    private var networkPairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HStack(spacing: 6) {
                    Circle()
                        .fill(engine.activeEndpoint != nil ? BeamPalette.neon : BeamPalette.error)
                        .frame(width: 7, height: 7)
                    Text(engine.activeEndpoint.map { "\($0.kind.rawValue) (\($0.interface))" } ?? "Turn on Wi‑Fi or Personal Hotspot")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(engine.activeEndpoint != nil ? BeamPalette.neon : BeamPalette.error)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(engine.activeEndpoint != nil ? BeamPalette.successContainer : BeamPalette.errorContainer)
                .clipShape(Capsule())

                Spacer()

                if engine.requirePIN {
                    Text("PIN \(engine.pin)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(BeamPalette.containerHigh)
                        .foregroundStyle(BeamPalette.onSurface)
                        .clipShape(Capsule())
                }
            }

            if engine.endpoints.count > 1 {
                HStack(spacing: 4) {
                    ForEach(Array(engine.endpoints.enumerated()), id: \.offset) { idx, ep in
                        let selected = (idx == engine.selectedEndpointIndex)
                        Button {
                            engine.selectedEndpointIndex = idx
                        } label: {
                            Text("\(ep.kind.rawValue) (\(ep.interface))")
                                .font(.system(size: 11, weight: .semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(selected ? BeamPalette.containerLowest : Color.clear)
                                .foregroundStyle(selected ? BeamPalette.onSurface : BeamPalette.onSurfaceVariant)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .stroke(selected ? BeamPalette.outlineVariant : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .background(BeamPalette.container)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
            }

            if engine.activeEndpoint != nil {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Open on Windows Edge / Chrome")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(BeamPalette.onSurfaceVariant)

                        Button {
                            UIPasteboard.general.string = engine.instantHTTPURL
                            engine.showToast("Copied \(engine.instantHTTPURL)")
                        } label: {
                            Text(engine.instantHTTPURL)
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(BeamPalette.neon)
                                .lineLimit(1)
                                .minimumScaleFactor(0.65)
                        }
                        .buttonStyle(.plain)

                        Text(engine.metrics.tlsAvailable
                             ? "Tap URL to copy · SAN-HTTPS active on :\(engine.metrics.httpsPort)"
                             : "Tap URL to copy · Local HTTP on :\(engine.metrics.httpPort)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(BeamPalette.onSurfaceVariant)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if let qr = QRGenerator.make(from: engine.instantHTTPURL) {
                        Image(uiImage: qr)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 64, height: 64)
                            .padding(5)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
                .padding(12)
                .background(BeamPalette.containerLow)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))

                Divider().background(BeamPalette.outlineVariant)

                HStack(spacing: 8) {
                    quickStep(num: "1. Open", desc: "Link on PC")
                    quickStep(num: "2. Pick", desc: "Folder or ZIP")
                    quickStep(num: "3. Beam", desc: "Resumes anytime")
                }
            } else {
                Text("Connect both devices to the same Wi‑Fi — or turn ON Personal Hotspot in iOS Settings (Mobile Data can stay OFF) and connect your Windows PC directly.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
            }
        }
        .padding(16)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
    }

    private func quickStep(num: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(num)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(BeamPalette.neon)
            Text(desc)
                .font(.system(size: 11.5))
                .foregroundStyle(BeamPalette.onSurfaceVariant)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var afterTransferModeCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("After-Transfer Mode")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(BeamPalette.onSurface)
                Spacer()
                Text("Synced with PC")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
            }

            HStack(spacing: 4) {
                segmentedTab(title: "Copy Only (Default)", selected: !engine.enableSpaceCleanup) {
                    engine.enableSpaceCleanup = false
                }
                segmentedTab(title: "Copy + Free Space", selected: engine.enableSpaceCleanup) {
                    engine.enableSpaceCleanup = true
                }
            }
            .padding(4)
            .background(BeamPalette.container)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))

            Text(engine.enableSpaceCleanup
                 ? "Tracks items verified byte-for-byte on PC and unlocks Verified Space Cleanup."
                 : "Read-only safe: keeps all originals untouched on iPhone and never prompts for deletion.")
                .font(.system(size: 12))
                .foregroundStyle(BeamPalette.onSurfaceVariant)
        }
        .padding(16)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
    }

    private func segmentedTab(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(selected ? BeamPalette.containerLowest : Color.clear)
                .foregroundStyle(selected ? BeamPalette.onSurface : BeamPalette.onSurfaceVariant)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(selected ? BeamPalette.outlineVariant : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    private var verifiedCleanupCard: some View {
        let sizeLabel = ByteCountFormatter.string(fromByteCount: engine.verifiedBytes, countStyle: .file)
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Verified Space Cleanup")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(BeamPalette.onSurface)
                Spacer()
                Text(sizeLabel)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(BeamPalette.error)
            }
            Text("\(engine.verifiedCount.formatted()) items confirmed byte-for-byte on PC disk. Moves only verified items to iOS Recently Deleted (30-day safety net).")
                .font(.system(size: 12))
                .foregroundStyle(BeamPalette.onSurfaceVariant)

            HStack(spacing: 8) {
                Button {
                    showConfirmDelete = true
                } label: {
                    Text("Free Up \(sizeLabel)")
                        .font(.system(size: 13.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(BeamPalette.error)
                        .foregroundStyle(BeamPalette.onNeon)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Button {
                    engine.dismissVerifiedCleanup()
                } label: {
                    Text("Keep on iPhone")
                        .font(.system(size: 13.5, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(BeamPalette.containerLow)
                        .foregroundStyle(BeamPalette.onSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                }
            }
        }
        .padding(16)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.error, lineWidth: 1))
    }

    private var liveTelemetryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Live Link Telemetry")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(BeamPalette.onSurface)
                Spacer()
                Text(engine.metrics.connectedClient ?? "Waiting for PC…")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(engine.metrics.connectedClient != nil ? BeamPalette.neon : BeamPalette.onSurfaceVariant)
            }

            HStack(spacing: 8) {
                statTile(
                    label: "Speed",
                    value: String(format: "%.1f MB/s", engine.metrics.throughputBytesPerSec / 1_048_576.0),
                    highlight: engine.metrics.throughputBytesPerSec > 0
                )
                statTile(
                    label: "Sent",
                    value: ByteCountFormatter.string(fromByteCount: engine.metrics.bytesSentSession, countStyle: .file),
                    highlight: false
                )
                statTile(
                    label: "Streams",
                    value: "\(engine.metrics.activeStreams) active",
                    highlight: engine.metrics.activeStreams > 0
                )
            }
        }
        .padding(16)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
    }

    private func statTile(label: String, value: String, highlight: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(BeamPalette.onSurfaceVariant)
            Text(value)
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(highlight ? BeamPalette.neon : BeamPalette.onSurface)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(BeamPalette.containerLow)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private var librarySummaryCard: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(UIDevice.current.name) Library")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(BeamPalette.onSurface)
                Text("\(engine.summary.photoCount.formatted()) photos · \(engine.summary.videoCount.formatted()) videos · \(ByteCountFormatter.string(fromByteCount: engine.summary.totalBytes, countStyle: .file))")
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            Spacer()
            Button {
                Task { await engine.rescanLibrary() }
            } label: {
                HStack(spacing: 6) {
                    if engine.isRescanning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(BeamPalette.neon)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text(engine.isRescanning ? "Scanning…" : "Rescan")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(BeamPalette.containerLow)
                .foregroundStyle(BeamPalette.onSurface)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
            }
            .disabled(engine.isRescanning)
        }
        .padding(16)
        .background(BeamPalette.containerLowest)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
    }

    private var hotspotProTipCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "personalhotspot")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(BeamPalette.neon)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("Personal Hotspot Pro-Tip")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(BeamPalette.onSurface)
                Text("Turn Mobile Data OFF and Personal Hotspot ON, then connect your Windows laptop. Creates a direct Wi‑Fi radio link with zero router bottleneck and 0 KB internet.")
                    .font(.system(size: 12))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .background(BeamPalette.container)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
    }

    // MARK: - ND Labs Remote Deactivation / Forced Update Lockout Screen

    private var ndLabsLockoutView: some View {
        let title: String
        let message: String
        let actionLabel: String
        let actionURLString: String

        switch engine.controlEvaluation {
        case .blockedDeactivated(let t, let m, let u):
            title = t
            message = m
            actionLabel = "Visit ND Labs Portal"
            actionURLString = u
        case .blockedForceUpdate(let cur, let req, let latest, let u, let notes):
            title = "Update Required (Beam v\(latest))"
            message = "Installed version v\(cur) is below the minimum supported release (v\(req)). \(notes ?? "Download the latest verified build from ND Labs to continue.")"
            actionLabel = "Download Beam v\(latest)"
            actionURLString = u
        case .allowed:
            title = ""
            message = ""
            actionLabel = "Open ND Labs"
            actionURLString = "https://neurodevlabs.cloud/beam/"
        }

        return VStack(alignment: .leading, spacing: 18) {
            topHeader(showSettingsButton: false, trailingBadge: "ND Labs Control")

            Spacer()

            VStack(alignment: .leading, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(BeamPalette.errorContainer)
                        .frame(width: 56, height: 56)
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(BeamPalette.error)
                }

                Text(title)
                    .font(.system(size: 23, weight: .bold))
                    .foregroundStyle(BeamPalette.onSurface)

                Text(message)
                    .font(.system(size: 14))
                    .foregroundStyle(BeamPalette.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)

                if let url = URL(string: actionURLString) {
                    Link(destination: url) {
                        HStack {
                            Image(systemName: "arrow.up.right.square")
                            Text(actionLabel)
                                .font(.system(size: 14.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(BeamPalette.neon)
                        .foregroundStyle(BeamPalette.onNeon)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }

                Button {
                    engine.refreshControlNow()
                } label: {
                    HStack(spacing: 8) {
                        if engine.isCheckingControl {
                            ProgressView()
                                .controlSize(.small)
                                .tint(BeamPalette.neon)
                        }
                        Text(engine.isCheckingControl ? "Checking ND Labs…" : "Re-check Status with ND Labs")
                            .font(.system(size: 13.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(BeamPalette.containerLowest)
                    .foregroundStyle(BeamPalette.onSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))
                }
                .disabled(engine.isCheckingControl)
            }
            .padding(18)
            .background(BeamPalette.containerLowest)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(BeamPalette.outlineVariant, lineWidth: 1))

            Spacer()

            ndLabsSignatureFooter
        }
    }

    // MARK: - Screen 4: Stitch Settings Sheet

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Verified-Only Space Cleanup", isOn: $engine.enableSpaceCleanup)
                        .tint(BeamPalette.neon)
                } header: {
                    Text("After Transfer")
                } footer: {
                    Text("OFF by default (Copy Only). Turn ON to unlock Free Up Space after your PC verifies each file on disk.")
                }

                Section("Security") {
                    Toggle("Require 4-Digit PIN", isOn: $engine.requirePIN)
                        .tint(BeamPalette.neon)
                    if engine.requirePIN {
                        HStack {
                            Text("Active Pairing PIN")
                            Spacer()
                            Text(engine.pin)
                                .font(.system(.body, design: .monospaced).bold())
                            Button("Rotate PIN") { engine.rotatePIN() }
                                .buttonStyle(.bordered)
                        }
                    }
                    if engine.metrics.tlsAvailable {
                        LabeledContent("Offline TLS (:8443 SHA-256)", value: engine.metrics.tlsFingerprint)
                            .font(.caption.monospaced())
                    }
                }

                Section {
                    Toggle("Fetch iCloud-Offloaded Originals", isOn: $engine.allowCloudOriginals)
                        .tint(BeamPalette.neon)
                } header: {
                    Text("iCloud Originals")
                } footer: {
                    Text("Keep OFF for 100% offline local transfers. Turn ON only if older items are offloaded to iCloud.")
                }

                Section {
                    LabeledContent("Publisher", value: "Product of ND Labs")
                    LabeledContent("Installed Version", value: "v\(engine.remoteControl.versionString)")
                    LabeledContent("Latest ND Labs Release", value: "v\(engine.controlConfig.latestVersion)")
                    Button {
                        engine.refreshControlNow()
                    } label: {
                        HStack(spacing: 8) {
                            Text(engine.isCheckingControl ? "Checking ND Labs…" : "Check for Updates / Sync Policy")
                            if engine.isCheckingControl {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(engine.isCheckingControl)
                    if let url = URL(string: "https://neurodevlabs.cloud/beam/") {
                        Link("Open neurodevlabs.cloud/beam", destination: url)
                    }
                } header: {
                    Text("ND Labs Control & Updates")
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

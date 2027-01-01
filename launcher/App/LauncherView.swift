// SPDX-FileCopyrightText: Copyright 2026 Mark Hall
// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

struct LauncherView: View {
    /// The window's content size (main.swift).
    static let size = CGSize(width: 920, height: 730)

    @ObservedObject var model: LauncherModel

    private enum Page: Hashable { case general, saves, advanced, controls, online }
    @State private var page = Page.general

    var body: some View {
        VStack(spacing: 0) {
            // Two pages of two columns each so the whole window fits a 13" MacBook Air (1440 x 900
            // points, Dock shown) without scrolling, even with every optional row showing.
            // Not a TabView: on macOS 26.0.1 switching back to a tab re-inserts its cached view
            // graph and SwiftUI's accessibility nodes loop on a dependency cycle, printing it
            // forever with the window frozen (#47, sampled by the reporter).
            Picker("", selection: $page) {
                Text("General").tag(Page.general)
                Text("Saves & Folders").tag(Page.saves)
                Text("Advanced").tag(Page.advanced)
                Text("Controls").tag(Page.controls)
                Text("Online").tag(Page.online)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.top, 10)
            Group {
                switch page {
                case .general: general
                case .saves: SavesView(model: model)
                case .advanced: advanced
                case .controls: ControlsView(model: model)
                case .online: onlineTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .disabled(model.running)
            Divider()
            HStack(spacing: 12) {
                Button("Mods & Cheats…") { ModsWindow.show(launcher: model) }
                Text(model.modsSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Toggle("Show launcher every time", isOn: $model.config.showLauncher)
                    .disabled(model.running)
                UpdateBadge(updater: model.updater)
                Spacer()
                // (Folders live on their own page: say why Play is off from any page.)
                if page != .saves, !model.running, !model.checkingGame, model.gameProblem != nil || model.config.gameDir == nil {
                    Button("Choose the game folder…") { page = .saves }
                        .buttonStyle(.link)
                        .foregroundStyle(.red)
                }
                if let progress = model.benchmark.progress {
                    Text(progress).foregroundStyle(.secondary).lineLimit(1)
                } else if let message = model.exitMessage {
                    Text(message).foregroundStyle(.red).lineLimit(2)
                    if model.crashReport != nil {
                        Button("Crash Report…") { model.showingCrashReport = true }
                    } else {
                        Button("Show Log", action: model.showLog)
                    }
                }
                if model.running && model.canStop {
                    Text(model.stopping ? "Stopping…" : "Game running")
                        .foregroundStyle(.secondary)
                    Button(action: { model.stop() }) {
                        Label("Stop", systemImage: "stop.fill").frame(minWidth: 80)
                    }
                    .controlSize(.large)
                    .disabled(model.stopping)
                    .help("Close the running game. Use the game's Exit Game menu first to finish saving.")
                } else {
                    Button("Benchmark…") { model.startBenchmark() }
                        .controlSize(.large)
                        .disabled(!model.canPlay)
                        .help(model.benchmarkProblem ?? "Measures how the game runs on this Mac: about 6 minutes, with its own save and settings")
                    if model.isBetaApp, model.otherApp != nil {
                        Button(model.isBetaApp ? "Play Regular Version" : "Play Beta", action: model.playOtherApp)
                            .controlSize(.large)
                            .disabled(model.running)
                            .help(model.isBetaApp ? "Start the regular Bloodborne app's version instead (this window closes)."
                                  : "Start the online play beta (Bloodborne Beta, next to this app) instead; this window closes.")
                    }
                    Button(action: model.play) {
                        Text(model.running ? "Running…" : model.isBetaApp ? "Play Beta" : "Play").frame(minWidth: 80)
                    }
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.large)
                    .disabled(!model.canPlay)
                }
            }
            .padding()
        }
        .frame(width: LauncherView.size.width, height: LauncherView.size.height)
        .sheet(isPresented: $model.showingCrashReport) {
            if let report = model.crashReport {
                CrashReportView(report: report, model: model)
            }
        }
        // (A second .sheet on the same view would never show: SwiftUI presents one per view.)
        .background {
            Color.clear.sheet(isPresented: Binding(get: { model.updater.showing }, set: { if !$0 { model.updater.dismiss() } })) {
                UpdateView(model: model, updater: model.updater)
            }
        }
        .background {
            Color.clear.sheet(isPresented: Binding(get: { model.benchmark.showingResult }, set: { model.benchmark.showingResult = $0 })) {
                if let result = model.benchmark.result {
                    BenchmarkResultView(result: result, runner: model.benchmark)
                }
            }
        }
    }

    private var general: some View {
        HStack(alignment: .top, spacing: 0) {
            Form {
                Section("Display") {
                    Toggle("Ultrawide or 16:10", isOn: $model.settings.ultrawide)
                    if model.settings.ultrawide {
                        Picker("Resolution", selection: $model.settings.wideOutput) {
                            ForEach(Resolution.ultrawideOutputs, id: \.self) { Text(Resolution.wideLabel($0)).tag($0) }
                        }
                        if let warning = Resolution.ultrawideMemoryWarning(model.settings.wideOutput,
                            memoryBytes: ProcessInfo.processInfo.physicalMemory) {
                            Text(warning).font(.caption).foregroundStyle(.orange)
                        }
                        Text("Native resolution. Uses your existing game UI; no UI files are installed.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Output resolution", selection: $model.settings.output) {
                            ForEach(model.outputChoices, id: \.self) { Text($0.description).tag($0) }
                        }
                    }
                    Picker("Window", selection: $model.settings.fullscreen) {
                        Text("Windowed").tag(false)
                        Text("Full screen").tag(true)
                    }
                    .pickerStyle(.segmented)
                    if model.showsDisplayChoice {
                        Picker("Display", selection: $model.settings.display) {
                            Text("Main display").tag(String?.none)
                            ForEach(model.displayChoices) { Text($0.name).tag(Optional($0.uuid)) }
                        }
                        Text("The game opens on this display, in a window or full screen. If it isn't connected, the main display is used.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Frame rate cap", selection: $model.settings.frameCap) {
                        ForEach(FrameCap.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    if model.settings.frameCap.rawValue > 60 {
                        Text("Above 60 FPS is experimental: the game was made for 30. 120 needs a 120 Hz display.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Game timing", selection: $model.settings.gameTiming) {
                        ForEach(GameTiming.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .disabled(!model.settings.frameCap.hasFixedSteps)
                    Text(model.settings.frameCap.hasFixedSteps
                         ? "Fixed steps: the game advances the same amount every frame, as on the PS4. If a scene can't hold the cap it slows down a little. Variable: keeps full speed when frames are late, but uneven frames can drop you through moving lifts and floors. Applies at the next start."
                         : "\(model.settings.frameCap.label) FPS always uses variable timing: there is no fixed-step patch for it. Uneven frames can drop you through moving lifts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Upscaler") {
                    if model.settings.ultrawide {
                        Text("Ultrawide runs at the selected native resolution, with upscaling off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Upscaler", selection: $model.settings.upscaler) {
                        ForEach(model.upscalerChoices) { Text($0.label).tag($0) }
                    }
                    .disabled(model.settings.ultrawide)
                    if model.settings.upscaler == .metalfx_spatial {
                        Text("Spatial: lighter on the GPU, shimmers more in motion.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if model.settings.upscaler == .metalfx {
                        Text("MetalFX temporal: recommended for a steadier image in motion.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("Quality", selection: $model.settings.preset) {
                        ForEach(Resolution.presetNames.indices, id: \.self) { Text(Resolution.presetNames[$0]).tag($0) }
                    }
                    .disabled(model.settings.ultrawide || !model.settings.upscaler.usesPreset)
                    LabeledContent("Renders", value: "\(model.settings.renderSize) → \(model.settings.displayOutput)")
                    if model.settings.upscaler != .off {
                        Toggle("Sharpening", isOn: $model.settings.sharpen)
                        if model.settings.sharpen {
                            Slider(value: $model.settings.sharpness, in: 0...2) { Text("Strength") }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Form {
                if showsBetaRetirement {
                    betaRetirement
                }
                Section("Effects") {
                    ForEach(GameSettings.visualEffects) { effect in
                        Toggle(effect.label, isOn: effectBinding(effect.key))
                    }
                    Toggle("Show FPS", isOn: $model.settings.showFPS)
                }
                Section("Ray tracing") {
                    Picker("Ray tracing", selection: $model.settings.rayTracing) {
                        Text("Auto (\(rtSupport.autoStartsOn ? "on" : "off") for this Mac)").tag(RayTracing.auto)
                        Text("On").tag(RayTracing.on)
                        Text("Off").tag(RayTracing.off)
                    }
                    Picker("Quality", selection: $model.settings.rayTracingPreset) {
                        ForEach(RayTracingQuality.allCases) { Text($0.label).tag($0) }
                    }
                    Toggle("Ambient occlusion", isOn: $model.settings.ambientOcclusionOn)
                    Toggle("Lamp shadows", isOn: $model.settings.lampShadowsOn)
                    if model.settings.ambientOcclusionOn {
                        Slider(value: $model.settings.rayTracingAOStrength, in: 0...1) { Text("Occlusion strength") }
                    }
                    Text(rtSupport == .unsupported ? "Needs an M3 or newer Mac." : "\(model.settings.rayTracingQuality.hint) Picking a quality resets the two switches. Press F10 in the game to compare.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    // (The ray tracer reads the positions object motion stores, and object
                    // motion runs only with an upscaler: vk_rasterizer.cpp, backlog Mac GUI.)
                    if rtSupport != .unsupported, model.settings.rayTracing != .off, model.settings.upscaler == .off {
                        Text("Ray tracing needs an upscaler: with Upscaler set to Off it does not run. Choose one under Upscaler.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .disabled(rtSupport == .unsupported)
            }
            .formStyle(.grouped)
        }
    }

    private let rtSupport = RtSupport.current()

    /// Since 0.7.0 online play is in this app: Bloodborne Beta, if still installed next to it, and
    /// the beta's own copy of the saves, if it played one.
    private var showsBetaRetirement: Bool { !model.isBetaApp && (model.otherApp != nil || model.betaSavesToOffer != nil) }

    @ViewBuilder private var betaRetirement: some View {
        Section("Bloodborne Beta") {
            Label("Online play is now part of Bloodborne", systemImage: "globe")
                .font(.headline)
            Text("Set it up on the Online tab. Bloodborne Beta is no longer needed.")
                .font(.callout)
            if model.betaSavesToOffer != nil {
                Text("The beta played its own copy of your saves.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Use the Beta's Saves…", action: model.useBetaSaves)
                    .disabled(model.running)
            }
            if model.otherApp != nil {
                Button("Move Bloodborne Beta to the Trash…", action: model.retireBeta)
                    .disabled(model.running)
            }
        }
    }

    /// The in-game menu's Graphics and Advanced options (gpu/shim/bbport_overlay.cpp), same wording.
    private var advanced: some View {
        let upscaler = model.settings.upscaler
        let temporal = upscaler != .off && upscaler != .taa // FSR and MetalFX use the reactive mask
        return HStack(alignment: .top, spacing: 0) {
            Form {
                Section("Detail") {
                    Picker("Model detail", selection: $model.settings.modelDetail) {
                        ForEach(ModelDetail.allCases) { Text($0.label).tag($0) }
                    }
                    Text("Distance at which characters and objects switch to simpler models.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Live resolution changes", selection: $model.settings.liveResolution) {
                        ForEach(LiveResolution.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("On: output resolution and quality change in the game without a restart, but post-processing stays at 1080p (slower). Off: everything renders at the chosen size. Scene resolutions above 1080p always use it.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Avoid white scenes (MetalFX)", isOn: $model.settings.metalfxWhiteSceneFix)
                    Text("For MetalFX output above 1080p. Keeps post-processing at 1080p to avoid white scenes, but can reduce performance. Requires a restart.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Shader compilation") {
                    Picker("New shaders", selection: $model.settings.shaderCompile) {
                        ForEach(ShaderCompile.allCases) { Text($0.label).tag($0) }
                    }
                    Text("Shaders the game hasn't used on this Mac before compile in the background. Shaders seen before load at start either way.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Performance") {
                    Toggle("Texture compression", isOn: $model.settings.textureCompression)
                    Text("Lets the GPU compress the game's textures and render targets without any loss of quality. They take less memory bandwidth, which is the main limit on base and Pro chips: up to 40% more FPS there, less on Max and Ultra chips. Turn it off if you see wrong colours or broken textures. Applies at the next start.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Startup and debugging") {
                    Toggle("Skip intro videos", isOn: effectBinding("skip_intro"))
                    Toggle("Metal Performance HUD", isOn: $model.settings.metalHUD)
                        .help("Apple's Metal HUD: FPS, GPU time and frame pacing, top right")
                    ForEach(GameSettings.debugEffects) { effect in
                        Toggle(effect.label, isOn: effectBinding(effect.key))
                    }
                    Text("Free camera: hold Cross and press L3 (keyboard: Space + Z). Debug menu: left touchpad / Tab; needs DbgFont14h.ccm and DbgFont14h.tpf in dvdroot_ps4/font from Nexus mod #253.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Form {
                Section("Upscaler") {
                    if upscaler == .off {
                        Text("Choose an upscaler on the General tab to adjust these options.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Group {
                        Toggle("Subpixel jitter", isOn: $model.settings.jitter)
                            .help("Offsets each frame by a fraction of a pixel so the upscaler gathers more detail over time.")
                        Toggle("Character motion vectors", isOn: $model.settings.objectMotion)
                            .help("Precise vectors for animated objects: clothing and weapons break up less in motion.")
                    }
                    .disabled(upscaler == .off)
                }
                Section("Reactive mask") {
                    if !temporal {
                        Text(upscaler == .taa ? "TAA doesn't use a reactive mask. Choose FSR or MetalFX to adjust it."
                                              : "Choose FSR or MetalFX on the General tab to adjust these options.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Group {
                        Toggle("Enable mask", isOn: $model.settings.reactive)
                        Text("Marks transparent effects (particles, haze) so the upscaler relies less on previous frames. Less trailing behind effects, but shimmering returns beneath them.")
                            .font(.caption).foregroundStyle(.secondary)
                        Group {
                            Slider(value: $model.settings.reactiveScale, in: 0...4) { Text("Scale") }
                            Slider(value: $model.settings.reactiveThreshold, in: 0...1) { Text("Threshold") }
                            Slider(value: $model.settings.reactiveMax, in: 0...1) { Text("Maximum") }
                        }
                        .disabled(!model.settings.reactive)
                    }
                    .disabled(!temporal)
                }
            }
            .formStyle(.grouped)
        }
    }

    private func effectBinding(_ key: String) -> Binding<Bool> {
        Binding(get: { model.effect(key) }, set: { model.setEffect(key, $0) })
    }

    /// Online play: the bbport.ini keys scripts/launch_settings.sh reads (docs/ONLINE.md).
    private var onlineTab: some View {
        Form {
            Section("Online play") {
                Toggle("Play online", isOn: $model.online.online)
                Text("Messages, bloodstains and ghosts come from the community server; bells and summons go through the co-op pool below. Off, the game never touches the network. Setup and troubleshooting: docs/ONLINE.md.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Co-op pool") {
                Picker("Pool", selection: $model.online.pool) {
                    ForEach(OnlinePool.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                if model.online.pool == .huntersdream {
                    huntersDreamRows
                }
            }
            if model.online.pool == .shadnet {
                shadnetWarning
                Section("shadNet account") {
                    shadnetRows
                }
                .disabled(!model.online.shadnetAccepted)
            }
            Section("Connection") {
                Toggle("Ask the router to forward the co-op port (UPnP)", isOn: $model.online.upnp)
                Text("On by default: while the game runs on the shadNet pool, the router forwards the co-op UDP port to this Mac (an hour at a time, renewed; removed on exit). Off, forward the port by hand if bells are not answered.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Co-op UDP port", text: $model.p2pPortText)
                    .onChange(of: model.p2pPortText) { _, text in
                        let digits = String(text.filter { $0.isASCII && $0.isNumber }.prefix(5))
                        if digits != text { model.p2pPortText = digits }
                    }
                Text(portValid ? "3658 is the PlayStation 4's port; 0 picks any free port. A busy port falls back to a free one."
                               : "A port is a number from 0 to 65535.")
                    .font(.caption).foregroundStyle(portValid ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
            }
            if let problem = model.onlineProblem {
                Text(problem).foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
    }

    private var portValid: Bool { OnlineSettings.port(from: model.p2pPortText) != nil }

    @ViewBuilder private var huntersDreamRows: some View {
        if model.signedIn {
            HStack {
                Text("Account")
                Spacer()
                Text("Signed in as \(model.online.thdOnlineId)").foregroundStyle(.secondary)
                Button("Sign Out", action: model.signOut)
            }
            Text("bbhost and Windows-port players are on this pool; it works through any router.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            switch model.signIn {
            case .idle, .failed:
                HStack {
                    Text("Account")
                    Spacer()
                    Text("Not signed in").foregroundStyle(.secondary)
                    Button("Sign in with Discord…", action: model.startSignIn)
                }
                Text("Free: links a Discord account the way the Windows port's launcher does. bbhost and Windows-port players are on this pool; it works through any router.")
                    .font(.caption).foregroundStyle(.secondary)
                if case let .failed(message) = model.signIn {
                    Text("The sign-in failed: \(message)").font(.caption).foregroundStyle(.red)
                }
            case .starting:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Asking \(model.communityServer) for a code…")
                    Spacer()
                    Button("Cancel", action: model.cancelSignIn)
                }
            case let .waiting(page, code):
                Text("Open the page, sign in with Discord and enter this code:")
                HStack(spacing: 12) {
                    Text(code).font(.system(.title2, design: .monospaced)).textSelection(.enabled)
                    Button("Copy Code") { model.copyToPasteboard(code) }
                    Spacer()
                    Link(page.absoluteString, destination: page).lineLimit(1).truncationMode(.middle)
                    Button("Open Page") { NSWorkspace.shared.open(page) }
                }
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for the approval…")
                    Spacer()
                    Button("Cancel", action: model.cancelSignIn)
                }
            }
        }
    }

    /// shadNet is opt-in: its protocol sends the password in clear, so the player reads why and
    /// accepts it before the account is used (`shadnet_insecure_ok=1`, launch_settings.sh).
    private var shadnetWarning: some View {
        Section("shadNet: read this first") {
            Label {
                Text("shadNet sends your password unencrypted").font(.headline)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            }
            Text("The shadNet protocol has no encryption. Your account name and password travel to the shadNet server as plain text, so anyone who can see your network traffic (public or shared Wi-Fi, your network provider, anything between you and the server) can read them.")
            Text("Make a shadNet account just for this game, with a username and password you have never used anywhere else: not your Apple Account, email, PlayStation, Discord, Steam or any other account. If you have used this password anywhere else, change it there.")
                .fontWeight(.semibold)
            Text("The Hunter's Dream pool doesn't have this problem: it signs in with Discord over an encrypted connection and never sees a password.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("I understand: use shadNet, with a password I use nowhere else", isOn: $model.online.shadnetAccepted)
        }
    }

    @ViewBuilder private var shadnetRows: some View {
        TextField("Server", text: $model.online.shadnetServer, prompt: Text(OnlineSettings.defaultShadnetServer))
        TextField("Account name", text: $model.online.shadnetNpid, prompt: Text("Your shadNet online id"))
            .onChange(of: model.online.shadnetNpid) { model.refreshSecretState() }
        SecureField("Password", text: $model.newShadnetPassword,
                    prompt: Text(model.shadnetPasswordStored ? "Stored in your keychain; type to replace it" : "Kept in your login keychain"))
            .disabled(model.online.shadnetNpid.trimmingCharacters(in: .whitespaces).isEmpty)
        if model.online.shadnetAccepted && model.online.online
            && model.online.shadnetNpid.trimmingCharacters(in: .whitespaces).isEmpty {
            Label("No account yet: the game will say you are not signed in to the PlayStation Network. Enter your shadNet account name, then the password.",
                  systemImage: "exclamationmark.circle")
                .font(.caption).foregroundStyle(.red)
        }
        Text(model.online.shadnetAccepted
             ? "Register at shadnet.shadps4.net. The password goes to your login keychain when the settings are saved (Play, or quitting), never into the file or the log."
             : "Off until you accept the warning above: the game won't sign in to shadNet.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

struct FolderRow: View {
    let title: String
    let path: String
    let problem: String?
    let choose: () -> Void
    let reset: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Button("Choose…", action: choose)
                Button("Reset to Default", action: reset)
            }
            Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .lineLimit(1).truncationMode(.middle).help(path)
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.red)
            }
        }
    }
}

/// The game stopped with an error: what happened, and a report ready to paste into an issue.
private struct CrashReportView: View {
    let report: CrashReport
    @ObservedObject var model: LauncherModel
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Bloodborne stopped").font(.title2.bold())
            Text(report.summary)
            Text("Please report it so it can be fixed: Report on GitHub opens a new issue with this report filled in, and shows a diagnostics zip (the full log and macOS's crash reports) to drag onto it. Nothing is sent until you submit the issue. Your home folder is shown as ~; other paths (a drive under /Volumes) appear as they are.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                Text(report.report)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 8) {
                if model.preparingCrashBundle {
                    ProgressView().controlSize(.small)
                    Text("Collecting macOS's crash reports and the log…").font(.caption).foregroundStyle(.secondary)
                } else if let bundle = model.crashBundle {
                    Image(systemName: "doc.zipper").foregroundStyle(.secondary)
                    Text("Diagnostics: \(bundle.lastPathComponent)").font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button("Show in Finder") { model.showCrashBundle(bundle) }.controlSize(.small)
                }
            }
            HStack {
                Button("Show Log in Finder", action: model.showLog)
                Spacer()
                if copied {
                    Text("Copied").foregroundStyle(.secondary)
                }
                Button("Copy Report") {
                    model.copyCrashReport()
                    copied = true
                }
                Button("Report on GitHub") {
                    model.reportOnGitHub()
                    copied = true
                }
                .disabled(model.preparingCrashBundle) // (a few seconds: the zip goes with the issue)
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 760, height: 560)
    }
}

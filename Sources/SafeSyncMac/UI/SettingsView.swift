import SwiftUI
import AppKit

public struct SettingsView: View {
    @ObservedObject var appState: AppState
    @State private var selectedTab = 0
    @State private var newProfileName = ""
    @State private var newProfileEngine: SyncEngineType = .rcloneGDrive
    @State private var newProfileEmail = ""
    @State private var newProfileRemote = ""
    @State private var newProfileLocalPath = ""
    @State private var newProfileRemotePath = ""
    @State private var newProfileMode: SyncMode = .localToRemoteDev
    @State private var rcloneOverrideInput = ""
    @State private var megaOverrideInput = ""

    public var body: some View {
        TabView(selection: $selectedTab) {
            profilesTab
                .tabItem { Label("Profili", systemImage: "folder.badge.gearshape") }
                .tag(0)

            queueTab
                .tabItem { Label("Coda & Quarantena", systemImage: "tray.full") }
                .tag(1)

            stubsTab
                .tabItem { Label("File Solo Cloud", systemImage: "icloud") }
                .tag(2)

            diagnosticsTab
                .tabItem { Label("Diagnostica", systemImage: "stethoscope") }
                .tag(3)
        }
        .padding(14)
        .frame(minWidth: 680, minHeight: 460)
        .onAppear {
            appState.refreshFromDisk()
            rcloneOverrideInput = appState.settings.rclonePathOverride ?? ""
            megaOverrideInput = appState.settings.megaBinDirOverride ?? ""
        }
    }

    // MARK: - Tab 1: Profili

    private var profilesTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Importa da MEGAsync / Google Drive") {
                    let count = appState.importFromHostApps()
                    appState.lastBannerMessage = count > 0
                        ? "Importati \(count) profili (disabilitati e in Dry-Run)."
                        : "Nessun nuovo profilo trovato."
                }
                Button("Esporta Template Cross-Mac") {
                    exportTemplatePanel()
                }
                Button("Importa Template Cross-Mac") {
                    importTemplatePanel()
                }
                Spacer()
            }

            if let msg = appState.lastBannerMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.orange)
            }

            List {
                ForEach(appState.profiles) { profile in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(profile.name) (\(profile.engine.displayName))")
                                .font(.headline)
                            Text("Locale: \(profile.localPath.isEmpty ? "(da assegnare)" : profile.localPath)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Text("Remoto: \(profile.remoteName):\(profile.remotePath) • \(profile.mode.italianLabel)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                            if let prog = appState.activeSyncProgress[profile.id] {
                                HStack(spacing: 6) {
                                    ProgressView(value: prog.fraction)
                                        .frame(width: 140)
                                        .controlSize(.small)
                                    Text("\(prog.completed)/\(prog.total) • \(prog.currentFile)")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer()
                        Picker("", selection: Binding(
                            get: { profile.mode },
                            set: { newMode in
                                var copy = profile
                                copy.mode = newMode
                                appState.updateProfile(copy)
                            }
                        )) {
                            ForEach(SyncMode.allCases) { m in
                                Text(m.italianLabel).tag(m)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 175)

                        Toggle("Watcher", isOn: Binding(
                            get: { profile.autoWatch },
                            set: { val in
                                appState.toggleProfileWatcher(profile, autoWatch: val)
                            }
                        ))
                        .toggleStyle(.checkbox)

                        Toggle("Dry-Run", isOn: Binding(
                            get: { profile.dryRun },
                            set: { val in
                                var copy = profile
                                copy.dryRun = val
                                appState.updateProfile(copy)
                            }
                        ))
                        .toggleStyle(.checkbox)

                        Button(profile.enabled ? "Pausa" : "Abilita") {
                            appState.toggleProfileEnabled(profile, enable: !profile.enabled)
                        }

                        Button(role: .destructive) {
                            appState.deleteProfile(profile)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 4)
                }
            }

            GroupBox("Nuovo Profilo (predefinito: disabilitato + Dry-Run)") {
                VStack(spacing: 8) {
                    HStack {
                        TextField("Nome", text: $newProfileName)
                        Picker("Motore", selection: $newProfileEngine) {
                            ForEach(SyncEngineType.allCases) { e in
                                Text(e.displayName).tag(e)
                            }
                        }
                        .frame(width: 200)
                        Picker("Modalità", selection: $newProfileMode) {
                            ForEach(SyncMode.allCases) { m in
                                Text(m.italianLabel).tag(m)
                            }
                        }
                        .frame(width: 210)
                    }
                    HStack {
                        TextField("Email account", text: $newProfileEmail)
                        TextField("Nome remote (es. gdrive_work)", text: $newProfileRemote)
                    }
                    HStack {
                        TextField("Percorso locale (es. /Users/.../Cartella)", text: $newProfileLocalPath)
                        TextField("Percorso remoto (es. /imac/DocumentsExt, NO URL https://)", text: $newProfileRemotePath)
                        Button("Aggiungi") {
                            guard !newProfileName.isEmpty else { return }
                            let trimmedRemote = newProfileRemotePath.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmedRemote.hasPrefix("http://") || trimmedRemote.hasPrefix("https://") {
                                appState.lastBannerMessage = "Il percorso remoto deve essere un percorso cartella (es. /imac/DocumentsExt), non un link https://..."
                                return
                            }
                            let p = SyncProfile(
                                name: newProfileName,
                                engine: newProfileEngine,
                                accountEmail: newProfileEmail,
                                remoteName: newProfileRemote.isEmpty ? (newProfileEngine == .mega ? "mega" : "gdrive") : newProfileRemote,
                                localPath: newProfileLocalPath,
                                remotePath: trimmedRemote,
                                mode: newProfileMode,
                                enabled: false,
                                dryRun: true
                            )
                            appState.updateProfile(p)
                            newProfileName = ""
                            newProfileLocalPath = ""
                            newProfileRemotePath = ""
                        }
                    }
                }
                .padding(6)
            }
        }
    }

    // MARK: - Tab 2: Coda & Quarantena

    private var queueTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Elementi in coda o quarantena: \(appState.queueItems.count)")
                    .font(.headline)
                Spacer()
                Button("Aggiorna") { appState.refreshFromDisk() }
            }
            ForEach(Array(appState.activeSyncProgress.values), id: \.profileId) { prog in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Sincronizzazione in corso: \(prog.completed) / \(prog.total)")
                            .font(.subheadline)
                        Spacer()
                        Text(String(format: "%.0f%%", prog.fraction * 100))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    ProgressView(value: prog.fraction)
                    Text(prog.currentFile)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(8)
                .background(Color.accentColor.opacity(0.08))
                .cornerRadius(6)
            }
            List(appState.queueItems) { item in
                HStack {
                    VStack(alignment: .leading) {
                        Text(item.relPath).font(.body)
                        Text("Stato: \(item.status.rawValue) • Tentativi: \(item.retries) • \(item.lastError ?? "-")")
                            .font(.caption)
                            .foregroundColor(item.status == .quarantined ? .red : .secondary)
                    }
                    Spacer()
                    if item.status == .quarantined {
                        Button("Riprova") {
                            appState.retryQuarantined(item)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 3: File Solo Cloud

    private var stubsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(String(format: "Spazio locale recuperato: %.2f MB", appState.totalReclaimedMB))
                    .font(.headline)
                Spacer()
                Button("Aggiorna") { appState.refreshFromDisk() }
            }
            List(appState.stubs) { stub in
                HStack {
                    VStack(alignment: .leading) {
                        Text(stub.relPath).font(.body)
                        Text(String(format: "Stato: %@ • %.2f MB", stub.state, Double(stub.sizeBytes) / 1_048_576.0))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if stub.state == "DEHYDRATED",
                       let prof = appState.profiles.first(where: { $0.id == stub.profileId }) {
                        Button("Scarica ora") {
                            let orig = URL(fileURLWithPath: prof.localPath).appendingPathComponent(stub.relPath)
                            appState.hydrateStubURL(CloudStubManager.stubURL(for: orig))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Diagnostica

    private var diagnosticsTab: some View {
        let locator = BinaryLocator(
            rcloneOverride: appState.settings.rclonePathOverride,
            megaBinDirOverride: appState.settings.megaBinDirOverride
        )
        let summary = locator.diagnosticsSummary()
        return VStack(alignment: .leading, spacing: 12) {
            GroupBox("Sistema & Risorse") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Architettura: \(BinaryLocator.currentArchitecture)")
                    Text(String(format: "RAM residente attuale: %.1f MB", AppState.currentResidentMemoryMB()))
                    Text("Machine ID: \(appState.settings.machineId)")
                    Text("Staging CoW APFS: attivo (clonefile)")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            GroupBox("Binari Motori") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("rclone: \(summary["rclone"] ?? "-")")
                    Text("mega-ls: \(summary["mega-ls"] ?? "-")")
                    Text("mega-sync: \(summary["mega-sync"] ?? "-")")
                    HStack {
                        TextField("Override percorso rclone", text: $rcloneOverrideInput)
                        TextField("Override cartella MEGAcmd", text: $megaOverrideInput)
                        Button("Salva") {
                            var s = appState.settings
                            s.rclonePathOverride = rcloneOverrideInput.isEmpty ? nil : rcloneOverrideInput
                            s.megaBinDirOverride = megaOverrideInput.isEmpty ? nil : megaOverrideInput
                            try? appState.configStore.saveSettings(s)
                            appState.refreshFromDisk()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
            }

            HStack {
                Button("Apri cartella script setup_engines.sh") {
                    if let resURL = Bundle.main.resourceURL {
                        NSWorkspace.shared.open(resURL)
                    }
                }
                Spacer()
            }
            Spacer()
        }
    }

    private func exportTemplatePanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "safesync_template.json"
        if panel.runModal() == .OK, let url = panel.url {
            try? appState.configStore.exportCrossMacTemplate(to: url)
        }
    }

    private func importTemplatePanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            _ = try? appState.configStore.importCrossMacTemplate(from: url)
            appState.refreshFromDisk()
        }
    }
}

import SwiftUI

public struct MenuBarView: View {
    @ObservedObject var appState: AppState
    let onOpenSettings: () -> Void

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.headline)
                Text("SafeSyncMac")
                    .font(.headline)
                Spacer()
                Text(BinaryLocator.currentArchitecture)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if let msg = appState.lastBannerMessage {
                Text(msg)
                    .font(.caption)
                    .foregroundColor(.orange)
                    .lineLimit(3)
            }

            if let name = appState.hydratingFileName, let prog = appState.hydrateProgress {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Scaricamento: \(name)")
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        Button("Annulla") {
                            appState.cancelHydration()
                        }
                        .font(.caption2)
                    }
                    ProgressView(value: prog)
                }
            }

            Divider()

            if appState.profiles.isEmpty {
                Text("Nessun profilo configurato.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ForEach(appState.profiles) { profile in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 4) {
                                    Text(profile.name)
                                        .font(.subheadline)
                                        .lineLimit(1)
                                    if profile.dryRun {
                                        Text("DRY-RUN")
                                            .font(.caption2)
                                            .padding(.horizontal, 4)
                                            .background(Color.yellow.opacity(0.25))
                                            .cornerRadius(3)
                                    }
                                }
                                Text("\((appState.statuses[profile.id] ?? .paused).italianLabel) • Watcher \(profile.autoWatch ? "ON" : "OFF")")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button {
                                appState.toggleProfileWatcher(profile, autoWatch: !profile.autoWatch)
                            } label: {
                                Image(systemName: profile.autoWatch ? "eye.fill" : "eye.slash")
                            }
                            .buttonStyle(.borderless)
                            .help(profile.autoWatch ? "Disattiva Watcher automatico" : "Attiva Watcher automatico")

                            Button(profile.enabled ? "Pausa" : "Attiva") {
                                appState.toggleProfileEnabled(profile, enable: !profile.enabled)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                appState.runSyncNow(profileId: profile.id)
                            } label: {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            .buttonStyle(.borderless)
                            .disabled(!profile.enabled)
                            .help("Sincronizza ora")
                        }
                        if let prog = appState.activeSyncProgress[profile.id] {
                            ProgressView(value: prog.fraction)
                                .controlSize(.small)
                            Text("\(prog.completed)/\(prog.total) — \(prog.currentFile)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Button("Impostazioni…") {
                    onOpenSettings()
                }
                Spacer()
                Button("Esci") {
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(12)
        .frame(width: 310)
        .onAppear {
            appState.refreshFromDisk()
        }
    }
}

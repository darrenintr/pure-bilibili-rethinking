//
//  PluginsSettingsView.swift
//  Paladala
//
//  Lists every plugin known to `PluginManager`, lets the user
//  toggle each, delete user-pasted ones, and add a new plugin
//  by pasting raw JSON. Built-in plugins live in the app
//  bundle and can't be deleted; their state is a
//  `UserDefaults` override keyed by `id` (handled by
//  `PluginManager.toggle(id:on:)`).
//

import SwiftUI

struct PluginsSettingsView: View {

    @ObservedObject private var manager = PluginManager.shared
    @State private var showingPasteSheet = false
    @State private var pasteText: String = ""
    @State private var pasteError: String?

    var body: some View {
        List {
            Section {
                if manager.plugins.isEmpty {
                    Text("尚未安裝任何外掛。貼上 JSON 即可加入。")
                        .font(PaladalaTheme.FontRole.bodySmall)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(manager.plugins) { plugin in
                        PluginRowView(
                            plugin: plugin,
                            onToggle: { isOn in
                                do {
                                    try manager.toggle(id: plugin.id, on: isOn)
                                } catch {
                                    pasteError = error.localizedDescription
                                }
                            }
                        )
                    }
                    .onDelete { offsets in
                        for offset in offsets {
                            let id = manager.plugins[offset].id
                            manager.delete(id: id)
                        }
                    }
                }
            } header: {
                Text("已安裝")
            } footer: {
                if let pasteError {
                    Text(pasteError)
                        .foregroundStyle(.red)
                }
            }

            Section {
                Button {
                    pasteText = ""
                    pasteError = nil
                    showingPasteSheet = true
                } label: {
                    Label("貼上 JSON 匯入", systemImage: "square.and.pencil")
                }
            }

            if !manager.loadErrors.isEmpty {
                Section("解析失敗") {
                    ForEach(manager.loadErrors, id: \.self) { line in
                        Text(line)
                            .font(PaladalaTheme.FontRole.bodySmall)
                            .foregroundStyle(.red)
                    }
                }
            }
        }
        .navigationTitle("外掛中心")
        .onAppear { manager.reload() }
        .sheet(isPresented: $showingPasteSheet) {
            pasteSheet
        }
    }

    @ViewBuilder
    private var pasteSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("將 JSON 貼上進下方文字框，然後點 新增。")
                    .font(PaladalaTheme.FontRole.bodySmall)
                    .foregroundStyle(.secondary)
                TextEditor(text: $pasteText)
                    .font(.system(.body, design: .monospaced))
                    .frame(minHeight: 220)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                if let pasteError {
                    Text(pasteError)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("匯入 JSON")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.common.cancel) { showingPasteSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("新增") {
                        do {
                            try manager.add(plainText: pasteText)
                            showingPasteSheet = false
                        } catch {
                            pasteError = error.localizedDescription
                        }
                    }
                    .disabled(pasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct BTRSettingsView: View {
    private enum ConnectionMode: Hashable {
        case automatic
        case manual
    }

    private static let projectURL = URL(string: "https://github.com/MrTangLuyao/Bilibili-thread-ripper")!

    @AppStorage(BTRSettings.enabledKey) private var isEnabled = true
    @AppStorage(BTRSettings.threadsKey) private var threads = 0
    @AppStorage(BTRSettings.lastManualKey) private var lastManualCount = 4

    var body: some View {
        List {
            Section {
                Toggle("啟用多連線加速", isOn: $isEnabled)
            } footer: {
                Text("將較大的影片片段分塊，透過多條連線同時下載。直播和離線播放不受影響。")
            }

            Section {
                Picker("連線模式", selection: connectionMode) {
                    Text("自動").tag(ConnectionMode.automatic)
                    Text("手動").tag(ConnectionMode.manual)
                }

                if threads != 0 {
                    Picker("每個片段的連線上限", selection: manualCount) {
                        ForEach(BTRSettings.manualRange, id: \.self) { count in
                            Text("\(count) 條").tag(count)
                        }
                    }
                }
            } footer: {
                if threads == 0 {
                    Text("優先直連。播放持續卡頓或直連失敗時，BTR 會接手，依片段大小和載入速度調整連線數。")
                } else {
                    Text("下次播放時套用。選擇 2 至 8 條可直接啟用並行下載。小片段會使用較少連線，選擇 1 條則不分塊。")
                }
            }
            .disabled(!isEnabled)

            Section("開源授權") {
                NavigationLink("檢視 MIT 授權全文") {
                    BTRLicenseView()
                }

                Link(destination: Self.projectURL) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Bilibili-thread-ripper")
                            Text("MrTangLuyao 與所有貢獻者 · MIT 授權")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityHint("在瀏覽器開啟 GitHub 專案")
            }
        }
        .paladalaListChrome()
        .navigationTitle("BTR 多連線加速")
    }

    private var connectionMode: Binding<ConnectionMode> {
        Binding {
            threads == 0 ? .automatic : .manual
        } set: { mode in
            switch mode {
            case .automatic:
                if threads != 0 {
                    lastManualCount = BTRSettings.clampedManualCount(threads)
                }
                threads = 0
            case .manual:
                if threads == 0 {
                    threads = BTRSettings.clampedManualCount(lastManualCount)
                }
            }
        }
    }

    private var manualCount: Binding<Int> {
        Binding {
            BTRSettings.clampedManualCount(threads)
        } set: { count in
            threads = count
            lastManualCount = count
        }
    }
}

private struct BTRLicenseView: View {
    private let licenseText = Bundle.main.url(forResource: "BTR-LICENSE", withExtension: nil)
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    var body: some View {
        ScrollView {
            Text(licenseText ?? "無法載入授權全文。")
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding()
        }
        .navigationTitle("MIT 授權")
    }
}

private struct PluginRowView: View {
    let plugin: Plugin
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(plugin.name)
                    .font(.body.weight(.semibold))
                Text(scopeLabel(plugin.scope))
                    .font(PaladalaTheme.FontRole.labelMono)
                    .foregroundStyle(.secondary)
                Text(sourceLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { plugin.enabled },
                set: { onToggle($0) }
            ))
            .labelsHidden()
        }
        .padding(.vertical, 4)
    }

    private var sourceLabel: String {
        switch plugin.origin {
        case .bundled: return "內建"
        case .disk: return "使用者匯入"
        case .none: return "—"
        }
    }

    private func scopeLabel(_ scopes: [PluginScope]) -> String {
        if scopes.isEmpty { return "無作用範圍" }
        let names = scopes.map { scopeLabel($0) }
        return names.joined(separator: " · ")
    }

    private func scopeLabel(_ scope: PluginScope) -> String {
        switch scope {
        case .sponsorblock: return "SponsorBlock"
        case .cdn: return "CDN 節點"
        case .danmaku: return "彈幕"
        case .brightness: return "螢幕調光"
        }
    }
}

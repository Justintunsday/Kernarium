// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import SwiftUI
import UIKit

/// Native iOS App Picker that replaces returning to the Android Launcher.
/// Lists installed and built-in Android apps with real icons, search, one-tap
/// direct launch, and one-tap copy of the `andarium://open` shortcut URL.
struct AndroidAppPickerSheet: View {
    @Environment(AppModel.self) private var model
    let openDesktop: () -> Void

    @State private var query = ""
    @State private var copiedAppID: String?

    var body: some View {
        NavigationStack {
            pickerContent
                .navigationTitle("Android 应用")
                .navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索应用或包名")
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("安卓桌面") {
                            openDesktop()
                        }
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            Task { await model.refreshAndroidAppsForPicker() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("刷新应用列表")

                        Button {
                            model.appPickerOpen = false
                            model.sessionSettingsOpen = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("设置")
                    }
                }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task {
            await model.refreshAndroidAppsForPicker()
        }
    }

    @ViewBuilder
    private var pickerContent: some View {
        let state = model.androidApps
        let installed = matching(state.installed)
        let builtIn = matching(state.builtIn)
        if state.apps.isEmpty {
            VStack(spacing: 12) {
                if state.refreshing {
                    ProgressView()
                    Text("正在读取已安装的安卓应用…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ContentUnavailableView(
                        "暂无可启动应用",
                        systemImage: "square.grid.2x2",
                        description: Text("等待 Android 启动完成后点击右上角刷新。")
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if installed.isEmpty && builtIn.isEmpty {
            ContentUnavailableView.search(text: query)
        } else {
            List {
                if state.refreshing {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在同步应用列表…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if !installed.isEmpty {
                    Section("已安装应用") {
                        ForEach(installed) { app in
                            appRow(app)
                        }
                    }
                }
                if !builtIn.isEmpty {
                    Section("系统应用") {
                        ForEach(builtIn) { app in
                            appRow(app)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(.compact)
        }
    }

    private func matching(_ apps: [AndroidApp]) -> [AndroidApp] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return apps }
        return apps.filter {
            $0.label.localizedStandardContains(trimmed)
                || $0.component.packageName.localizedStandardContains(trimmed)
        }
    }

    private func appRow(_ app: AndroidApp) -> some View {
        HStack(spacing: 12) {
            Button {
                model.appPickerOpen = false
                model.requestAndroidApp(app.component, label: app.label)
            } label: {
                HStack(spacing: 12) {
                    AndroidAppIconView(app: app, size: 42)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: app.label)
                            .font(.body)
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        Text(verbatim: app.component.packageName)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            Button {
                copyShortcutURL(for: app)
            } label: {
                Image(systemName: copiedAppID == app.id ? "checkmark.circle.fill" : "link.badge.plus")
                    .font(.body)
                    .foregroundStyle(copiedAppID == app.id ? Color.green : Color.accentColor)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("复制快捷指令链接")
        }
    }

    private func copyShortcutURL(for app: AndroidApp) {
        var components = URLComponents()
        components.scheme = "andarium"
        components.host = "open"
        components.queryItems = [
            URLQueryItem(name: "component", value: app.component.identifier),
            URLQueryItem(name: "label", value: app.label),
        ]
        if let urlString = components.string {
            UIPasteboard.general.string = urlString
            copiedAppID = app.id
            let targetID = app.id
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                if copiedAppID == targetID {
                    copiedAppID = nil
                }
            }
        }
    }
}

import SwiftUI

struct SettingsView: View {
    @ObservedObject var loc = LocalizationManager.shared
    @ObservedObject private var ignoreStore = ScanResultIgnoreStore.shared
    @StateObject private var updateService = UpdateCheckerService.shared
    @AppStorage("autoCheckUpdates") private var autoCheckUpdates = true
    @State private var showAISettings = false
    
    // Environment to close the sheet/window
    @Environment(\.presentationMode) var presentationMode
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text(t("设置", "設定", "Settings", "設定", "설정", "Настройки"))
                    .font(.title2)
                    .bold()
                Spacer()
                Button(action: {
                    presentationMode.wrappedValue.dismiss()
                }) {
                    Image(systemName: "xmark")
                        .foregroundColor(.gray)
                        .padding(5)
                        .background(Color.white.opacity(0.1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(20)
            .background(Color.black.opacity(0.2))
            
            // Content
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    
                    // App Info Section
                    VStack(alignment: .center, spacing: 12) {
                        Image(nsImage: NSImage(named: "AppIcon") ?? NSImage())
                            .resizable()
                            .frame(width: 80, height: 80)
                        
                        Text(loc.currentLanguage.productName)
                            .font(.headline)
                        
                        Text("\(t("版本", "版本", "Version", "バージョン", "버전", "Версия")) \(updateService.currentVersionDisplay)")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    
                    Divider().opacity(0.5)

                    VStack(alignment: .leading, spacing: 12) {
                        Text(t("Mac 优化智能体", "Mac 最佳化智慧代理", "Mac Optimization Agent", "Mac最適化エージェント", "Mac 최적화 에이전트", "Агент оптимизации Mac"))
                            .font(.headline)

                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(AIProviderSettingsStore.shared.activeProvider.displayName)
                                    .font(.system(size: 13, weight: .medium))
                                Text(t("配置服务地址、模型和 API Key", "設定服務位址、模型與 API Key", "Configure endpoint, model, and API key", "エンドポイント、モデル、APIキーを設定", "서비스 주소, 모델 및 API 키 설정", "Настройка адреса, модели и API-ключа"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button(t("打开设置", "開啟設定", "Open Settings", "設定を開く", "설정 열기", "Открыть настройки")) {
                                showAISettings = true
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                    }

                    Divider().opacity(0.5)

                    VStack(alignment: .leading, spacing: 12) {
                        Text(t("语言", "語言", "Language", "言語", "언어", "Язык"))
                            .font(.headline)

                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(loc.currentLanguage.displayName)
                                    .font(.system(size: 13, weight: .medium))
                                Text(t(
                                    "更改后立即应用到整个应用；系统权限文字会在重启后更新",
                                    "變更後會立即套用到整個應用程式；系統權限文字會在重新啟動後更新",
                                    "Changes apply immediately; system permission text updates after relaunch",
                                    "変更はすぐにアプリ全体へ反映されます。システム権限の表示は再起動後に更新されます",
                                    "변경 사항은 앱 전체에 즉시 적용되며 시스템 권한 문구는 재실행 후 업데이트됩니다",
                                    "Изменения применяются сразу; текст системных разрешений обновится после перезапуска"
                                ))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding(
                                get: { loc.currentLanguage },
                                set: { loc.setLanguage($0) }
                            )) {
                                ForEach(AppLanguage.allCases) { language in
                                    Text("\(language.flag) \(language.displayName)").tag(language)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 170)
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                    }

                    Divider().opacity(0.5)

                    exclusionsSection

                    Divider().opacity(0.5)

                    updateSection
                }
                .padding(24)
            }
        }
        .frame(width: 560, height: 620)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            DispatchQueue.main.async {
                AppMenuLocalizer.apply(loc.currentLanguage)
            }
            if autoCheckUpdates && updateService.state == .notChecked && !updateService.isChecking {
                Task {
                    await updateService.checkForUpdates()
                }
            }
        }
        .sheet(isPresented: $showAISettings) {
            AIAssistantSettingsView {
                showAISettings = false
            }
            .frame(width: 620, height: 540)
            .background(Color(nsColor: .windowBackgroundColor))
            .preferredColorScheme(.dark)
        }
    }

    private var exclusionsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(t("扫描排除项", "掃描排除項目", "Scan Exclusions", "スキャン除外項目", "검사 제외 항목", "Исключения сканирования"))
                        .font(.headline)
                    Text(t(
                        "在扫描结果中点“忽略”的路径会列在这里，并在后续扫描中跳过。",
                        "在掃描結果中點選「忽略」的路徑會列在這裡，並在後續掃描中略過。",
                        "Paths ignored from scan results appear here and are skipped by future scans.",
                        "スキャン結果で無視したパスはここに表示され、今後のスキャンで除外されます。",
                        "검사 결과에서 무시한 경로가 여기에 표시되며 이후 검사에서 제외됩니다.",
                        "Пути, проигнорированные в результатах, отображаются здесь и пропускаются при следующих проверках."
                    ))
                    .font(.caption)
                    .foregroundColor(.secondary)
                }
                Spacer()
                if !ignoreStore.ignoredPaths.isEmpty {
                    Button(t("全部恢复", "全部恢復", "Restore All", "すべて復元", "모두 복원", "Восстановить все")) {
                        ignoreStore.restoreAll()
                    }
                    .buttonStyle(.bordered)
                }
            }

            if ignoreStore.ignoredPaths.isEmpty {
                HStack(spacing: 9) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text(t("没有排除项", "沒有排除項目", "No excluded paths", "除外パスはありません", "제외된 경로 없음", "Исключённых путей нет"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(12)
                .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(ignoreStore.ignoredPaths.sorted(), id: \.self) { path in
                            HStack(spacing: 10) {
                                Image(systemName: "nosign")
                                    .foregroundColor(.orange)
                                    .frame(width: 18)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(URL(fileURLWithPath: path).lastPathComponent)
                                        .font(.system(size: 12, weight: .medium))
                                        .lineLimit(1)
                                    Text(path)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Button(t("恢复", "恢復", "Restore", "復元", "복원", "Восстановить")) {
                                    ignoreStore.restore(URL(fileURLWithPath: path))
                                }
                                .buttonStyle(.borderless)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.04))
                        }
                    }
                }
                .frame(maxHeight: 170)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .overlay {
                    RoundedRectangle(cornerRadius: 9)
                        .stroke(Color.white.opacity(0.08), lineWidth: 0.7)
                }
            }
        }
    }

    private var updateSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(loc.text("软件更新", "Software Update")).font(.headline)
            Toggle(loc.text("启动时自动检查更新", "Automatically check for updates at launch"), isOn: $autoCheckUpdates)
                .toggleStyle(.switch)
            Text(updateService.statusText).foregroundColor(updateService.hasUpdate ? .green : .secondary)
            if let error = updateService.errorMessage {
                Text(error).font(.caption).foregroundColor(.orange).textSelection(.enabled)
            }
            if let source = updateService.sourceText {
                Text(source).font(.caption).foregroundColor(.secondary)
            }
            if let retry = updateService.apiRetryAt, retry > Date() {
                Text(loc.text("GitHub 接口限流，暂停请求至：", "GitHub API rate limited; paused until: ") + retry.formatted(date: .abbreviated, time: .standard))
                    .font(.caption).foregroundColor(.secondary)
            }
            if let checked = updateService.checkedAt {
                Text(loc.text("上次成功检查：", "Last successful check: ") + checked.formatted(date: .abbreviated, time: .standard))
                    .font(.caption).foregroundColor(.secondary)
            }
            Text(loc.text("更新渠道：", "Release channel: ") + updateService.repository)
                .font(.caption).foregroundColor(.secondary)
            if updateService.hasUpdate && !updateService.releaseNotes.isEmpty {
                Text(updateService.releaseNotes).font(.caption).foregroundColor(.secondary).lineLimit(4)
            }
            HStack {
                if updateService.isChecking {
                    ProgressView().controlSize(.small)
                    Button(loc.text("停止检查", "Stop Checking")) { updateService.cancelCheck() }
                } else {
                    Button(loc.text("检查更新", "Check for Updates")) { Task { await updateService.checkForUpdates() } }
                }
                if updateService.hasUpdate, let url = updateService.downloadURL {
                    Button(loc.text("查看发布页", "Open Release Page")) { NSWorkspace.shared.open(url) }
                }
            }
        }
    }

    private func t(
        _ simplifiedChinese: String,
        _ traditionalChinese: String,
        _ english: String,
        _ japanese: String,
        _ korean: String,
        _ russian: String
    ) -> String {
        loc.text(
            simplifiedChinese: simplifiedChinese,
            traditionalChinese: traditionalChinese,
            english: english,
            japanese: japanese,
            korean: korean,
            russian: russian
        )
    }
}

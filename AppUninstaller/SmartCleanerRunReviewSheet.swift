import SwiftUI

/// A shared, explicit review boundary for both Smart Scan presentations.
/// The rows are derived from the same selection helpers used by `cleanAll`,
/// so the confirmation never implies that unselected recommendations run.
struct SmartCleanerRunReviewSheet: View {
    @ObservedObject var service: SmartCleanerService
    @ObservedObject var loc: LocalizationManager

    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    private struct ReviewAction: Identifiable {
        let category: CleanerCategory
        let count: Int
        let bytes: Int64

        var id: CleanerCategory { category }
    }

    private let reviewCategories: [CleanerCategory] = [
        .systemJunk, .trash, .duplicates, .similarPhotos, .largeFiles,
        .virus, .startupItems, .performanceApps
    ]

    private var actions: [ReviewAction] {
        reviewCategories.compactMap { category in
            let count = service.selectedCount(for: category)
            guard count > 0 else { return nil }
            return ReviewAction(category: category, count: count, bytes: service.selectedSize(for: category))
        }
    }

    private var diskBytes: Int64 {
        actions
            .filter { $0.category != .startupItems && $0.category != .performanceApps }
            .reduce(0) { $0 + $1.bytes }
    }

    private var selectedItemCount: Int {
        actions.reduce(0) { $0 + $1.count }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.10, green: 0.055, blue: 0.17),
                    Color(red: 0.045, green: 0.035, blue: 0.095)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                header

                Divider().overlay(Color.white.opacity(0.10))

                if actions.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(actions) { action in
                                actionRow(action)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.vertical, 18)
                    }

                    safetyNote
                        .padding(.horizontal, 22)
                        .padding(.bottom, 16)
                }

                Divider().overlay(Color.white.opacity(0.10))
                footer
            }
        }
        .frame(width: 590, height: 560)
    }

    private var header: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Color.cyan.opacity(0.14))
                Image(systemName: "checklist.checked")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.cyan)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 4) {
                Text(loc.text("运行前检查", "Review Before Running"))
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                Text(loc.text(
                    "只会执行下列已选操作；未选择的建议不会改变。",
                    "Only the selected actions below will run. Unselected recommendations stay unchanged."
                ))
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.58))
            }

            Spacer()

            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white.opacity(0.72))
            .accessibilityLabel(loc.text("取消", "Cancel"))
        }
        .padding(22)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "checkmark.circle")
                .font(.system(size: 42, weight: .light))
                .foregroundStyle(.green.opacity(0.85))
            Text(loc.text("尚未选择任何操作", "No Actions Selected"))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
            Text(loc.text(
                "返回扫描结果，勾选要清理或优化的项目。",
                "Return to the scan results and select the items you want to clean or optimize."
            ))
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.50))
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func actionRow(_ action: ReviewAction) -> some View {
        HStack(spacing: 13) {
            Image(systemName: action.category.icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(accent(for: action.category))
                .frame(width: 36, height: 36)
                .background(accent(for: action.category).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(action.category.localizedName(for: loc.currentLanguage))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                    Text(actionValue(action))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.07), in: Capsule())
                }

                Text(actionDescription(action.category))
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.46))
                    .lineLimit(2)
            }

            Spacer(minLength: 12)

            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.green.opacity(0.85))
        }
        .padding(13)
        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.07), lineWidth: 0.7)
        }
    }

    private var safetyNote: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "exclamationmark.shield.fill")
                .foregroundStyle(.orange)
            Text(loc.text(
                "文件会移到废纸篓；每个重复或相似组至少保留一份。退出应用可能导致未保存内容丢失，禁用启动项会影响下次登录。",
                "Files move to Trash, and every duplicate or similar group keeps at least one copy. Quitting apps may lose unsaved work; disabling startup items affects the next login."
            ))
            .font(.system(size: 10.5))
            .foregroundStyle(.white.opacity(0.55))
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.16), lineWidth: 0.7)
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(loc.text("已选 \(selectedItemCount) 项", "\(selectedItemCount) selected"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.78))
                if diskBytes > 0 {
                    Text(loc.text(
                        "预计移入废纸篓 \(formatted(diskBytes))",
                        "About \(formatted(diskBytes)) will move to Trash"
                    ))
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.43))
                }
            }

            Spacer()

            Button(loc.text("取消", "Cancel")) { dismiss() }
                .buttonStyle(.bordered)

            Button {
                dismiss()
                onConfirm()
            } label: {
                Text(loc.text("确认并运行", "Confirm and Run"))
                    .frame(minWidth: 104)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color(red: 0.18, green: 0.58, blue: 0.95))
            .disabled(actions.isEmpty)
            .keyboardShortcut(.defaultAction)
        }
        .padding(18)
    }

    private func actionValue(_ action: ReviewAction) -> String {
        if action.category == .performanceApps {
            return "\(action.count) · \(formatted(action.bytes)) " + loc.text("内存", "memory")
        }
        if action.bytes > 0 {
            return "\(action.count) · \(formatted(action.bytes))"
        }
        return "\(action.count)"
    }

    private func actionDescription(_ category: CleanerCategory) -> String {
        switch category {
        case .systemJunk:
            return loc.text("将选中的缓存和日志移到废纸篓", "Move selected caches and logs to Trash")
        case .trash:
            return loc.text("整理已选废纸篓项目，但不会删除废纸篓根目录", "Process selected Trash items without deleting the Trash folder")
        case .duplicates:
            return loc.text("移走选中的重复副本，每组强制保留一份", "Move selected duplicate copies while retaining one per group")
        case .similarPhotos:
            return loc.text("移走选中的相似照片，每组强制保留一份", "Move selected similar photos while retaining one per group")
        case .largeFiles:
            return loc.text("将明确选择的大文件移到废纸篓", "Move explicitly selected large files to Trash")
        case .virus:
            return loc.text("将选中的可疑项目隔离到废纸篓", "Move selected suspicious items to Trash")
        case .startupItems:
            return loc.text("禁用选中的开机启动项", "Disable selected startup items")
        case .performanceApps:
            return loc.text("请求选中的高内存应用正常退出", "Ask selected high-memory apps to quit normally")
        default:
            return ""
        }
    }

    private func accent(for category: CleanerCategory) -> Color {
        switch category {
        case .virus: return .red
        case .startupItems, .performanceApps: return .orange
        case .duplicates, .similarPhotos: return .purple
        default: return .cyan
        }
    }

    private func formatted(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

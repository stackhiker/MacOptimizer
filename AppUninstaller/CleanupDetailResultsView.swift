import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum CleanupReportExporter {
    static func makeReport(
        cleanedSize: Int64,
        cleanedCount: Int,
        failedFiles: [FailedFileInfo],
        totalAttempted: Int,
        generatedAt: Date = Date()
    ) -> String {
        let formatter = ISO8601DateFormatter()
        let cleanedSizeText = ByteCountFormatter.string(fromByteCount: cleanedSize, countStyle: .file)
        var lines = [
            "MacOptimizer Cleanup Report",
            "Generated: \(formatter.string(from: generatedAt))",
            "Attempted: \(totalAttempted)",
            "Cleaned: \(cleanedCount)",
            "Moved to Trash: \(cleanedSizeText)",
            "Failed: \(failedFiles.count)"
        ]
        if !failedFiles.isEmpty {
            lines.append("")
            lines.append("Items Not Cleaned")
            for file in failedFiles {
                lines.append("- \(file.fileName) | \(file.formattedSize) | \(file.filePath) | \(file.errorReason)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

struct CleanupDetailResultsView: View {
    let cleanedSize: Int64
    let cleanedCount: Int
    let failedFiles: [FailedFileInfo]
    let failedCount: Int
    let totalAttempted: Int
    let onDismiss: () -> Void
    @ObservedObject private var loc = LocalizationManager.shared
    @State private var expandedFailedFile: UUID?
    @State private var showFailedFilesOnly = false
    @State private var exportError: String?
    
    var formattedCleanedSize: String {
        ByteCountFormatter.string(fromByteCount: cleanedSize, countStyle: .file)
    }
    
    var successRate: Double {
        totalAttempted > 0 ? Double(cleanedCount) / Double(totalAttempted) * 100 : 0
    }
    
    var body: some View {
        ZStack {
            // Gradient background
            LinearGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.6, green: 0.4, blue: 0.8),
                    Color(red: 0.4, green: 0.3, blue: 0.7)
                ]),
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            
            VStack(spacing: 0) {
                // Header
                HStack {
                    Button(action: onDismiss) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 16, weight: .semibold))
                            Text(loc.text("返回", "Back"))
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundColor(.white)
                    }
                    Spacer()
                    Text(loc.text("清理结果", "Cleanup Results"))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                    Spacer()
                    Menu {
                        Button(loc.text("导出清理报告", "Export Cleanup Report")) {
                            exportReport()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .menuStyle(.borderlessButton)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                
                ScrollView {
                    VStack(spacing: 20) {
                        // Summary Section
                        VStack(spacing: 16) {
                            // Title
                            VStack(spacing: 8) {
                                Text(loc.text("清理完成", "Cleanup Complete"))
                                    .font(.system(size: 24, weight: .bold))
                                    .foregroundColor(.white)
                                
                                Text(loc.text("已清理 \(cleanedCount) 个文件", "Cleaned \(cleanedCount) files"))
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundColor(.white.opacity(0.8))
                            }
                            
                            // Stats Cards
                            VStack(spacing: 12) {
                                // Cleaned Size Card
                                CleanupStatCard(
                                    icon: "checkmark.circle.fill",
                                    title: formattedCleanedSize,
                                    subtitle: loc.text("已成功清理", "Successfully cleaned"),
                                    color: Color(red: 0.4, green: 0.9, blue: 0.6),
                                    progress: successRate
                                )
                                
                                // Success Rate Card
                                CleanupStatCard(
                                    icon: "percent",
                                    title: String(format: "%.0f%%", successRate),
                                    subtitle: loc.text("成功率", "Success rate"),
                                    color: Color(red: 0.4, green: 0.8, blue: 1.0),
                                    progress: successRate
                                )
                                
                                // Failed Count Card
                                if failedCount > 0 {
                                    CleanupStatCard(
                                        icon: "exclamationmark.circle.fill",
                                        title: loc.text("\(failedCount) 个", "\(failedCount) items"),
                                        subtitle: loc.text("未能清理", "Could not clean"),
                                        color: Color(red: 1.0, green: 0.5, blue: 0.6),
                                        progress: Double(failedCount) / Double(totalAttempted) * 100
                                    )
                                }
                            }
                        }
                        .padding(20)
                        .background(Color.white.opacity(0.08))
                        .cornerRadius(16)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                        .padding(.horizontal, 20)
                        
                        // Failed Files Section
                        if failedCount > 0 {
                            VStack(alignment: .leading, spacing: 12) {
                                HStack {
                                    Text(loc.text("未能清理的文件", "Files Not Cleaned"))
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(.white)
                                    
                                    Spacer()
                                    
                                    Text(loc.text("\(failedCount) 个", "\(failedCount) items"))
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundColor(.white.opacity(0.7))
                                }
                                
                                VStack(spacing: 8) {
                                    ForEach(failedFiles) { file in
                                        FailedFileRow(
                                            file: file,
                                            isExpanded: expandedFailedFile == file.id,
                                            onTap: {
                                                withAnimation {
                                                    expandedFailedFile = expandedFailedFile == file.id ? nil : file.id
                                                }
                                            }
                                        )
                                    }
                                }
                            }
                            .padding(20)
                            .background(Color.white.opacity(0.08))
                            .cornerRadius(16)
                            .overlay(
                                RoundedRectangle(cornerRadius: 16)
                                    .stroke(Color.white.opacity(0.1), lineWidth: 1)
                            )
                            .padding(.horizontal, 20)
                        }
                        
                        // Recommendations
                        VStack(alignment: .leading, spacing: 12) {
                            Text(loc.text("建议", "Recommendations"))
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(.white)
                            
                            VStack(spacing: 8) {
                                RecommendationItem(
                                    icon: "checkmark.circle",
                                    title: loc.text("定期清理", "Clean regularly"),
                                    description: loc.text("建议每周运行一次清理，保持系统最佳性能", "Run cleanup weekly to keep your system performing at its best."),
                                    color: Color(red: 0.4, green: 0.9, blue: 0.6)
                                )
                                
                                if failedCount > 0 {
                                    RecommendationItem(
                                        icon: "exclamationmark.circle",
                                        title: loc.text("检查失败文件", "Check failed files"),
                                        description: loc.text("某些文件可能被应用占用或权限不足，请稍后重试", "Some files may be in use or require additional permissions. Try again later."),
                                        color: Color(red: 1.0, green: 0.5, blue: 0.6)
                                    )
                                }
                                
                                RecommendationItem(
                                    icon: "arrow.clockwise.circle",
                                    title: loc.text("运行深度扫描", "Run a deep scan"),
                                    description: loc.text("深度扫描可以发现更多隐藏的垃圾文件", "A deep scan can find more hidden junk files."),
                                    color: Color(red: 0.4, green: 0.8, blue: 1.0)
                                )
                            }
                        }
                        .padding(20)
                        .background(Color.white.opacity(0.08))
                        .cornerRadius(16)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(Color.white.opacity(0.1), lineWidth: 1)
                        )
                        .padding(.horizontal, 20)
                        
                        Spacer(minLength: 20)
                    }
                    .padding(.vertical, 20)
                }
                
                // Bottom Actions
                VStack(spacing: 12) {
                    Button(action: onDismiss) {
                        Text(loc.text("返回首页", "Back to Home"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(Color.white.opacity(0.2))
                            .cornerRadius(8)
                    }
                    
                    Button(action: exportReport) {
                        Text(loc.text("导出清理报告", "Export Cleanup Report"))
                            .font(.system(size: 12, weight: .regular))
                            .foregroundColor(.white.opacity(0.6))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
        .alert(
            loc.text("无法导出报告", "Could Not Export Report"),
            isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )
        ) {
            Button(loc.text("好", "OK"), role: .cancel) { exportError = nil }
        } message: {
            Text(exportError ?? "")
        }
    }

    private func exportReport() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "MacOptimizer-Cleanup-Report.txt"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let report = CleanupReportExporter.makeReport(
            cleanedSize: cleanedSize,
            cleanedCount: cleanedCount,
            failedFiles: failedFiles,
            totalAttempted: totalAttempted
        )
        do {
            try report.write(to: destination, atomically: true, encoding: .utf8)
        } catch {
            exportError = error.localizedDescription
        }
    }
}

struct CleanupStatCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let color: Color
    let progress: Double
    
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(color.opacity(0.2))
                        .frame(width: 40, height: 40)
                    
                    Image(systemName: icon)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(color)
                }
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.white)
                    
                    Text(subtitle)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundColor(.white.opacity(0.7))
                }
                
                Spacer()
            }
            
            // Progress bar
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.1))
                    
                    RoundedRectangle(cornerRadius: 4)
                        .fill(color)
                        .frame(width: geometry.size.width * (progress / 100))
                }
            }
            .frame(height: 4)
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .cornerRadius(12)
    }
}

struct FailedFileRow: View {
    let file: FailedFileInfo
    let isExpanded: Bool
    let onTap: () -> Void
    @ObservedObject private var loc = LocalizationManager.shared
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onTap) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(Color(red: 1.0, green: 0.5, blue: 0.6).opacity(0.2))
                            .frame(width: 36, height: 36)
                        
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Color(red: 1.0, green: 0.5, blue: 0.6))
                    }
                    
                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.fileName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        
                        Text(file.filePath)
                            .font(.system(size: 11, weight: .regular))
                            .foregroundColor(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    
                    Spacer()
                    
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.5))
                }
                .padding(12)
                .background(Color.white.opacity(0.05))
                .cornerRadius(12)
            }
            
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                        .background(Color.white.opacity(0.1))
                    
                    VStack(alignment: .leading, spacing: 6) {
                        DetailRow(label: loc.text("文件大小", "File Size"), value: file.formattedSize)
                        DetailRow(label: loc.text("错误原因", "Error Reason"), value: file.errorReason)
                        DetailRow(label: loc.text("文件路径", "File Path"), value: file.filePath)
                    }
                    .padding(.top, 8)
                }
                .padding(12)
                .background(Color.white.opacity(0.03))
                .cornerRadius(12)
            }
        }
        .background(Color.white.opacity(0.05))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
    }
}

struct DetailRow: View {
    let label: String
    let value: String
    
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.white.opacity(0.6))
            
            Text(value)
                .font(.system(size: 12, weight: .regular))
                .foregroundColor(.white.opacity(0.8))
                .lineLimit(2)
        }
    }
}

struct RecommendationItem: View {
    let icon: String
    let title: String
    let description: String
    let color: Color
    
    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(color.opacity(0.2))
                    .frame(width: 36, height: 36)
                
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(color)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                
                Text(description)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundColor(.white.opacity(0.7))
                    .lineLimit(2)
            }
            
            Spacer()
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .cornerRadius(12)
    }
}

struct FailedFileInfo: Identifiable {
    let id = UUID()
    let fileName: String
    let filePath: String
    let fileSize: Int64
    let errorReason: String
    
    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}

#if DEBUG
struct CleanupDetailResultsView_Previews: PreviewProvider {
    static var previews: some View {
        CleanupDetailResultsView(
            cleanedSize: 2_645_000_000,
            cleanedCount: 45,
            failedFiles: [
                FailedFileInfo(
                    fileName: "Google Chrome",
                    filePath: "/Users/dudianlong/Library/Application Support/Google/Chrome",
                    fileSize: 500_000_000,
                    errorReason: "应用正在运行，无法删除"
                ),
                FailedFileInfo(
                    fileName: "Kuro Cache",
                    filePath: "/Users/dudianlong/Library/Caches/Kuro",
                    fileSize: 300_000_000,
                    errorReason: "权限不足"
                ),
                FailedFileInfo(
                    fileName: "com.google.Chrome",
                    filePath: "/Users/dudianlong/Library/Application Support/com.google.Chrome",
                    fileSize: 200_000_000,
                    errorReason: "文件被占用"
                )
            ],
            failedCount: 3,
            totalAttempted: 48,
            onDismiss: {}
        )
    }
}
#endif

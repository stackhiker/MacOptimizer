import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct CleanupResultsView: View {
    let cleanedSize: Int64
    let cleanedCount: Int
    let recommendations: [CleanupRecommendation]
    let onDismiss: () -> Void
    @ObservedObject private var loc = LocalizationManager.shared
    @State private var exportError: String?
    
    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: cleanedSize, countStyle: .file)
    }
    
    var body: some View {
        ZStack {
            // Gradient background - Purple to Blue
            LinearGradient(
                gradient: Gradient(colors: [
                    Color(red: 0.6, green: 0.4, blue: 0.8),  // Purple
                    Color(red: 0.4, green: 0.3, blue: 0.7)   // Darker Purple-Blue
                ]),
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            
            VStack(spacing: 0) {
                // Header with back button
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
                    Text(loc.text("清理完成", "Cleanup Complete"))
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
                
                Spacer()
                
                // Main content
                VStack(spacing: 32) {
                    // Illustration area
                    ZStack {
                        // Decorative circle background
                        Circle()
                            .fill(Color.white.opacity(0.1))
                            .frame(width: 280, height: 280)
                        
                        // Computer illustration (using SF Symbols as placeholder)
                        VStack(spacing: 8) {
                            Image(systemName: "desktopcomputer")
                                .font(.system(size: 80))
                                .foregroundColor(.white)
                                .opacity(0.9)
                        }
                    }
                    .frame(height: 280)
                    
                    // Results section
                    VStack(spacing: 20) {
                        // Title
                        VStack(spacing: 8) {
                            Text(loc.text("做得不错！", "Great job!"))
                                .font(.system(size: 28, weight: .bold))
                                .foregroundColor(.white)
                            
                            Text(loc.text("您的 Mac 状态良好。", "Your Mac is in good shape."))
                                .font(.system(size: 14, weight: .regular))
                                .foregroundColor(.white.opacity(0.8))
                        }
                        
                        // Results cards
                        VStack(spacing: 12) {
                            ResultCard(
                                icon: "2",
                                title: formattedSize,
                                subtitle: loc.text("不需要的垃圾已清除", "Unneeded junk has been removed"),
                                color: Color(red: 0.4, green: 0.8, blue: 1.0)
                            )
                            
                            ResultCard(
                                icon: "fingerprint",
                                title: loc.text("建议执行深度扫描", "A deep scan is recommended"),
                                subtitle: loc.text("深度扫描可能会发现更多垃圾文件。建议每周执行一次。", "A deep scan may find more junk files. Run it once a week."),
                                color: Color(red: 0.4, green: 0.9, blue: 0.6)
                            )
                            
                            ResultCard(
                                icon: "checkmark.circle",
                                title: loc.text("\(cleanedCount) 个任务", "\(cleanedCount) tasks"),
                                subtitle: loc.text("Mac 的性能已得到优化", "Your Mac's performance has been optimized"),
                                color: Color(red: 1.0, green: 0.5, blue: 0.6)
                            )
                        }
                    }
                    .padding(.horizontal, 20)
                }
                
                Spacer()
                
                // Bottom action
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
                    
                    Text(loc.text("查看详情日志", "View Detailed Log"))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundColor(.white.opacity(0.6))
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
            failedFiles: [],
            totalAttempted: cleanedCount
        )
        do {
            try report.write(to: destination, atomically: true, encoding: .utf8)
        } catch {
            exportError = error.localizedDescription
        }
    }
}

struct ResultCard: View {
    let icon: String
    let title: String
    let subtitle: String
    let color: Color
    
    var body: some View {
        HStack(spacing: 12) {
            // Icon
            ZStack {
                Circle()
                    .fill(color.opacity(0.2))
                    .frame(width: 44, height: 44)
                
                if icon.count == 1 {
                    Text(icon)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(color)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(color)
                }
            }
            
            // Content
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                
                Text(subtitle)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundColor(.white.opacity(0.7))
                    .lineLimit(2)
            }
            
            Spacer()
            
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundColor(color)
        }
        .padding(12)
        .background(Color.white.opacity(0.08))
        .cornerRadius(12)
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.1), lineWidth: 1)
        )
    }
}

struct CleanupRecommendation {
    let title: String
    let description: String
    let priority: Int // 1-3, higher = more important
}

#if DEBUG
struct CleanupResultsView_Previews: PreviewProvider {
    static var previews: some View {
        CleanupResultsView(
            cleanedSize: 2_645_000_000,
            cleanedCount: 2,
            recommendations: [
                CleanupRecommendation(
                    title: "深度扫描",
                    description: "发现更多垃圾文件",
                    priority: 1
                )
            ],
            onDismiss: {}
        )
    }
}
#endif

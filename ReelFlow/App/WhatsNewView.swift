import AppKit
import SwiftUI

enum WhatsNew {
    static let windowID = "whats-new"
    static let seenVersionKey = "whats_new.seen_version"
    static let notesVersion = "1.26.2"
    static let currentNotesVersion: String? = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return version == notesVersion ? version : nil
    }()

    static func shouldShow(_ version: String, after seenVersion: String) -> Bool {
        seenVersion.isEmpty || version.compare(seenVersion, options: .numeric) == .orderedDescending
    }
}

struct WhatsNewView: View {
    let version: String
    private let iconSize: CGFloat = 30
    private let featureSpacing: CGFloat = 12
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WhatsNew.seenVersionKey) private var seenVersion = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            HStack(spacing: 16) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("ReelFlow 新功能")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .accessibilityAddTraits(.isHeader)
                    Text("版本 \(version)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                feature("实时预览时间轴", icon: "film",
                        description: "按住播放头或照片条拖动，大预览会同步更新。也可以单独看下一处转场。")
                Divider().padding(.leading, iconSize + featureSpacing)
                feature("保存项目，稍后继续", icon: "folder",
                        description: "保存照片顺序、配乐和视频设置，下次打开项目就能接着编辑。")
                Divider().padding(.leading, iconSize + featureSpacing)
                feature("更快整理照片", icon: "photo.on.rectangle.angled",
                        description: "拖动照片即可重新排序，误删后按 ⌘Z 恢复。")
            }
            .padding(18)
            .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))

            HStack {
                Spacer()
                Button("开始使用") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(26)
        .frame(width: 480)
        .fixedSize(horizontal: true, vertical: true)
        .onDisappear {
            if WhatsNew.shouldShow(version, after: seenVersion) {
                seenVersion = version
            }
        }
    }

    private func feature(_ title: LocalizedStringKey, icon: String, description: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: featureSpacing) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: iconSize, height: iconSize)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                Text(description)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

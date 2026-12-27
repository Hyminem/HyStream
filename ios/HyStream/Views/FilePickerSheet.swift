import SwiftUI

struct FilePickerSheet: View {
    let torrent: ResolvedTorrent
    let onSelect: (VideoFileInfo) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(torrent.videoFiles) { file in
                Button {
                    onSelect(file)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: file.fileIndex == torrent.recommendedFileIndex ? "play.circle.fill" : "film")
                            .font(.title3)
                            .foregroundStyle(file.fileIndex == torrent.recommendedFileIndex ? Color.accentColor : Color.secondary)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.name)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)

                            HStack(spacing: 8) {
                                Text(HyFormat.bytes(file.sizeBytes))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                if file.fileIndex == torrent.recommendedFileIndex {
                                    Text("Khuyên dùng")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.18), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }

                                if file.isLikelySample {
                                    Text("Sample")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.orange.opacity(0.18), in: Capsule())
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle(torrent.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }
}

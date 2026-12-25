import Photos
import SwiftUI

struct ImagePreview: View {
    let page: ScanPage
    let translations: [String]
    let onRetake: () -> Void

    private struct RenderID: Equatable {
        let image: ObjectIdentifier
        let translations: [String]
    }

    @State private var rendered: (RenderID, UIImage)?
    @State private var enlarged = false
    @State private var retaking = false
    @GestureState private var original = false

    private var key: RenderID { RenderID(image: ObjectIdentifier(page.image), translations: translations) }
    private var overlay: UIImage? { rendered?.0 == key ? rendered?.1 : nil }

    var body: some View {
        VStack(spacing: 10) {
            Button { enlarged = true } label: {
                Image(uiImage: original ? page.image : overlay ?? page.image)
                    .resizable().scaledToFit().frame(maxHeight: 340)
                    .clipShape(.rect(cornerRadius: 18))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.footnote.bold()).foregroundStyle(.white)
                            .padding(10).background(.black.opacity(0.55), in: .circle)
                            .padding(10)
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(tr("pic_preview"))
            .accessibilityIdentifier("image.preview")
            if let overlay {
                ImageTools(image: overlay, original: $original)
            }
        }
        .task(id: key) {
            let current = key
            rendered = nil
            if let image = await ImageOverlay.render(page: page, translations: translations), !Task.isCancelled {
                rendered = (current, image)
            }
        }
        .fullScreenCover(isPresented: $enlarged, onDismiss: {
            // Let the preview finish dismissing before presenting the camera.
            if retaking {
                retaking = false
                onRetake()
            }
        }) {
            ImageViewer(page: page, overlay: overlay, translations: translations) {
                retaking = true
                enlarged = false
            }
        }
    }
}

private struct ImageViewer: View {
    let page: ScanPage
    let overlay: UIImage?
    let translations: [String]
    let onRetake: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: ImageBlock?
    @GestureState private var original = false

    var body: some View {
        NavigationStack {
            VStack {
                ImageZoom(image: original ? page.image : overlay ?? page.image) { point in
                    if let index = page.blockIndex(at: point) {
                        selected = page.blocks[index]
                    }
                }
                if let overlay { ImageTools(image: overlay, original: $original).padding(.bottom, 8) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(tr("pic_next"), systemImage: "camera.fill", action: onRetake)
                        .labelStyle(.titleAndIcon)
                        .accessibilityIdentifier("image.fullscreen.retake")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("ok"), systemImage: "xmark") { dismiss() }
                }
            }
            .sheet(item: $selected) { block in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        Text(block.text).foregroundStyle(.secondary)
                        if let index = page.blocks.firstIndex(where: { $0.id == block.id }),
                           translations.indices.contains(index), !translations[index].isEmpty {
                            Text(translations[index]).font(.title3.weight(.medium))
                        }
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(24)
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct ImageTools: View {
    let image: UIImage
    let original: GestureState<Bool>
    @State private var saving = false
    @State private var status: String?

    var body: some View {
        HStack(spacing: 10) {
            Label(tr("pic_compare"), systemImage: "eye")
                .labelStyle(.titleAndIcon).font(.subheadline.weight(.medium)).lineLimit(1).minimumScaleFactor(0.65)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .glassEffect(.regular.interactive()).contentShape(.capsule)
                .gesture(DragGesture(minimumDistance: 0).updating(original) { _, held, _ in held = true })
            ShareLink(item: Image(uiImage: image),
                      preview: SharePreview(tr("app_name"), image: Image(uiImage: image))) {
                Label(tr("share"), systemImage: "square.and.arrow.up")
            }
            Button { save() } label: {
                if saving { ProgressView() }
                else { Label(tr("pic_save"), systemImage: "square.and.arrow.down") }
            }
            .disabled(saving).accessibilityIdentifier("image.save")
        }
        .labelStyle(.iconOnly).buttonStyle(.glass).controlSize(.large)
        .alert(status ?? "", isPresented: Binding(get: { status != nil }, set: { if !$0 { status = nil } })) {
            Button(tr("ok")) {}
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            let permission = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard permission == .authorized || permission == .limited else {
                status = tr("pic_photo_denied")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAsset(from: image)
                }
                status = tr("saved")
            } catch { status = tr("save_failed") }
        }
    }
}

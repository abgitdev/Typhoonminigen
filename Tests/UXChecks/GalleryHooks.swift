@MainActor enum GalleryActionWidths {
    static var values: [String: CGFloat] = [:]
}
private struct GalleryActionWidthProbe: View {
    let name: String
    var body: some View {
        GeometryReader { geometry in
            Color.clear
                .onAppear { GalleryActionWidths.values[name] = geometry.size.width }
                .onChange(of: geometry.size.width) { _, width in GalleryActionWidths.values[name] = width }
        }
    }
}
@MainActor func fixtureGalleryDetail(_ generation: Generation, vm: GalleryViewModel) -> some View {
    GenerationDetailView(gen: generation, vm: vm, onRemix: { _ in }, onEdit: { _ in })
}
func fixtureUpscaleSidecar(of image: URL) -> (scale: Int, url: URL)? { GenerationDetailView.upscaleSidecar(of: image) }

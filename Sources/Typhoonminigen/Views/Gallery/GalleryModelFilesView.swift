import SwiftUI

/// Uses only the image's saved receipt: changing today's model setup cannot rewrite
/// its history, and older records never inherit a guessed loaded precision.
struct GalleryModelFilesView: View {
    let selection: ModelBundleSelection
    let runtime: ModelRuntimeSnapshot?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ModelFilesLayout {
                ForEach(selection.references, id: \.id) { reference in
                    componentCard(reference)
                }
            }
            if runtime == nil {
                Label(L10n.tr("Loaded precision was not recorded for this image."), systemImage: "info.circle")
                    .font(.fx(10)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func componentCard(_ reference: ModelArtifactReference) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 5) {
                Label(reference.component.roleTitle, systemImage: icon(for: reference))
                    .font(.fx(10.5, weight: .medium)).foregroundStyle(Color.fxAccent)
                Text(reference.details?.architecture ?? reference.component.displayName)
                    .font(.fx(11.5, weight: .semibold)).foregroundStyle(Color.fxText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 42, alignment: .topLeading)

            Rectangle().fill(Color.fxBorder).frame(height: 1)

            Grid(alignment: .topLeading, horizontalSpacing: 8, verticalSpacing: 6) {
                field(L10n.tr("Stored"), value: reference.details?.storedPrecision,
                      help: L10n.tr("Precision of the weights on disk"))
                field(L10n.tr("Loaded"), value: loadedPrecision(for: reference),
                      help: L10n.tr("Precision used for this image"))
                if let details = reference.details {
                    field(L10n.tr("Format"), value: details.format)
                }
                field(L10n.tr("Source"), value: reference.origin ?? reference.provenance?.repo
                      ?? L10n.tr("Local · \(String(reference.id.prefix(8)))"))
                if let revision = reference.revision {
                    field(L10n.tr("Revision"), value: String(revision.prefix(12)), help: revision)
                }
            }

            if let provenance = reference.provenance {
                Text(provenance.label)
                    .font(.fx(10)).foregroundStyle(Color.fxText3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.fxInsetSoft, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.fxBorder, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func field(_ title: String, value: String?, help: String? = nil) -> some View {
        GridRow(alignment: .top) {
            Text(title).font(.fx(10)).foregroundStyle(Color.fxText3)
                .gridColumnAlignment(.leading)
            Text(value ?? L10n.tr("Not recorded"))
                .font(.fxMono(10)).foregroundStyle(value == nil ? Color.fxText3 : Color.fxText2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .help(help ?? value ?? L10n.tr("Not recorded"))
        }
    }

    private func loadedPrecision(for reference: ModelArtifactReference) -> String? {
        guard let runtime else { return nil }
        switch reference.component.role {
        case "transformer": return runtime.transformerPrecision
        case "encoder": return runtime.encoderPrecision
        case "vae": return runtime.vaePrecision
        default: return nil
        }
    }

    private func icon(for reference: ModelArtifactReference) -> String {
        switch reference.component.role {
        case "transformer": "cube.transparent"
        case "encoder": "textformat"
        default: "photo"
        }
    }
}

/// Three equal cards at gallery width; one column when space is limited. Measuring
/// each card at its actual column width keeps wrapped precision/source names intact.
private struct ModelFilesLayout: Layout {
    private let spacing: CGFloat = 8
    private let minimumCardWidth: CGFloat = 196

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? (minimumCardWidth * CGFloat(subviews.count) + spacing * CGFloat(max(0, subviews.count - 1)))
        let metrics = metrics(width: width, subviews: subviews)
        return CGSize(width: width, height: metrics.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let metrics = metrics(width: bounds.width, subviews: subviews)
        var y = bounds.minY
        for index in subviews.indices {
            let height = metrics.horizontal ? metrics.height : metrics.heights[index]
            let x = metrics.horizontal ? bounds.minX + CGFloat(index) * (metrics.cardWidth + spacing) : bounds.minX
            subviews[index].place(at: CGPoint(x: x, y: y), anchor: .topLeading,
                                 proposal: ProposedViewSize(width: metrics.cardWidth, height: height))
            if !metrics.horizontal { y += height + spacing }
        }
    }

    private func metrics(width: CGFloat, subviews: Subviews) -> (horizontal: Bool, cardWidth: CGFloat, heights: [CGFloat], height: CGFloat) {
        let count = CGFloat(subviews.count)
        let gaps = spacing * max(0, count - 1)
        let horizontal = count > 0 && width >= minimumCardWidth * count + gaps
        let cardWidth = horizontal ? (width - gaps) / count : width
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height }
        let height = horizontal ? (heights.max() ?? 0) : heights.reduce(0, +) + gaps
        return (horizontal, cardWidth, heights, height)
    }
}

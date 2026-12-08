import SwiftUI

/// Session-local dismissal never changes selection availability or starts a
/// download. Closing the editor leaves any explicitly requested Models job alive.
struct ImageSelectionModelOfferView: View {
    @Bindable var setup: ModelSetupController
    var onReady: () -> Void = {}
    @State private var dismissed = false
    @State private var requested = false

    var body: some View {
        // Keep a concrete lifecycle host before the first Models refresh and
        // after installation hides the offer; an empty Group has no child on
        // which SwiftUI can reliably deliver appearance/change callbacks.
        VStack(spacing: 0) {
            if setup.loaded && !setup.objectSelectionModelAvailable && !dismissed {
                offer
            }
        }
        .onAppear { setup.refresh(clearMessage: false) }
        .onChange(of: setup.objectSelectionModelAvailable) { _, available in
            if available { onReady() }
        }
    }

    private var offer: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 12) {
                Label(L10n.tr("Better object selection"), systemImage: "cursorarrow.click.2")
                    .font(.fx(12, weight: .semibold))
                Spacer(minLength: 0)
                if setup.objectSelectionDownload == nil {
                    Button(L10n.tr("Download 80 MB")) { download() }
                        .disabled(!canDownload)
                }
                Button(setup.objectSelectionDownload == nil && !requested
                    ? L10n.tr("Not now") : L10n.tr("Hide offer")) { dismissed = true }
            }
            Text(L10n.tr("Optional model. Built-in selection stays available while downloading or offline."))
                .font(.fx(11)).foregroundStyle(Color.fxText2)
                .fixedSize(horizontal: false, vertical: true)
            if let job = setup.objectSelectionDownload {
                HStack(spacing: 12) {
                    ProgressView(value: min(1, max(0, job.progress))).tint(Color.fxAccent)
                        .accessibilityLabel(L10n.tr("Better object selection"))
                    Text(job.progress, format: .percent.precision(.fractionLength(0)))
                        .font(.fxMono(10))
                    if job.state == .queued || setup.activeJobID == job.id {
                        Button(L10n.tr("Pause")) { setup.pause(job) }
                    } else {
                        Button(L10n.tr("Resume")) { download() }.disabled(!canDownload)
                    }
                }
                Text(job.message ?? (job.state == .queued ? L10n.tr("Queued") : L10n.tr("Preparing…")))
                    .font(.fx(11)).foregroundStyle(job.state == .failed ? Color.fxWarning : Color.fxText2)
                    .fixedSize(horizontal: false, vertical: true)
            } else if requested && setup.preparing {
                ProgressView().controlSize(.small)
            }
            if requested && setup.isError, let message = setup.message {
                Text(message).font(.fx(11)).foregroundStyle(Color.fxWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.fxAccentSoft, in: RoundedRectangle(cornerRadius: 10))
    }

    private var canDownload: Bool {
        setup.loaded && !setup.checking && !setup.preparing && !setup.importing && !setup.scanning
    }

    private func download() {
        requested = true
        setup.downloadObjectSelectionModelFromEditor()
    }
}

// Appended to the comparison source in the isolated fixture to exercise its private view.
struct UXDecodeCheck: View {
    let run: TrainingRun
    let matrix: ValidationMatrix
    @State private var selection: CompareSelection? = .init(row: 0,col: 0)
    var body: some View {
        CompareLightbox(run: run,matrix: matrix,selection: $selection,promptText: { "Synthetic prompt \($0)" },hasWeights: { _ in false },onPublish: { _ in })
            .task {
                try? await Task.sleep(for: .milliseconds(100))
                selection = .init(row: 1,col: 1)
            }
    }
}

import SwiftUI

/// Presentation-only command deck. There is one binding for the user's prompt;
/// model actions remain with GenerateView. No storage or inference is started here.
struct GenerateComposer<Tools: View, Metadata: View>: View {
    @Binding var prompt: String
    let generateTitle: String
    let canGenerate: Bool
    var canStop = false
    var stopRequested = false
    let onGenerate: () -> Void
    let onQueue: () -> Void
    let onSaveCard: () -> Void
    let onImport: () -> Void
    let onOpenQueue: () -> Void
    @ViewBuilder var tools: () -> Tools
    @ViewBuilder var metadata: () -> Metadata
    private enum Field: Hashable { case prompt, generate, queue, recipes, saveCard, importRecipe, openQueue }
    @FocusState private var focused: Field?
    @State private var recipeActionsPresented = false

    var body: some View {
        VStack(spacing: 10) {
            tools()
            HStack(alignment: .bottom, spacing: 12) {
                ZStack(alignment: .topLeading) {
                    if prompt.isEmpty {
                        Text(L10n.tr("Describe what to generate…")).foregroundStyle(Color.fxText3)
                            .padding(.horizontal, 9).padding(.vertical, 8).allowsHitTesting(false)
                    }
                    TextEditor(text: $prompt)
                        .scrollContentBackground(.hidden).focused($focused, equals: .prompt)
                        .padding(4).foregroundStyle(Color.fxText)
                        .accessibilityLabel(L10n.tr("Prompt"))
                        .accessibilityIdentifier("generate.prompt")
                        .onKeyPress(keys: [.tab], phases: .down) { key in
                            focused = key.modifiers.contains(.shift) || !canGenerate ? .recipes : .generate
                            return .handled
                        }
                }
                .font(.fx(13)).frame(height: 62).fxInsetField()
                VStack(spacing: 6) {
                    Button(action: onGenerate) { Label(generateTitle, systemImage: canStop ? "stop.fill" : "bolt.fill") }
                        .buttonStyle(FxPrimaryButtonStyle(height: 34))
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(stopRequested || (!canGenerate && !canStop))
                        .focusable(!stopRequested && (canGenerate || canStop)).focused($focused, equals: .generate)
                        .onKeyPress(.space) { if !stopRequested && (canGenerate || canStop) { onGenerate() }; return .handled }
                        .accessibilityIdentifier("generate.submit")
                    HStack(spacing: 8) {
                        Button(action: onQueue) { Label(L10n.tr("Queue"), systemImage: "plus") }
                            .disabled(!canGenerate)
                            .focusable(canGenerate).focused($focused, equals: .queue)
                            .onKeyPress(.space) { if canGenerate { onQueue() }; return .handled }
                        Button { recipeActionsPresented = true } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "ellipsis.circle")
                                Image(systemName: "chevron.down").font(.fx(8))
                            }
                        }
                        .accessibilityLabel(L10n.tr("Recipe actions"))
                        .focusable().focused($focused, equals: .recipes)
                        .onKeyPress(.space) { recipeActionsPresented = true; return .handled }
                        .popover(isPresented: $recipeActionsPresented) {
                            VStack(alignment: .leading, spacing: 10) {
                                recipeAction(L10n.tr("Save as card"), field: .saveCard, enabled: canGenerate, action: onSaveCard)
                                recipeAction(L10n.tr("Import recipe from PNG…"), field: .importRecipe, action: onImport)
                                recipeAction(L10n.tr("Open queue"), field: .openQueue, action: onOpenQueue)
                            }.padding(14)
                                .onAppear { focused = canGenerate ? .saveCard : .importRecipe }
                                .onKeyPress(.escape) { recipeActionsPresented = false; return .handled }
                        }
                        .onChange(of: recipeActionsPresented) { _, shown in if !shown { focused = .recipes } }
                    }.font(.fx(11)).buttonStyle(.plain).foregroundStyle(Color.fxText2)
                }
            }
            metadata()
        }
        .fxCard(padding: 12, radius: AppAppearance.shared.theme == .glass ? 20 : 16, glassControl: true)
        .frame(maxWidth: 1120)
    }

    private func recipeAction(_ title: String, field: Field, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(title) { recipeActionsPresented = false; action() }
            .buttonStyle(.plain).foregroundStyle(Color.fxText)
            .focusable(enabled).focused($focused, equals: field)
            .onKeyPress(.space) {
                if enabled { recipeActionsPresented = false; action() }
                return .handled
            }
            .disabled(!enabled)
    }
}

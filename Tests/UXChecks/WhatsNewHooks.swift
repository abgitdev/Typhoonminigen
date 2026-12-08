extension WhatsNewView {
    static var fixtureReleaseTerms: [String] { releases.flatMap { $0.highlights.map(\.term) } }
}

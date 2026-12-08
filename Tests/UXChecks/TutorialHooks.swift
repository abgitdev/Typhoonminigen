extension TutorialView {
    static var fixturePageTitles: [String] { pages.map(\.title) }

    /// The render fixture selects a page without changing production navigation.
    init(fixturePageIndex: Int) {
        precondition(Self.pages.indices.contains(fixturePageIndex))
        self.init()
        self._pageIndex = State(initialValue: fixturePageIndex)
    }
}

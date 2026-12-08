import Foundation

/// Reserves order before provider/decode callbacks. Reset invalidates every old ticket.
struct OrderedImportQueue<Value> {
    struct Ticket: Hashable, Sendable { fileprivate let id = UUID() }
    private enum State { case pending, finished(Value?) }
    private var entries: [(Ticket, State)] = []
    var pendingCount: Int { entries.count }
    mutating func reserve(existingCount: Int, limit: Int) -> Ticket? {
        guard existingCount + entries.count < limit else { return nil }
        let ticket = Ticket()
        entries.append((ticket, .pending))
        return ticket
    }
    func contains(_ ticket: Ticket) -> Bool { entries.contains { $0.0 == ticket } }
    mutating func complete(_ ticket: Ticket, value: Value?) -> [Value] {
        guard let index = entries.firstIndex(where: { $0.0 == ticket }),
              case .pending = entries[index].1 else { return [] }
        entries[index].1 = .finished(value)
        var ready: [Value] = []
        while let first = entries.first, case .finished(let value) = first.1 {
            entries.removeFirst()
            if let value { ready.append(value) }
        }
        return ready
    }
    mutating func reset() { entries.removeAll() }
}

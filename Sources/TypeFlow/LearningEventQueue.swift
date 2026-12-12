/// Main-actor owned by HostSyncClient. A failed upload needs no rollback.
struct LearningEventQueue<Event> {
    private var slots: [Event?]
    private var nextID = 0
    private(set) var count = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        slots = Array(repeating: nil, count: capacity)
    }

    mutating func append(_ event: Event) {
        slots[nextID % slots.count] = event
        nextID += 1
        count = min(count + 1, slots.count)
    }

    func snapshot() -> (events: [Event], lastID: Int) {
        let events = (nextID - count..<nextID).compactMap { slots[$0 % slots.count] }
        return (events, nextID - 1)
    }

    mutating func removeAll(where shouldRemove: (Event) -> Bool) {
        let kept = snapshot().events.filter { !shouldRemove($0) }
        acknowledge(through: nextID - 1)
        for event in kept { append(event) }
    }

    mutating func acknowledge(through id: Int) {
        let first = nextID - count
        let end = min(nextID, id + 1)
        guard end > first else { return }
        for index in first..<end { slots[index % slots.count] = nil }
        count -= end - first
    }
}

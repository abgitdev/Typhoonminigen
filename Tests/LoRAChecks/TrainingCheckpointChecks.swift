// Production predicates; scalar updates stand in for weights and optimizer moments.
struct Config {
    var maxSteps: Int
    var saveEveryNSteps: Int
    var validationEveryNSteps: Int
    var validationPrompts: [Int]
}
@main enum TrainingCheckpointChecks {
    struct Failure: Error {}
    static func estimated(_ params: Config) -> Int {
        // PRODUCTION_CHECKPOINT_ESTIMATE
    }
    static func main() throws {
        var scenarios = 0
        for maximum in [1, 3, 5, 300] {
            for cadence in [2, 200] {
                for validation in [false, true] {
                    let config = Config(maxSteps: maximum, saveEveryNSteps: cadence,
                        validationEveryNSteps: 2, validationPrompts: validation ? [1] : [])
                    let expected = maximum / cadence + (maximum % cadence == 0 ? 0 : 1)
                    guard estimated(config) == expected else { throw Failure() }
                    var checkpoints: [Int: (weight: Int, moment: Int)] = [:]
                    for step in 1...config.maxSteps {
                        let isManualCheckpoint = step == 1
                        // PRODUCTION_CHECKPOINT_PREDICATES
                        if shouldCheckpoint { checkpoints[step] = (step, step * 2) }
                    }
                    guard let restored = checkpoints[maximum], restored.weight == maximum,
                          restored.moment == maximum * 2, checkpoints.keys.max() == maximum else { throw Failure() }
                    scenarios += 1
                }
            }
        }
        print("PASS final checkpoint matches completed weights and optimizer step in \(scenarios) schedules")
    }
}

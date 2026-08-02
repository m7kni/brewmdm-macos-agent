import Testing
@testable import BrewMDMMacOSProcess

@Test("each drain pass permits only sixteen read attempts")
func drainPassHasFixedReadBudget() {
    var budget = HomebrewDrainBudget()

    for _ in 0..<16 {
        let allowed = budget.takeRead()
        #expect(allowed)
    }
    let firstExhaustedRead = budget.takeRead()
    let secondExhaustedRead = budget.takeRead()
    #expect(!firstExhaustedRead)
    #expect(!secondExhaustedRead)
}

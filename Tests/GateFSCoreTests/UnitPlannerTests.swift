import Foundation
import Testing
@testable import GateFSCore
@testable import GateFSContracts

@Test func skillsRootMakesEveryChildAUnitSortedByName() {
    let children = [
        ChildEntry(name: "zeta", isDirectory: true),
        ChildEntry(name: "loose.md", isDirectory: false),
        ChildEntry(name: "alpha", isDirectory: true),
        ChildEntry(name: "notes.txt", isDirectory: false),
    ]

    #expect(UnitPlanner.units(for: .skillsRoot, children: children) == [
        "alpha", "loose.md", "notes.txt", "zeta",
    ])
}

@Test func fileAndDirectoryRulesAlwaysProduceTheEmptyUnit() {
    #expect(UnitPlanner.units(for: .directory, children: []) == [""])
    #expect(UnitPlanner.units(for: .file, children: []) == [""])
    #expect(UnitPlanner.units(for: .directory, children: [ChildEntry(name: "x", isDirectory: true)]) == [""])
    #expect(UnitPlanner.units(for: .file, children: [ChildEntry(name: "x", isDirectory: false)]) == [""])
}

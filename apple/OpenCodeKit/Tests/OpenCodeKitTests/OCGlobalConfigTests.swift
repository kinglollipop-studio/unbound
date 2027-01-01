import Testing
@testable import OpenCodeKit

@Test func globalConfigUsesTheReportedDirectoryBeforeProjectAndManagedSources() throws {
    let entries: [OCValue] = [
        ["type": "document", "info": [:]],
        ["type": "directory", "path": "/fixture/custom settings"],
        ["type": "document", "path": "/fixture/work/opencode.json", "info": [:]],
        ["type": "directory", "path": "/fixture/work/.opencode"],
        ["type": "directory", "path": "/fixture/custom settings/project/fixture-project"],
        ["type": "directory", "path": "/etc/opencode"],
    ]

    #expect(try OCGlobalConfig.globalDirectory(in: entries) == "/fixture/custom settings")
}

@Test func globalConfigKeepsTheConventionalDirectory() throws {
    let document: OCValue = ["type": "document", "path": "/fixture/.config/opencode/opencode.jsonc", "info": [:]]
    let directory: OCValue = ["type": "directory", "path": "/fixture/.config/opencode"]

    #expect(try OCGlobalConfig.globalDirectory(in: [document, directory]) == "/fixture/.config/opencode")
    #expect(try OCGlobalConfig.globalDirectory(in: [document]) == "/fixture/.config/opencode")
}

@Test(arguments: [
    [["type": "directory", "path": "/fixture/work/.opencode"],
     ["type": "document", "path": "/fixture/work/.opencode/opencode.json", "info": [:]]],
    [["type": "document", "path": "/fixture/work/opencode.json", "info": [:]]],
    [["type": "directory", "path": "/Library/Application Support/opencode"]],
    [["type": "directory", "path": "/fixture/first"], ["type": "directory", "path": "/fixture/second"]],
    [["type": "directory", "path": "/fixture/.config/opencode"], ["type": "directory", "path": "/fixture/other"]],
    [["type": "directory", "path": "/fixture/work/.opencode"], ["type": "directory", "path": "/fixture/other"]],
    [["type": "directory", "path": "/fixture/../other"]],
    [["type": "directory", "path": "relative/opencode"]],
    [["type": "directory", "path": "/"]],
    [["type": "directory", "path": 123]],
] as [[OCValue]])
func globalConfigDoesNotChooseAnUnprovenDirectory(entries: [OCValue]) {
    #expect(throws: OCError.self) { try OCGlobalConfig.globalDirectory(in: entries) }
}

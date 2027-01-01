import Testing
@testable import OpenCodeKit

@Test func terminalCreatesSSHWithSeparateArgumentsAndServerHostKeyPolicy() throws {
    let destination = try #require(OCPty.SSHDestination(host: "  studio-build.example  ", user: "runner_1"))
    #expect(destination.name == "runner_1@studio-build.example")
    let body = OCPty.createBody(connectingTo: destination)
    #expect(body == [
        "command": "ssh",
        "args": ["-l", "runner_1", "--", "studio-build.example"]
    ])
}

@Test func terminalPreservesServerShellAndConfiguredSSHUser() throws {
    #expect(OCPty.createBody(connectingTo: nil) == [:])
    let destination = try #require(OCPty.SSHDestination(host: "my-studio", user: "  "))
    #expect(destination.name == "my-studio")
    #expect(OCPty.createBody(connectingTo: destination) == [
        "command": "ssh",
        "args": ["--", "my-studio"]
    ])
}

@Test(arguments: ["", "--host", "host:2222", "name@host", "ssh://host", "studio remote", "my\nstudio",
                  "studio;id", "stüdio", "studio*", String(repeating: "x", count: 254)])
func terminalRejectsInvalidSSHAliases(host: String) {
    #expect(OCPty.SSHDestination(host: host) == nil)
}

@Test(arguments: ["-runner", "a@b", "a b", "a;b", "ñ", String(repeating: "x", count: 65)])
func terminalRejectsInvalidSSHUsers(user: String) {
    #expect(OCPty.SSHDestination(host: "studio", user: user) == nil)
}

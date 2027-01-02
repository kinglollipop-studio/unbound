import Foundation
import Testing
@testable import OpenCodeKit

@Suite
struct OCSettingsLinksTests {
    @Test func everySettingsPageIsAddressable() throws {
        let pages: [(OCSettingsPage, String)] = [
            (.general, "general"),
            (.models, "models"),
            (.voice, "voice"),
            (.dictation, "dictation"),
            (.usage, "usage"),
            (.proactive, "proactive"),
            (.instructions, "instructions"),
            (.permissions, "permissions"),
            (.connections, "connections"),
            (.appearance, "appearance"),
            (.notifications, "notifications"),
            (.lostDevice, "lost-device"),
            (.server, "server"),
            (.setupChecklist, "setup-checklist"),
            (.advanced, "advanced"),
        ]
        for (page, slug) in pages {
            let string = "unbound://settings/" + slug
            let link = try #require(OCSettingsLink(url: string))
            #expect(link == .page(page))
            #expect(link.url.absoluteString == string)
        }
        #expect(try #require(OCSettingsLink(url: "unbound://settings/lostdevice")) == .page(.lostDevice))
        #expect(try #require(OCSettingsLink(url: "unbound://settings/setupchecklist")) == .page(.setupChecklist))
    }

    @Test func everyProjectRouteIsAddressable() throws {
        for route in OCProjectRoute.allCases {
            let string = "unbound://settings/project/" + route.rawValue
            let link = try #require(OCSettingsLink(url: string))
            #expect(link == .page(.project(route)))
            #expect(link.url.absoluteString == string)
        }
        #expect(OCSettingsLink(url: "unbound://settings/project/unknown") == nil)
        #expect(OCSettingsLink(url: "unbound://settings/project") == nil)
    }

    @Test func connectionsRootAndCategoriesAreAddressable() throws {
        #expect(OCSettingsLink(url: "unbound://settings/connections") == .page(.connections))
        let categories: [(OCConnectionCategory, String)] = [
            (.all, "all"),
            (.providers, "models"),
            (.plugins, "plugins"),
            (.skills, "skills"),
            (.design, "design"),
            (.developer, "developer"),
            (.productivity, "productivity"),
            (.search, "search"),
        ]
        for (category, slug) in categories {
            let string = "unbound://settings/connections/" + slug
            let link = try #require(OCSettingsLink(url: string))
            #expect(link == .connection(.category(category)))
            #expect(link.url.absoluteString == string)
        }
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/providers")) == .connection(.category(.providers)))
    }

    @Test func namedConnectionDestinationsAreAddressable() throws {
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/github")) == .connection(.github))
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/google-drive")) == .connection(.googleDrive))
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/drive")) == .connection(.googleDrive))
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/chrome")) == .connection(.chrome))
        for name in ["x", "composio", "recap", "device-router", "mystery"] {
            let string = "unbound://settings/connections/" + name
            let link = try #require(OCSettingsLink(url: string))
            #expect(link == .connection(.named(name)))
            #expect(link.url.absoluteString == string)
        }
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/provider/openai")) == .connection(.provider("openai")))
        #expect(try #require(OCSettingsLink(url: "unbound://settings/connections/service/device-router")) == .connection(.service("device-router")))
        let server = try #require(OCSettingsLink(url: "unbound://settings/connections/server/My%20Server"))
        #expect(server == .connection(.server("My Server")))
        #expect(server.url.absoluteString == "unbound://settings/connections/server/My%20Server")
    }

    @Test func rootAndNotificationsKeepWorking() throws {
        #expect(OCSettingsLink(url: "unbound://settings") == .root)
        #expect(OCSettingsLink(url: "unbound://settings/") == .root)
        #expect(try #require(OCSettingsLink(url: "unbound://settings/notifications")) == .page(.notifications))
        #expect(try #require(OCSettingsLink(url: "unbound://settings/notifications/")) == .page(.notifications))
        let navigation = OCSettingsNavigation(link: .page(.notifications))
        #expect(navigation.selection == .notifications)
        #expect(navigation.compactPath == [.notifications])
    }

    @Test func unknownAndMalformedLinksAreIgnored() {
        let invalid = [
            "",
            "https://settings/general",
            "unbound://other/general",
            "unbound://settings/unknown",
            "unbound://settings/general/extra",
            "unbound://settings/connections/design/extra",
            "unbound://settings/notifications?x=1",
            "unbound://settings/notifications#top",
            "unbound://user@settings/general",
        ]
        for string in invalid {
            #expect(OCSettingsLink(url: string) == nil, "\(string) should not navigate")
        }
    }

    @Test func typedAccountsRequireTheExactIDAndAccountType() {
        let model = OCProviderEntry(id: "example", name: "Example Model", integration: nil, available: true)
        let app = OCProviderEntry(id: "device-router", name: "Device Router", integration: nil, available: true)
        let entries = [model, app]
        #expect(OCConnectionRoute.provider("example").typedEntry(in: entries)?.id == "example")
        #expect(OCConnectionRoute.service("device-router").typedEntry(in: entries)?.id == "device-router")
        #expect(OCConnectionRoute.provider("device-router").typedEntry(in: entries) == nil)
        #expect(OCConnectionRoute.service("example").typedEntry(in: entries) == nil)
        #expect(OCConnectionRoute.service("Device Router").typedEntry(in: entries) == nil)
        #expect(OCConnectionRoute.provider("Example Model").typedEntry(in: entries) == nil)
        #expect(OCConnectionRoute.provider("EXAMPLE").typedEntry(in: entries) == nil)
        #expect(OCConnectionRoute.service("missing").typedEntry(in: entries) == nil)
    }

    @Test func navigationLandsInCompactStackAndSplitSelection() {
        var navigation = OCSettingsNavigation()
        #expect(navigation.selection == .models)
        #expect(navigation.compactPath.isEmpty)
        #expect(navigation.connectionRoute == nil)

        navigation.open(.page(.lostDevice))
        #expect(navigation.selection == .lostDevice)
        #expect(navigation.compactPath == [.lostDevice])
        #expect(navigation.connectionRoute == nil)

        navigation.open(.connection(.category(.skills)))
        #expect(navigation.selection == .connections)
        #expect(navigation.compactPath == [.connections])
        #expect(navigation.connectionRoute == .category(.skills))

        navigation.open(.connection(.server("demo")))
        #expect(navigation.selection == .connections)
        #expect(navigation.compactPath == [.connections])
        #expect(navigation.connectionRoute == .server("demo"))

        navigation.select(.general)
        #expect(navigation.selection == .general)
        #expect(navigation.compactPath == [.connections])
        #expect(navigation.connectionRoute == nil)

        navigation.open(.root)
        #expect(navigation.selection == .models)
        #expect(navigation.compactPath.isEmpty)
        #expect(navigation.connectionRoute == nil)
    }

    @Test func layoutChangeKeepsTheCurrentPageInBothDirections() {
        var route = OCSettingsNavigation(link: .page(.general))
        // Split sidebar selections leave the compact path alone until the window narrows.
        route.select(.connections)
        route.compactPath = [.help]
        route.syncForLayout(showsSplit: false)
        #expect(route.selection == .connections)
        #expect(route.compactPath == [.connections])

        // A page pushed in the compact stack becomes the page shown beside the split list.
        route.compactPath = [.lostDevice]
        route.syncForLayout(showsSplit: true)
        #expect(route.selection == .lostDevice)
        #expect(route.compactPath == [.lostDevice])
    }

    @Test func layoutChangeKeepsDirectConnectionSubroutes() {
        var route = OCSettingsNavigation(link: .connection(.provider("example")))
        route.syncForLayout(showsSplit: true)
        #expect(route.selection == .connections)
        #expect(route.compactPath == [.connections])
        #expect(route.connectionRoute == .provider("example"))
        route.syncForLayout(showsSplit: false)
        #expect(route.selection == .connections)
        #expect(route.compactPath == [.connections])
        #expect(route.connectionRoute == .provider("example"))
    }

    @Test func everySettingsRouteSurvivesLayoutChanges() {
        let pages: [OCSettingsPage] = [
            .general, .models, .voice, .dictation, .usage, .proactive, .instructions, .permissions,
            .connections, .appearance, .notifications, .lostDevice, .server, .setupChecklist, .help, .advanced
        ] + OCProjectRoute.allCases.map { OCSettingsPage.project($0) }
        for page in pages {
            var route = OCSettingsNavigation(link: .page(page))
            route.syncForLayout(showsSplit: true)
            #expect(route.selection == page)
            #expect(route.compactPath == [page])
            route.syncForLayout(showsSplit: false)
            #expect(route.selection == page)
            #expect(route.compactPath == [page])
        }
    }
}

import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit

struct OCSettingsLayoutTests {
    private static let sources = (0..<3).reduce(URL(fileURLWithPath: #filePath)) { url, _ in
        url.deletingLastPathComponent()
    }.appending(path: "Sources/OpenCodeKit")

    private static func source(_ name: String) throws -> String {
        try String(contentsOf: Self.sources.appending(path: name), encoding: .utf8)
    }

    @MainActor @Test func aPresentedSheetHoldsTheSettingsLayoutUntilItCloses() {
        let edit = OCOpenEdit()
        let pages = OCPageStack()
        let hold = OCPageStack.Scope()
        hold.update(in: pages, pushed: true)
        #expect(!OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit, subpage: pages.isPushed))
        #expect(OCSettingsHome.showsIPadSplit(preferred: false, current: true, edit: edit, subpage: pages.isPushed))
        hold.update(in: pages, pushed: false)
        #expect(OCSettingsHome.showsIPadSplit(preferred: true, current: false, edit: edit, subpage: pages.isPushed))
    }

    @MainActor @Test func scheduleWideLayoutWaitsWhileADetailIsOpen() {
        // A pushed Morning brief stays pushed when the window grows past 820pt.
        #expect(!OCSchedules.wideLayout(fits: true, current: false, detailOpen: true))
        // A side-by-side schedule editor stays open when the window shrinks below 820pt.
        #expect(OCSchedules.wideLayout(fits: false, current: true, detailOpen: true))
        // The bare list still adapts in both directions.
        #expect(OCSchedules.wideLayout(fits: true, current: false, detailOpen: false))
        #expect(!OCSchedules.wideLayout(fits: false, current: true, detailOpen: false))
    }

    @MainActor @Test func scheduleWideDetailReflowsOverTheListAt350ptAndBack() {
        let opened = OCSchedules.wideLayout(fits: OCSchedules.fitsWide(900), current: false, detailOpen: false)
        #expect(opened)
        #expect(OCSchedules.detailPlacement(fitsWide: OCSchedules.fitsWide(900)) == .beside)

        let narrowed = OCSchedules.wideLayout(fits: OCSchedules.fitsWide(350), current: opened, detailOpen: true)
        #expect(narrowed)
        #expect(OCSchedules.detailPlacement(fitsWide: OCSchedules.fitsWide(350)) == .over)

        let expanded = OCSchedules.wideLayout(fits: OCSchedules.fitsWide(900), current: narrowed, detailOpen: true)
        #expect(expanded)
        #expect(OCSchedules.detailPlacement(fitsWide: OCSchedules.fitsWide(900)) == .beside)
    }

    @Test func scheduleWideDetailReflowsTheSameContentOverTheList() throws {
        let schedules = try Self.source("OCSchedules.swift")
        #expect(schedules.contains("AnyLayout(HStackLayout(spacing: 0))"))
        #expect(schedules.contains("AnyLayout(ZStackLayout())"))
        #expect(schedules.contains(".allowsHitTesting(alongside)"))
        #expect(schedules.contains(".accessibilityHidden(!alongside)"))
    }

    @Test func settingsPushedDestinationsTrackThemselves() throws {
        let picker = try Self.source("OCSessionModelPicker.swift")
        #expect(!picker.contains("NavigationLink {"))
        #expect(picker.contains("OCPageLink"))

        let choice = try Self.source("OCModelChoiceSheet.swift")
        let destination = try #require(choice.range(of: ".navigationDestination(item: $windowOption)"))
        #expect(String(choice[destination.lowerBound...]).contains(".ocTracksSubpage()"))
    }

    @Test func settingsSheetPresentersHoldTheLayout() throws {
        for name in ["OCDictationSettingsPage.swift", "OCServerPage.swift", "OCConnectionsPage.swift",
                     "OCChannelSettings.swift", "OCRepositoriesView.swift", "OCLearnHelpPage.swift",
                     "OCSchedules.swift", "OCSessionModelPicker.swift"] {
            #expect(try Self.source(name).contains(".ocHoldsLayout(while:"), "\(name) presents a sheet without holding the layout")
        }
    }
}

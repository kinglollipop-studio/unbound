import JavaScriptCore
import Testing
@testable import OpenCodeKit

/// What the screen's page receives when a finger was held and then moved, with the app's script in place.
@MainActor private func dragArrives(on page: String) throws -> String {
    let context = try #require(JSContext())
    context.evaluateScript("""
    const window = {}, listeners = [], arrived = []
    class CustomEvent {
      constructor(type, init) { this.type = type; this.detail = init.detail }
      stopImmediatePropagation() { this.stopped = true }
    }
    const document = { addEventListener: (type, listener) => listeners.push([type, listener]) }
    const canvas = { dispatchEvent: (event) => {
      event.target = canvas
      for (const [type, listener] of listeners) if (type === event.type && !event.stopped) listener(event)
      if (!event.stopped) arrived.push(event.detail.type)
    } }
    """)
    context.evaluateScript(OCServerChromeDisplay.scrollWithOneFinger)
    context.evaluateScript(page)
    context.evaluateScript("canvas.dispatchEvent(new CustomEvent('gesturestart', { detail: { type: 'drag', clientX: 1, clientY: 2 } }))")
    #expect(context.exception == nil)
    return context.evaluateScript("arrived.join()").toString()
}

@Test @MainActor func aPageThatScrollsItselfKeepsItsDrag() throws {
    #expect(try dragArrives(on: "window.serverChrome = { cover() {} }") == "drag")
}

@Test @MainActor func anOlderPageScrollsWithOneFinger() throws {
    #expect(try dragArrives(on: "window.serverChrome = {}") == "twodrag")
}

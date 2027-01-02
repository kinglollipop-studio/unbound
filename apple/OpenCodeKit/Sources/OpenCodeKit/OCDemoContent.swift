import Foundation

/// The words, code and page of the sample shop. The tutorial shows the same story.
enum OCDemoContent {
    static let project = "Driftwood"
    static let directory = "/demo/driftwood"
    static let projectID = "prj_demo_driftwood"
    static let example = "Checkout crashes when the cart is empty. Also, what would dark mode take?"
    static let honest = "This demo uses prepared replies. "
    static let opening = """
    Checkout reads `items[0].currency` before it checks for an empty cart. I’ll add a guard and sketch dark mode alongside it.
    """
    static let question = "Where should the empty cart link go?"
    static let command = "npm test -- checkout"
    static let artifactID = "art_demo_driftwood_dark"
    static let artifactTitle = "Driftwood · Dark mode"

    /// Where the empty cart sends a shopper.
    struct Link: Equatable, Sendable {
        let label: String
        let path: String

        static let browse = Link(label: "Browse the shop", path: "/shop")
        static let saved = Link(label: "View saved items", path: "/saved")
        static let all = [browse, saved]

        /// The card offers two links. Its Change page also takes the person's own words.
        init?(answer: String) {
            let words = answer.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !words.isEmpty else { return nil }
            self = Self.all.first { $0.label == words } ?? Link(label: String(words.prefix(40)), path: Self.browse.path)
        }

        private init(label: String, path: String) {
            self.label = label
            self.path = path
        }

        /// The label inside a page or code, where a typed answer must stay plain words.
        var plain: String { label.filter { !"<>&\"'`\\{}".contains($0) } }
    }

    /// Short lines, so the change can be read whole on a phone.
    static func addedLines(_ link: Link) -> [String] {
        ["  if (!items.length) {",
         "    return (",
         "      <a href=\"\(link.path)\">",
         "        \(link.plain)",
         "      </a>",
         "    );",
         "  }"]
    }

    static func patch(_ link: Link) -> String {
        """
        --- a/src/Checkout.tsx
        +++ b/src/Checkout.tsx
        @@ -1,9 +1,\(9 + addedLines(link).count) @@
         function Checkout({ items }: Props) {
        \(addedLines(link).map { "+" + $0 }.joined(separator: "\n"))
           const currency = items[0].currency;
           return (
             <PaymentForm
               items={items}
               currency={currency}
             />
           );
         }
        """
    }

    static func codeReply(_ link: Link) -> String {
        """
        Checkout.tsx · \(addedLines(link).count) lines added

        ```tsx
        function Checkout({ items }: Props) {
        \(addedLines(link).joined(separator: "\n"))
          const currency = items[0].currency;
          return (
            <PaymentForm
              items={items}
              currency={currency}
            />
          );
        }
        ```

        The early return keeps an empty cart out of the payment form. Carts with items still use the first item’s currency.
        """
    }

    static let testOutput = """
    $ npm test -- checkout
    > vitest run checkout

    ✓ checkout.test.tsx (3 tests)
      Tests  3 passed (3)
    """

    static func cases(_ link: Link) -> String {
        """
        - **Empty cart:** Shows “\(link.label)” instead of a payment form.
        - **One item:** Shows the payment form with the item’s currency.
        - **Two items:** Passes both items to the payment form.
        """
    }

    static let themeAdvice = "Use the system theme by default and let shoppers switch. Keep product colors the same in both themes."

    static func summary(_ link: Link, tested: Bool) -> String {
        """
        An empty cart now shows “\(link.label)”. \(tested ? "All three checkout tests passed." : "I reviewed three cases but didn’t run the tests.")

        For dark mode, I’d move the colors into CSS variables, follow the system theme and check contrast in both modes.
        """
    }

    private static let page = Bundle.module.url(forResource: "demo-shop", withExtension: "html")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "<!doctype html><title>Driftwood</title><h1>Driftwood</h1>"

    /// The shop itself: one page with no outside files, so it opens without a network.
    static func shop(_ link: Link) -> String {
        page.replacingOccurrences(of: "__SAVED__", with: link == .saved ? "true" : "false")
            .replacingOccurrences(of: "__LINK__", with: link.plain)
    }
}
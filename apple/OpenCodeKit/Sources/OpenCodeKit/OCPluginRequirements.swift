import Foundation

/// Compact setup facts shown before Install. Facts come from each plugin's
/// pinned guide; a source that doesn't state an account, key or fee leaves it
/// `nil` instead of promising a free, keyless or account-free setup.
struct OCPluginRequirements: Equatable, Sendable {
    let runsOn: String
    let account: String?
    let key: String?
    let cost: String?

    init(runsOn: String = "Your OpenCode server", account: String? = nil,
         key: String? = nil, cost: String? = nil) {
        self.runsOn = runsOn
        self.account = account
        self.key = key
        self.cost = cost
    }

    private static let guideFacts: [String: Self] = [
        "unbound.artifacts": .init(
            cost: "No extra fee. Making one uses your AI plan as usual."),
        "unbound.coordinator": .init(
            cost: "No extra fee. Each worker uses your AI plan too, so big jobs use more of it."),
        "unbound.proactive": .init(
            account: "Optional: your mail, calendar or messages, if you connect them.",
            cost: "No extra fee. Its checks use your AI plan, and what it reads goes to the AI you chose. Connected services may bill on their own."),
        "unbound.fallback": .init(
            cost: "The backup AI may charge for what it does. It gets the same conversation as the first one."),
        "unbound.limits": .init(
            account: "An AI account you’re already signed in to.",
            cost: "No fee. It only shows your usage and never buys credits."),
        "unbound.chrome": .init(
            runsOn: "Your OpenCode server, plus Chrome on a Mac you connect.",
            cost: "No extra fee. Your AI plan and the websites you use have their own costs."),
        "unbound.nanolize": .init(
            runsOn: "Your OpenCode server"),
        "unbound.bloodshot": .init(
            account: "No account needed.",
            cost: "No fee for making films. Paid voices, footage or AI video stay off unless you turn them on."),
        "unbound.openfilm": .init(
            account: "No account needed.",
            cost: "No fee for making films. Paid voices, footage or AI video stay off unless you turn them on."),
        "unbound.bloodmotion": .init(
            account: "No account needed.",
            cost: "No fee for making films. Paid voices, footage or AI video stay off unless you turn them on."),
        "tartinerlabs.design": .init(
            account: "Optional: App Store Connect access for regional App Store pricing reviews."),
        "tartinerlabs.workflow": .init(
            account: "Optional: sign in to GitHub or GitLab for remote Git commands."),
        "@slkiser/opencode-quota.server": .init(
            account: "Uses your existing provider accounts on the server.",
            key: "Uses your existing provider credentials.",
            cost: "Spending estimates may differ from your provider’s bill."),
        "opencode.figma": .init(
            account: "Sign in to Figma after installing. You’ll need access to the files.",
            key: "Use Figma sign-in, not an API key.",
            cost: "Figma limits use by plan and seat."),
        "ensemble": .init(
            cost: "Each teammate uses your AI plan or API credit."),
        "oh-my-opencode-slim": .init(
            cost: "Its helper agents use your AI plan or API credit too."),
        "opencode-mem": .init(
            cost: "Saving memories can use your AI plan. It also downloads a model to your server."),
        "opencode-magic-context": .init(
            cost: "It makes extra AI requests and keeps notes on your server."),
        "opencode.s3-artifacts": .init(
            account: "An S3-compatible bucket in your storage account.",
            key: "Credentials that can write and delete files in the chosen location.",
            cost: "Storage provider charges apply; anyone with the link can read published files."),
        "opencode.cloudflare-artifacts": .init(
            account: "A Cloudflare account with a workers.dev address.",
            key: "An authorized Cloudflare API token.",
            cost: "Published files are public and can create billable resources."),
        "opencode.vercel-artifacts": .init(
            account: "A Vercel account. If your token works across teams, include your team ID.",
            key: "A Vercel access token.",
            cost: "Publishing can make files public and incur Vercel charges."),
    ]

    static let all: [String: Self] = Dictionary(uniqueKeysWithValues: OCPlugin.catalog.map { item in
        (item.id, guideFacts[item.id] ?? .init())
    })
}

extension OCPlugin {
    var requirements: OCPluginRequirements? {
        guard OCPlugin.catalog.contains(self) else { return nil }
        return OCPluginRequirements.all[id]
    }
}

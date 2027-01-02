import Foundation

/// Setup addresses. Discovery does not contact a server or load its tools.
package struct OpenCodeMCPPreset: Identifiable, Hashable, Sendable {
    package let id: String
    package let title: String
    package let summary: String
    package let symbol: String
    package let address: String
    package let documentation: URL?
    /// True when the user may supply a different server for this connection.
    package let editableAddress: Bool
    /// True when the address is only a neutral example and must be entered by the user.
    package let requiresAddress: Bool
    /// A neutral example address shown as a field prompt, never used to connect by default.
    package let addressPlaceholder: String?
    /// True when a plain http:// address is allowed for this server, such as one on the OpenCode machine.
    package let allowsHTTP: Bool
    /// Request header that carries an API key, when the user may paste one instead of signing in.
    package let apiKeyHeader: String?
    /// A short note shown beneath the address field only while the address is localhost, such as where it points.
    package let localAddressHint: String?
    /// Path in the public repository to an OpenCode skill source added with this connection.
    package let skillPath: String?
    /// Commit of the public repository that holds the skill source.
    package let skillRevision: String?
    let overview: String
    let example: String
    let access: String
    private let searchAliases: [String]

    private init(_ id: String, _ title: String, _ summary: String, _ symbol: String, _ address: String, _ docs: String?,
                 overview: String, example: String, access: String, searchAliases: [String] = [],
                 editableAddress: Bool = false, requiresAddress: Bool = false, addressPlaceholder: String? = nil,
                 allowsHTTP: Bool = false, apiKeyHeader: String? = nil, localAddressHint: String? = nil,
                 skillPath: String? = nil, skillRevision: String? = nil) {
        self.id = id
        self.title = title
        self.summary = summary
        self.symbol = symbol
        self.address = address
        self.documentation = docs.flatMap { URL(string: $0) }
        self.editableAddress = editableAddress
        self.requiresAddress = requiresAddress
        self.addressPlaceholder = addressPlaceholder
        self.allowsHTTP = allowsHTTP
        self.apiKeyHeader = apiKeyHeader
        self.localAddressHint = localAddressHint
        self.skillPath = skillPath
        self.skillRevision = skillRevision
        self.overview = overview
        self.example = example
        self.access = access
        self.searchAliases = searchAliases
    }

    package static func matching(_ query: String) -> [Self] {
        all.filter { matches(query, preset: $0) }
    }

    /// The marked skill source this connection adds. The query marks it as ours and keeps the folder path working.
    func skillSource(connection name: String, profile: OCBuildProfile) -> URL? {
        guard let skillPath, let skillRevision,
              let base = profile.publicRepoRawURL(skillPath, revision: skillRevision),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        parts.path += "/"
        parts.queryItems = [URLQueryItem(name: "unbound", value: "\(id)-\(name)")]
        return parts.url
    }

    /// The connection name in one of our marked skill sources for this preset, including older pins.
    func skillConnection(in source: URL, profile: OCBuildProfile) -> String? {
        guard let skillPath, profile.ownsPinnedSkillSource(source, path: skillPath),
              let parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              let items = parts.queryItems, items.count == 1, items[0].name == "unbound",
              let value = items[0].value, value.hasPrefix("\(id)-") else { return nil }
        let name = String(value.dropFirst("\(id)-".count))
        return OCMCPRemote.validName(name) ? name : nil
    }

    /// A familiar name is not evidence that an endpoint belongs to a service.
    static func verified(address: String?, among presets: [Self] = all) -> Self? {
        guard let address else { return nil }
        return presets.first { !$0.requiresAddress && $0.address == address && $0.addressPlaceholder != address }
    }

    static func terms(in query: String) -> [Substring] {
        query.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
    }

    static func matches(_ query: String, preset: Self?, labels: [String] = []) -> Bool {
        let terms = terms(in: query)
        guard !terms.isEmpty else { return query.allSatisfy(\.isWhitespace) }
        let presetLabels = preset.map { [$0.id, $0.title, $0.summary, $0.address] + $0.searchAliases } ?? []
        let searchable = labels + presetLabels
        return terms.allSatisfy { term in
            searchable.contains { $0.localizedStandardContains(String(term)) }
        }
    }

    package static let all = catalog(profile: .current)

    static let recapPlaceholderAddress = "https://recap.example.com/mcp"
    static let graphbanPlaceholderAddress = "https://graphban.example.com/api/mcp"
    /// Commit holding docs/graphban-skill. Update this pin together with the skill and presets.
    package static let graphbanSkillRevision = "856b8d22d20d33f8de3402a65ec34e78333f583e"

    private static func recapPreset(_ profile: OCBuildProfile) -> Self {
        let recap = profile.recap
        return .init("recap", "Recap", "Search conversations, transcripts and recaps", "waveform",
              recap?.address ?? recapPlaceholderAddress,
              profile.recapDocumentationURL?.absoluteString,
              overview: "Find recorded conversations and bring their transcripts and recaps into a conversation.",
              example: "Find the conversation where we discussed launch timing and summarize the decision.",
              access: "Sign in to your own Recap server to search conversations available to your account. Enter your server address, such as https://recap.example.com/mcp.",
              editableAddress: true,
              requiresAddress: recap == nil,
              addressPlaceholder: recapPlaceholderAddress)
    }

    /// Recap is always offered, with a neutral example until the user enters their own server.
    static func catalog(profile: OCBuildProfile) -> [Self] {
        var entries = publicPresets
        let index = entries.firstIndex { $0.id == "sanity" } ?? entries.endIndex
        entries.insert(recapPreset(profile), at: index)
        return entries
    }

    private static let publicPresets: [Self] = [
        .init("airtable", "Airtable", "Bases, tables and records", "tablecells",
              "https://mcp.airtable.com/mcp", "https://support.airtable.com/articles/9897799762-Using-the-Airtable-MCP-server",
              overview: "Find and organize records in Airtable bases and inspect table and field definitions.",
              example: "Which launch tasks are overdue in the Product Roadmap base?",
              access: "Choose the bases to authorize when signing in. Your Airtable role and standard API limits apply."),
        .init("amplitude", "Amplitude", "Product analytics and experiments · US", "chart.xyaxis.line",
              "https://mcp.amplitude.com/mcp", "https://amplitude.com/docs/amplitude-ai/amplitude-mcp",
              overview: "Explore funnels, cohorts and experiments in US-hosted Amplitude projects.",
              example: "Compare signup-to-activation conversion by platform over the past month.",
              access: "Sign in to your US organization. MCP is included on all plans and uses your Amplitude role."),
        .init("amplitude-eu", "Amplitude EU", "Product analytics and experiments · Europe", "chart.xyaxis.line",
              "https://mcp.eu.amplitude.com/mcp", "https://amplitude.com/docs/amplitude-ai/amplitude-mcp",
              overview: "Explore funnels, cohorts and experiments in EU-hosted Amplitude projects.",
              example: "Which step of our onboarding funnel lost the most users last week?",
              access: "Sign in to your EU organization. MCP is included on all plans and uses your Amplitude role."),
        .init("astro", "Astro Docs", "Astro guides and API reference", "book",
              "https://mcp.docs.astro.build/mcp", "https://docs.astro.build/en/guides/build-with-ai/",
              overview: "Look up Astro concepts, configuration and examples from the official docs.",
              example: "Find the recommended way to add a server-rendered route to a mostly static Astro site.",
              access: "This endpoint searches public Astro documentation."),
        .init("atlassian", "Atlassian Rovo", "Jira work items and Confluence pages", "checklist",
              "https://mcp.atlassian.com/v2/mcp", "https://developer.atlassian.com/cloud/rovo-mcp/guides/getting-started/",
              overview: "Find Jira work items and Confluence pages, and make updates where your Atlassian role allows.",
              example: "Summarize unresolved issues in the launch epic and link the planning pages.",
              access: "Sign in to your Atlassian Cloud site. Site policies and existing Jira and Confluence permissions apply."),
        .init("attio", "Attio", "CRM records, notes and tasks", "person.2",
              "https://mcp.attio.com/mcp", "https://attio.com/platform/mcp",
              overview: "Look up people, companies and deals in Attio, along with their notes and tasks.",
              example: "Summarize the last three notes on the Acme company record.",
              access: "Sign in to the Attio workspace you want to use. Access follows your account’s permissions."),
        .init("aws-docs", "AWS", "AWS documentation and account operations · US East", "book",
              "https://aws-mcp.us-east-1.api.aws/mcp", "https://docs.aws.amazon.com/agent-toolkit/latest/userguide/getting-started-aws-mcp-server.html",
              overview: "Look up AWS documentation and use authorized AWS APIs from the US East (N. Virginia) endpoint.",
              example: "Find the AWS guidance on moving older S3 objects into archival storage.",
              access: "Account operations require AWS sign-in and IAM permissions. Standard AWS charges can apply to the resources you use."),
        .init("better-design", "Better Design", "Design systems, icons and UI reviews", "paintpalette",
              "https://better-design.com/api/mcp", "https://better-design.com/mcp/install/opencode",
              overview: "Bring design-system guidance, UI patterns and visual review checks into a coding conversation.",
              example: "Review my settings screen for hierarchy, spacing and accessibility.",
              access: "The Developer plan includes core guidance. Private brand guidance and other tools depend on the plan."),
        .init("buildkite", "Buildkite", "CI pipelines, builds and job logs", "hammer",
              "https://mcp.buildkite.com/mcp", "https://buildkite.com/docs/apis/mcp-server/remote/configuring-ai-tools",
              overview: "Look up Buildkite pipelines, builds and job logs when diagnosing a CI failure.",
              example: "Which job first failed on the most recent build of the main branch?",
              access: "Authorize Buildkite in your browser. Organization permissions and IP allowlists can affect access."),
        .init("clickup", "ClickUp", "Tasks, Docs and team chat", "checklist",
              "https://mcp.clickup.com/mcp", "https://help.clickup.com/hc/en-us/articles/33335772678423-What-is-ClickUp-MCP",
              overview: "Search ClickUp tasks, Docs and Chat, and maintain work in the spaces you authorize.",
              example: "Find the overdue release tasks and summarize their blockers.",
              access: "Choose your workspaces at sign-in. Tool use follows your role and workspace plan’s rate limits."),
        .init("cloudflare", "Cloudflare", "Manage infrastructure with the Cloudflare API", "cloud",
              "https://mcp.cloudflare.com/mcp", "https://developers.cloudflare.com/agents/model-context-protocol/cloudflare/servers-for-cloudflare/",
              overview: "Inspect and manage Cloudflare resources such as DNS, Workers and R2 using your account’s API permissions.",
              example: "List the Worker deployments for my staging account.",
              access: "Authorize Cloudflare account access. API operations follow the approved permissions, and product usage rates apply."),
        .init("cloudflare-docs", "Cloudflare Docs", "Search product and developer guides", "book",
              "https://docs.mcp.cloudflare.com/mcp", "https://developers.cloudflare.com/agents/model-context-protocol/cloudflare/servers-for-cloudflare/",
              overview: "Search Cloudflare developer documentation for product guides, configuration details and examples.",
              example: "Find the Workers guide for using an R2 bucket binding.",
              access: "This endpoint uses public documentation."),
        .init("cloudinary", "Cloudinary Assets", "Image and video assets, tags and folders", "photo.on.rectangle",
              "https://asset-management.mcp.cloudinary.com/mcp", "https://cloudinary.com/documentation/cloudinary_llm_mcp",
              overview: "Find images and videos and manage tags, metadata and folders in a Cloudinary environment.",
              example: "Find the photos tagged summer-campaign and list the folders they’re in.",
              access: "Authorize the relevant Cloudinary product environment. Account permissions control which assets can be changed."),
        .init("cloudinary-analysis", "Cloudinary Analysis", "Asset tagging, recognition and moderation", "photo",
              "https://analysis.mcp.cloudinary.com/mcp", "https://cloudinary.com/documentation/cloudinary_llm_mcp",
              overview: "Analyze Cloudinary assets for tags, detected objects and moderation signals.",
              example: "Identify the objects in these catalog images so I can decide how to tag them.",
              access: "Authorize the product environment containing your media. Available analysis features and usage depend on your plan."),
        .init("cloudinary-video", "Cloudinary Video", "Live streams, video generation and analysis", "film",
              "https://video.mcp.cloudinary.com/mcp", "https://cloudinary.com/documentation/cloudinary_llm_mcp",
              overview: "Manage live streams and inspect video content with Cloudinary’s video tools.",
              example: "List the live streams and their configured outputs.",
              access: "Authorize your product environment. Video generation requires the Image to Video add-on, and video usage is metered."),
        .init("coda", "Superhuman Docs", "Coda docs, tables and rows", "doc.text",
              "https://coda.io/apis/mcp", "https://help.coda.io/hc/en-us/articles/44722661982989-Connect-to-the-Coda-MCP",
              overview: "Read and edit Superhuman Docs pages, tables and rows through the supported Coda endpoint.",
              example: "Find the decisions recorded in the launch tracker and link their source rows.",
              access: "Choose which documents or folders to authorize at sign-in. Free-plan requests are limited. The maker plans to retire this older endpoint."),
        .init("composio", "Composio", "Gmail, Google Drive and Google Calendar through Composio", "square.grid.2x2",
              "https://connect.composio.dev/mcp", "https://docs.composio.dev/docs/composio-connect",
              overview: "Connect services such as Gmail, Google Drive and Google Calendar through one Composio connection.",
              example: "Find my agenda in Drive and check when the kickoff is on Google Calendar.",
              access: "Sign in to Composio and authorize each service separately. Available actions depend on the grants for each linked account."),
        .init("contentful", "Contentful", "CMS entries, assets and content models · Global", "doc.text",
              "https://mcp.contentful.com/mcp", "https://www.contentful.com/developers/docs/tools/mcp-server/",
              overview: "Read and manage CMS entries, assets and content models in Contentful Global spaces.",
              example: "Find draft help articles in the staging environment that have no hero image.",
              access: "Sign in to a Global account. Access follows your Contentful role and the space or environment settings."),
        .init("contentful-eu", "Contentful EU", "CMS entries, assets and content models · Europe", "doc.text",
              "https://mcp.eu.contentful.com/mcp", "https://www.contentful.com/developers/docs/tools/mcp-server/",
              overview: "Read and manage CMS entries, assets and content models in EU-hosted Contentful spaces.",
              example: "Show which localized product entries are still drafts in the EU space.",
              access: "Sign in to an EU account. Access follows your Contentful role and the space or environment settings."),
        .init("context7", "Context7", "Library documentation and code examples", "books.vertical",
              "https://mcp.context7.com/mcp", "https://context7.com/docs/clients/opencode",
              overview: "Look up library documentation and code examples for the version you’re using.",
              example: "Use Context7 to find how to set up middleware in my version of Next.js.",
              access: "Context7 uses its own rate limits. Sign in to use the limits attached to your account."),
        .init("datadog", "Datadog", "Metrics, logs and monitors · US1", "waveform.path",
              "https://mcp.datadoghq.com/v1/mcp", "https://docs.datadoghq.com/mcp_server/setup/",
              overview: "Investigate logs, metrics, monitors and dashboards from a Datadog US1 organization.",
              example: "Which monitors have been in alert since yesterday’s deployment?",
              access: "Use a US1 organization with MCP enabled. Your role and the scopes you authorize determine whether tools can read or write."),
        .init("datadog-eu", "Datadog EU", "Metrics, logs and monitors · Europe", "waveform.path",
              "https://mcp.datadoghq.eu/v1/mcp", "https://docs.datadoghq.com/mcp_server/setup/",
              overview: "Investigate logs, metrics, monitors and dashboards from a Datadog EU organization.",
              example: "Compare the error-rate graphs for checkout before and after the release.",
              access: "Use a Datadog EU organization with MCP enabled. Your role and authorized scopes determine which tools can read or write."),
        .init("drawio", "draw.io", "Flowcharts and technical diagrams", "point.3.connected.trianglepath.dotted",
              "https://mcp.draw.io/mcp", "https://www.drawio.com/mcp/",
              overview: "Turn a process or architecture description into an editable draw.io diagram.",
              example: "Draw a flowchart for creating and approving an expense report.",
              access: "No draw.io sign-in required. You can open and revise the diagram in the draw.io editor."),
        .init("elevenlabs", "ElevenLabs", "Voice, media and agent tools", "waveform",
              "https://api.elevenlabs.io/v1/mcp", "https://elevenlabs.io/docs/eleven-api/resources/mcp-server",
              overview: "Make voiceovers, transcribe audio, create images and video, and manage agents in your ElevenLabs workspace.",
              example: "Which voices in my workspace would suit a calm product walkthrough?",
              access: "Sign in to ElevenLabs, choose a workspace and review the requested permissions. Tools follow your approved permissions and workspace role. Generating uses that workspace’s ElevenLabs credits.",
              searchAliases: ["Eleven Labs", "11 Labs"]),
        .init("exa", "Exa", "Web search and page content", "magnifyingglass",
              "https://mcp.exa.ai/mcp", "https://exa.ai/mcp",
              overview: "Search the web and retrieve relevant passages and links from matching pages.",
              example: "Find primary sources on browser support for CSS view transitions.",
              access: "The public endpoint has free daily limits. Higher limits and some tools require an Exa account or key."),
        .init("expo", "Expo", "React Native projects and builds", "iphone",
              "https://mcp.expo.dev/mcp", "https://docs.expo.dev/mcp/",
              overview: "Read Expo documentation and inspect EAS builds, workflow runs and logs for your React Native projects.",
              example: "Show the logs for the latest failed iOS workflow run in this project.",
              access: "Sign in to Expo. Some tools require a paid plan, and operations such as creating a cloud sandbox can incur charges."),
        .init("fellow", "Fellow", "Meeting notes, transcripts and action items", "note.text",
              "https://fellow.app/mcp", "https://help.fellow.ai/en/articles/12622641-fellow-s-mcp-server",
              overview: "Find meeting summaries, transcripts and action items available to you in Fellow.",
              example: "Summarize decisions and follow-up owners from last week’s product sync.",
              access: "A Fellow admin enables MCP for your workspace. Sign-in grants access to meetings you can already view."),
        .init("figma", "Figma", "Design files, components and layouts", "rectangle.3.group",
              "https://mcp.figma.com/mcp", "https://developers.figma.com/docs/figma-mcp-server/",
              overview: "Read design context, components and variables from Figma files you can access.",
              example: "Inspect this Figma frame and summarize its layout, spacing and text styles.",
              access: "Sign in to Figma. Your seat, plan and file permissions determine tool access and call limits."),
        .init("fireflies", "Fireflies.ai", "Meeting transcripts, notes and summaries", "waveform",
              "https://api.fireflies.ai/mcp", "https://guide.fireflies.ai/articles/3039542843-learn-about-fireflies-mcp-server-connect-your-ai-tool",
              overview: "Search Fireflies meeting transcripts and extract decisions, objections and next steps.",
              example: "Find the recurring product requests across this month’s customer interviews.",
              access: "Sign in to Fireflies. Transcript visibility and workspace permissions apply."),
        .init("framer", "Framer", "Website pages, components and CMS content", "rectangle.3.group",
              "https://mcp.framer.com/mcp", "https://www.framer.com/help/articles/getting-started-with-framer-mcp/",
              overview: "Inspect and edit existing Framer projects, including pages, layouts and CMS collections.",
              example: "List the fields in our blog collection and flag inconsistent author entries.",
              access: "Sign in to Framer. The tools use the project permissions of the account you authorize."),
        .init("gitlab", "GitLab", "Projects, issues and merge requests", "chevron.left.forwardslash.chevron.right",
              "https://gitlab.com/api/v4/mcp", "https://docs.gitlab.com/user/model_context_protocol/mcp_server/",
              overview: "Find projects, issues and merge requests on GitLab.com and work with them from chat.",
              example: "Summarize the open merge requests targeting main and link the ones waiting for review.",
              access: "Sign in to GitLab.com. Group owners govern access, and some toolsets require a paid tier."),
        .init("granola", "Granola", "Meeting notes and transcripts", "note.text",
              "https://mcp.granola.ai/mcp", "https://docs.granola.ai/help-center/sharing/integrations/mcp",
              overview: "Find Granola meeting notes and summarize decisions, follow-ups and related conversations.",
              example: "What follow-ups came out of this week’s product planning meetings?",
              access: "Sign in to Granola. The free plan covers recent notes. Transcript lookup and note editing require a paid plan."),
        .init("graphban", "Graphban", "Task board and memory for agents", "checklist",
              graphbanPlaceholderAddress, "https://github.com/asc-me/graphban/blob/main/docs/mcp.md",
              overview: "Read and update tasks on your own Graphban board, and keep notes where the agents working on them can find them.",
              example: "What’s ready next on my Graphban board? Take the top task and tell me when it’s done.",
              access: "Enter your own Graphban server’s address and sign in in your browser, or paste an API key from Graphban’s Settings → API Keys. Sign-in needs an https:// address; a key also works over http:// on this computer, a private network or Tailscale.",
              searchAliases: ["gban", "task board"],
              editableAddress: true, requiresAddress: true, addressPlaceholder: graphbanPlaceholderAddress,
              allowsHTTP: true, apiKeyHeader: "X-API-Key",
              localAddressHint: "localhost means the computer running OpenCode.",
              skillPath: "docs/graphban-skill", skillRevision: graphbanSkillRevision),
        .init("honeycomb", "Honeycomb", "Query observability data and traces", "waveform.path",
              "https://mcp.honeycomb.io/mcp", "https://www.honeycomb.io/technologies/ai-agents",
              overview: "Query Honeycomb observability data and inspect traces to investigate performance or errors.",
              example: "Which endpoint contributed most to high latency in the last hour?",
              access: "Sign in to a team with Honeycomb Intelligence and access to the environment you want to query."),
        .init("huggingface", "Hugging Face", "Browse models, datasets and Spaces", "sparkle.magnifyingglass",
              "https://huggingface.co/mcp", "https://huggingface.co/docs/hub/agents-mcp",
              overview: "Find models, datasets, papers and Spaces on the Hugging Face Hub and compare their published details.",
              example: "Find speech-to-text models for English and compare their published licenses.",
              access: "Use the public Hub catalog or sign in for private resources your account can access."),
        .init("intercom", "Intercom", "Support conversations and customer records · US", "bubble.left.and.bubble.right",
              "https://mcp.intercom.com/mcp", "https://developers.intercom.com/docs/guides/mcp",
              overview: "Find US-hosted Intercom support conversations, contacts and Help Center articles.",
              example: "Summarize this week’s support conversations about failed imports.",
              access: "Authorize a US-hosted workspace. Granted scopes may allow writing notes and articles. Some Fin actions use credits."),
        .init("intercom-eu", "Intercom EU", "Support conversations and customer records · Europe", "bubble.left.and.bubble.right",
              "https://mcp.eu.intercom.com/mcp", "https://developers.intercom.com/docs/guides/mcp",
              overview: "Find EU-hosted Intercom support conversations, contacts and Help Center articles.",
              example: "Which Help Center articles do our EU support threads cite for refunds?",
              access: "Authorize an EU-hosted workspace. Granted scopes may allow writing notes and articles. Some Fin actions use credits."),
        .init("langchain-docs", "LangChain Docs", "LangChain and LangGraph documentation", "book",
              "https://docs.langchain.com/mcp", "https://docs.langchain.com/oss/python/langchain/mcp",
              overview: "Find official LangChain and LangGraph guides, examples and API references.",
              example: "Find the LangGraph docs for interrupting a workflow and resuming it later.",
              access: "This endpoint searches public documentation for the LangChain ecosystem."),
        .init("launchdarkly", "LaunchDarkly", "Feature flags, experiments and releases", "flag",
              "https://mcp.launchdarkly.com/mcp", "https://launchdarkly.com/docs/home/getting-started/mcp-hosted",
              overview: "Inspect LaunchDarkly feature flags and rollout settings and update them if your role allows.",
              example: "Which flags are enabled for all users in the staging environment?",
              access: "Sign in to LaunchDarkly. A Reader role limits account access to reads."),
        .init("linear", "Linear", "Issues, projects and milestones", "checklist",
              "https://mcp.linear.app/mcp", "https://linear.app/docs/mcp",
              overview: "Find and organize Linear issues, projects and milestones within your workspace.",
              example: "Summarize the open blockers in the launch project and link each issue.",
              access: "Sign in to the Linear workspace you want to use. Tools act with the permissions of that account."),
        .init("livekit-docs", "LiveKit Docs", "Realtime audio, video and agents documentation", "book",
              "https://docs.livekit.io/mcp/", "https://docs.livekit.io/reference/developer-tools/docs-mcp/",
              overview: "Look up LiveKit documentation for real-time media, Agents and the client SDKs.",
              example: "Find the LiveKit Agents example for detecting when someone finishes speaking.",
              access: "This endpoint searches public LiveKit guides and references."),
        .init("lucid", "Lucid", "Diagrams, whiteboards and shared documents", "rectangle.connected.to.line.below",
              "https://mcp.lucid.app/mcp", "https://help.lucid.co/hc/en-us/articles/42578801807508-Integrate-Lucid-with-AI-tools-using-the-Lucid-MCP-server",
              overview: "Find accessible Lucid diagrams and use board content as context for planning or review.",
              example: "Summarize the steps in our onboarding process diagram.",
              access: "Sign in to Lucid. The documents and tools available depend on your account’s permissions."),
        .init("microsoft-learn", "Microsoft Learn", "Microsoft documentation and examples", "book",
              "https://learn.microsoft.com/api/mcp", "https://learn.microsoft.com/en-us/training/support/mcp",
              overview: "Search Microsoft Learn and retrieve relevant technical pages and code examples.",
              example: "Find the Microsoft Learn example for deploying an Azure Function with Bicep.",
              access: "This endpoint searches public Microsoft Learn content."),
        .init("mintlify-docs", "Mintlify Docs", "Documentation site configuration and authoring", "book",
              "https://www.mintlify.com/docs/mcp", "https://www.mintlify.com/docs/ai/model-context-protocol",
              overview: "Find configuration and authoring guidance in Mintlify’s own documentation.",
              example: "Find the instructions for setting up a version switcher in a Mintlify docs site.",
              access: "This endpoint searches Mintlify’s public docs. Other Mintlify sites have their own addresses."),
        .init("miro", "Miro", "Whiteboards, diagrams and sticky notes", "rectangle.on.rectangle",
              "https://mcp.miro.com/", "https://developers.miro.com/docs/connecting-miro-mcp-to-ai-coding-tools",
              overview: "Inspect Miro boards and work with items such as sticky notes and diagrams.",
              example: "Summarize the feedback grouped on our retrospective board.",
              access: "Sign in to Miro and approve access. Board permissions determine which content the agent can use."),
        .init("mixpanel", "Mixpanel", "Product analytics and reports · US", "chart.xyaxis.line",
              "https://mcp.mixpanel.com/mcp", "https://docs.mixpanel.com/docs/mcp",
              overview: "Query product funnels, retention and events in US-hosted Mixpanel projects.",
              example: "What percentage of new users complete onboarding within seven days?",
              access: "Sign in to a US project. An organization admin may need to enable MCP, and plan query limits apply."),
        .init("mixpanel-eu", "Mixpanel EU", "Product analytics and reports · Europe", "chart.xyaxis.line",
              "https://mcp-eu.mixpanel.com/mcp", "https://docs.mixpanel.com/docs/mcp",
              overview: "Query product funnels, retention and events in EU-hosted Mixpanel projects.",
              example: "Compare week-one retention for web and mobile users in the EU project.",
              access: "Sign in to an EU project. An organization admin may need to enable MCP, and plan query limits apply."),
        .init("mixpanel-in", "Mixpanel India", "Product analytics and reports · India", "chart.xyaxis.line",
              "https://mcp-in.mixpanel.com/mcp", "https://docs.mixpanel.com/docs/mcp",
              overview: "Query product funnels, retention and events in India-hosted Mixpanel projects.",
              example: "Which onboarding step has the largest drop-off in our India project?",
              access: "Sign in to an India-hosted project. An organization admin may need to enable MCP, and plan query limits apply."),
        .init("monday", "monday.com", "Boards, items and project updates", "checklist",
              "https://mcp.monday.com/mcp", "https://developer.monday.com/api-reference/docs/integrate-with-monday-mcp",
              overview: "Find projects on monday.com and work with boards, items and updates.",
              example: "List the items on the launch board that are marked stuck.",
              access: "Sign in to monday.com. Board permissions govern which items you can see or change."),
        .init("neon", "Neon", "Postgres databases and branches", "cylinder",
              "https://mcp.neon.tech/mcp", "https://neon.com/docs/ai/neon-mcp-server",
              overview: "Inspect Neon Postgres projects and branches, and run database operations with authorized access.",
              example: "List the branches and explain which one is used for staging.",
              access: "Sign in to Neon. Branches and queries can consume your plan limits. The server includes write tools."),
        .init("notion", "Notion", "Pages, databases and workspaces", "doc.text",
              "https://mcp.notion.com/mcp", "https://developers.notion.com/guides/mcp/get-started-with-mcp",
              overview: "Search, read and edit Notion pages and databases available to your connection.",
              example: "Summarize the release checklist and link its source pages.",
              access: "Sign in to Notion and review the workspace access you grant. Tools follow your account’s permissions."),
        .init("openai-docs", "OpenAI Docs", "API reference and developer guides", "book",
              "https://developers.openai.com/mcp", "https://developers.openai.com/learn/docs-mcp",
              overview: "Look up OpenAI API reference and developer guidance from the official documentation.",
              example: "Find the Responses API guide for validating structured JSON output.",
              access: "The docs endpoint does not require an OpenAI API key. Model API usage is separate."),
        .init("otter", "Otter.ai", "Meeting transcripts and summaries", "waveform",
              "https://mcp.otter.ai/mcp", "https://help.otter.ai/hc/en-us/articles/35287607569687-Otter-MCP-Server",
              overview: "Find Otter meetings and retrieve transcripts, summaries and decisions.",
              example: "Summarize the decisions and owners from the latest project kickoff.",
              access: "Sign in to Otter and authorize the meetings you want the connection to access."),
        .init("penpot", "Penpot", "Design files, components and styles", "paintpalette",
              "https://design.penpot.app/mcp/stream", "https://help.penpot.app/mcp/",
              overview: "Read and modify components, styles, tokens and layers in a connected Penpot design file.",
              example: "Audit the spacing tokens used by components on the settings page.",
              access: "Sign in, then open a Penpot file and choose MCP → Connect. The connected session includes editing tools."),
        .init("posthog", "PostHog", "Product analytics and feature flags · US", "chart.xyaxis.line",
              "https://mcp.posthog.com/mcp", "https://posthog.com/docs/model-context-protocol",
              overview: "Investigate product events, insights and feature flags in US-hosted PostHog projects.",
              example: "Find which referral sources brought the most activated users this month.",
              access: "Sign in to your US project. Available actions depend on the authorized scopes, and PostHog usage limits apply."),
        .init("posthog-eu", "PostHog EU", "Product analytics and feature flags · Europe", "chart.xyaxis.line",
              "https://mcp-eu.posthog.com/mcp", "https://posthog.com/docs/model-context-protocol",
              overview: "Investigate product events, insights and feature flags in EU-hosted PostHog projects.",
              example: "Compare activation for two onboarding variants in the EU project.",
              access: "Sign in to your EU project. Available actions depend on the authorized scopes, and PostHog usage limits apply."),
        .init("prisma", "Prisma", "Prisma Postgres databases and projects", "cylinder",
              "https://mcp.prisma.io/mcp", "https://www.prisma.io/docs/ai/tools/mcp-server",
              overview: "Inspect Prisma Postgres projects and databases and use supported Prisma platform tools.",
              example: "List the databases in my Prisma project and identify the development one.",
              access: "Sign in to Prisma. Account grants and plan limits apply to managed resources."),
        .init("railway", "Railway", "Services and deployments", "train.side.front.car",
              "https://mcp.railway.com", "https://docs.railway.com/ai/mcp-server",
              overview: "Inspect Railway services, deployment status and logs, and manage authorized projects.",
              example: "Show the last failed production deployment and identify its first error.",
              access: "Sign in to Railway. Deployments and resource usage are billed under your Railway plan."),
        .init("sanity", "Sanity", "Structured content, schemas and datasets", "doc.text",
              "https://mcp.sanity.io", "https://www.sanity.io/docs/ai/mcp-server",
              overview: "Search and edit structured content in Sanity projects, and inspect schemas and datasets.",
              example: "Find draft articles that are missing an image caption.",
              access: "Sign in to Sanity. Project and dataset roles determine which documents you can read or change."),
        .init("sentry", "Sentry", "Errors, issues and release monitoring", "exclamationmark.triangle",
              "https://mcp.sentry.dev/mcp", "https://mcp.sentry.dev/",
              overview: "Find Sentry issues, trace errors and connect regressions with releases.",
              example: "Which new errors appeared after the latest production release?",
              access: "Sign in to your Sentry cloud organization. Your account permissions control project access."),
        .init("spinach", "Spinach AI", "Meeting notes and follow-up actions", "waveform",
              "https://mcp.spinach.ai/mcp", "https://help.spinach.ai/en/articles/11030670-mcp-configuration",
              overview: "Search Spinach meetings for decisions, action-item owners and blockers.",
              example: "Who took the follow-ups from our last two engineering stand-ups?",
              access: "Authorize Spinach in your browser. Tools use the meetings and collections available to your account."),
        .init("square", "Square", "Orders, catalog and payments", "creditcard",
              "https://mcp.squareup.com/mcp", "https://developer.squareup.com/docs/mcp",
              overview: "Look up catalog items, orders and payments through Square’s seller account tools.",
              example: "Show the pending orders from the Downtown location.",
              access: "Authorize the scopes you need in your Square seller account. This hosted connection uses production data."),
        .init("stripe", "Stripe", "Payments, subscriptions and billing", "creditcard",
              "https://mcp.stripe.com", "https://docs.stripe.com/mcp",
              overview: "Look up Stripe customers, invoices, payments and subscriptions, and manage authorized billing records.",
              example: "Find outstanding invoices for this customer and summarize their status.",
              access: "Sign in to Stripe and confirm the account and mode. Granted permissions can allow changes to live billing records."),
        .init("supabase", "Supabase", "Postgres, storage and project management", "cylinder",
              "https://mcp.supabase.com/mcp", "https://supabase.com/docs/guides/getting-started/mcp",
              overview: "Inspect Supabase Postgres schemas and project resources and manage them where authorized.",
              example: "Show the tables and columns in my staging project’s public schema.",
              access: "Sign in to Supabase. Its configuration options include project scoping and read-only mode."),
        .init("svelte", "Svelte", "Svelte and SvelteKit docs and code checks", "chevron.left.forwardslash.chevron.right",
              "https://mcp.svelte.dev/mcp", "https://svelte.dev/docs/ai/remote-setup",
              overview: "Look up Svelte and SvelteKit documentation and check Svelte code for common issues.",
              example: "Find the Svelte 5 guidance on derived state and check this component against it.",
              access: "This public endpoint offers Svelte documentation and code checks."),
        .init("todoist", "Todoist", "Tasks, projects and comments", "checkmark.circle",
              "https://ai.todoist.net/mcp", "https://www.todoist.com/help/todoist/todoist-and-ai/connect-todoist-to-an-ai-assistant-xMSzFfHng",
              overview: "Find, organize and update the tasks and projects in your Todoist account.",
              example: "What tasks are due before Friday in my Launch project?",
              access: "Sign in to Todoist and review the access requested for task and project tools."),
        .init("todoist-automations", "Todoist Automations", "Workflows and connected apps", "arrow.triangle.branch",
              "https://ai.todoist.net/mcp/automations", "https://www.todoist.com/help/automations/get-started/connect-todoist-automations-to-chatgpt-claude-and-other-mcp-clients-0zotSjxm6",
              overview: "Inspect and manage Todoist Automations workflows that use your connected apps.",
              example: "List the automations that run each weekday and explain what they send.",
              access: "Sign in to Todoist Automations. Workflows can act in the apps authorized for their steps."),
        .init("todoist-comms", "Todoist Comms", "Team messaging channels and threads", "bubble.left.and.bubble.right",
              "https://ai.todoist.net/mcp/comms", "https://www.todoist.com/help/comms/todoist-comms-and-ai/connect-todoist-comms-to-an-ai-assistant-WHsmTQ5SM",
              overview: "Read discussions and work with channels and threads in Todoist Comms.",
              example: "Summarize unread threads in my Comms Inbox.",
              access: "Sign in to your Todoist account. Workspace and channel access determines what you can read or post."),
        .init("vercel", "Vercel", "Projects, deployments and build logs", "triangle",
              "https://mcp.vercel.com", "https://vercel.com/docs/agent-resources/vercel-mcp",
              overview: "Inspect Vercel projects, deployment status, build logs and documentation.",
              example: "Why did the most recent preview deployment of this project fail?",
              access: "Sign in to Vercel. You can access projects available to your account, and standard project usage limits apply."),
        .init("voiceflow", "Voiceflow", "Voice and chat agent projects", "waveform",
              "https://mcp.voiceflow.com/mcp", "https://www.voiceflow.com/docs/mcp/setup",
              overview: "Inspect and work on Voiceflow voice or chat agents, including projects, workflows and playbooks.",
              example: "List the playbooks in our support agent and explain when each is used.",
              access: "Sign in to Voiceflow. You can scope the connection to a project or choose read-only mode in its configuration."),
        .init("webflow", "Webflow", "Sites and CMS collections · US", "globe",
              "https://mcp.webflow.com/mcp", "https://developers.webflow.com/mcp/reference/getting-started",
              overview: "Find and manage pages and CMS collections on globally hosted Webflow sites.",
              example: "List our blog collections and flag draft items missing a summary.",
              access: "Sign in to Webflow and choose the sites to authorize. The global endpoint uses the access you grant."),
        .init("webflow-eu", "Webflow EU", "Sites and CMS collections · Europe", "globe",
              "https://mcp.eu.webflow.com/mcp", "https://developers.webflow.com/mcp/reference/getting-started",
              overview: "Find and manage EU-hosted Webflow sites, pages and CMS collections.",
              example: "Show the draft articles on our EU site that are missing a cover image.",
              access: "Sign in with your EU Webflow account and choose the sites to authorize.")
    ]
}

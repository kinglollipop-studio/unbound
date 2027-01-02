
struct OpenCodeBundledSkill: Identifiable {
    let title: String
    let summary: String

    var id: String { title }

    fileprivate init(_ title: String, _ summary: String) {
        self.title = title
        self.summary = summary
    }

    /// Inventory of the skills registered by the OpenCode entry point at each
    /// catalog pin. A changed pin needs a fresh inventory before showing a count.
    static func included(in item: OCPlugin) -> [Self] {
        let superpowers = "https://github.com/obra/superpowers/tree/522986dabe61efd8bee711a6ffe30df679cf6195"
        let chrisBanes = "https://github.com/chrisbanes/skills/tree/336d64c170d5edbe8e09f1dd1b063828c229c5d6"
        let tartiner = "https://github.com/tartinerlabs/skills/tree/727b66921bd6653304dcaf3d3e0d3b84cb6bdc52/plugins"
        let nax = "https://github.com/nathapp-io/nax-spec-kit-skills/tree/a61788fd2c693a15509b8076c298a848033889d3"
        let monkey = "https://github.com/kouko/monkey-skills/tree/02b7581440f89d0ea91d0b6d83ec45d5811918a2"
        let sjors = "https://github.com/sjors-agentic/opencode-plugins/tree/ddaef6c14de967a50555fcdddf3fb3188cde0336/plugins"
        let figma = "https://github.com/anomalyco/opencode/tree/bd15a6c20e7fc1af357e209f5627f184e644c40c/packages/plugins/figma"

        switch (item.id, item.version, item.source) {
        case ("unbound.artifacts", "0.3.11", "Bundled with Unbound"):
            return [
                .init("Make Artifacts", "Create a self-contained project deliverable with linked assets and an accessible layout."),
                .init("Draw in Replies", "Show a chart, drawing, picture or small interactive piece inside a reply."),
                .init("Animate Video", "Draw and animate a short video. Needs Chrome and ffmpeg on the server."),
            ]
        case ("unbound.proactive", "0.7.13", "Bundled with Unbound"):
            return [.init("Proactive Workflows", "Check for project changes and propose a task grounded in the project’s existing work.")]
        case ("unbound.nanolize", "0.1.0", "Bundled with Unbound"):
            return [
                .init("Nano Code to Video", "Create procedural video, motion, shaders or synchronized audio using a rendering stack suited to the project."),
                .init("Nano Coding", "Build a lightweight feature or simplify existing code while preserving its behavior."),
            ]
        case ("unbound.chrome", "0.1.0", "Bundled with Unbound"):
            return [.init("Chrome Bridge", "Use an allowed site or a shared Chrome tab on a connected Mac and hand control back when needed.")]
        case ("unbound.bloodshot", "0.1.0", "Bundled with Unbound"):
            return [.init("Bloodshot", "Make and review short films with Bloodshot’s built-in renderer and quality checks.")]
        case ("unbound.openfilm", "0.1.0", "Bundled with Unbound"):
            return [.init("OpenFilm", "Make, look at and render videos or motion graphics from web pages with OpenFilm.")]
        case ("unbound.bloodmotion", "0.1.0", "Bundled with Unbound"):
            return [.init("Bloodmotion", "Make, look at and render HTML pages as fast videos or motion graphics with Bloodmotion.")]
        // The Help package test checks that the catalog's sealed archive still contains exactly this skill.
        case ("unbound.help", _, "Bundled with Unbound") where OCPlugin.catalog.contains(item):
            return [.init("Unbound Help", "Answer setup and feature questions from the guides that match the app and web tutorial.")]
        case ("opencode.figma", "2.6.6", figma): return figmaSkills
        case ("superpowers", "7.1.0", superpowers): return superpowersSkills
        case ("chrisbanes-skills", "2026.12.20", chrisBanes): return chrisBanesSkills
        case ("tartinerlabs.design", "2.30.0", tartiner + "/design"): return designSkills
        case ("tartinerlabs.workflow", "2.30.0", tartiner + "/workflow"): return workflowSkills
        case ("tartinerlabs.quality", "2.30.0", tartiner + "/quality"): return qualitySkills
        case ("tartinerlabs.tooling", "2.30.0", tartiner + "/tooling"): return toolingSkills
        case ("tartinerlabs.business", "2.30.0", tartiner + "/business"): return businessSkills
        case ("nax-spec-kit", "0.4.17", nax): return naxSkills
        case ("monkey-skills-deconstruct-toolkit", "0.0.1", monkey + "/deconstruct-toolkit"): return deconstructSkills
        case ("monkey-skills-four-dx-coach", "0.0.1", monkey + "/four-dx-coach"): return fourDxSkills
        case ("monkey-skills-philosophers-toolkit", "0.0.1", monkey + "/philosophers-toolkit"): return philosophySkills
        case ("srobroek.debate", "0.5.0", sjors + "/debate"): return debateSkills
        case ("srobroek.eli5", "0.5.0", sjors + "/eli5"): return eli5Skills
        case ("srobroek.lang-go", "0.6.0", sjors + "/lang-go"): return goSkills
        case ("srobroek.lang-python", "0.6.0", sjors + "/lang-python"): return pythonSkills
        case ("srobroek.lang-rust", "0.6.0", sjors + "/lang-rust"): return rustSkills
        case ("srobroek.lang-typescript", "0.7.0", sjors + "/lang-typescript"): return typeScriptSkills
        default: return []
        }
    }

    // The pinned OpenCode package lists these in skills-source.json.
    private static let figmaSkills: [Self] = [
        .init("Figma Code Connect", "Map design components to implementations in the project."),
        .init("Figma Create New File", "Create a Figma file for a new design or diagram."),
        .init("Figma Design to Code", "Implement a frame using its layout, assets and existing components."),
        .init("Figma Generate Design", "Build an editable screen or view in Figma using its design system."),
        .init("Figma Generate Diagram", "Create a diagram for a system, process or user flow."),
        .init("Figma Generate Library", "Build a reusable library of design components, variables and styles."),
        .init("Figma Generative Plugins", "Build a Figma plugin for generating or transforming artwork and layouts."),
        .init("Figma Implement Motion", "Translate a design’s animations and easing into application code."),
        .init("Figma Shaders", "Apply and edit shader fills in Figma."),
        .init("Figma SwiftUI", "Implement a Figma design with native SwiftUI views."),
        .init("Figma Use", "Inspect and edit layers, variables, components and other design canvas objects."),
        .init("Figma Use FigJam", "Create and arrange objects on a FigJam board."),
        .init("Figma Use Motion", "Edit animation keyframes, easing and timing on a Figma node."),
        .init("Figma Use Slides", "Create or edit slides in a Figma presentation."),
    ]

    private static let superpowersSkills: [Self] = [
        .init("Brainstorming", "Explore requirements and agree on a design before implementation."),
        .init("Diagnosing Superpowers", "Review a session to explain stalled or repeated work and prepare a report."),
        .init("Dispatching parallel agents", "Assign independent work to multiple agents when the assignments can run separately."),
        .init("Executing plans", "Work through an approved plan in the current session and verify each part."),
        .init("Finishing a development branch", "Review the options for integrating verified work, including opening a pull request."),
        .init("Receiving code review", "Check review feedback against the code before applying changes."),
        .init("Requesting code review", "Ask a reviewer to compare the implementation with its requirements."),
        .init("Subagent-driven development", "Assign plan tasks to individual agents and review their work between tasks."),
        .init("Systematic debugging", "Trace a failure to its cause and test a focused fix."),
        .init("Test-driven development", "Start with a failing test, implement the behavior, then refactor with the test passing."),
        .init("Using Git worktrees", "Set up an isolated checkout for feature work and confirm its baseline."),
        .init("Using Superpowers", "Find and apply the relevant Superpowers skill as work begins."),
        .init("Verification before completion", "Run current checks and read the results before reporting an outcome."),
        .init("Writing plans", "Turn approved requirements into an implementation plan with file changes and checks."),
        .init("Writing skills", "Write and test skill instructions against realistic tasks."),
    ]

    private static let chrisBanesSkills: [Self] = [
        .init("Android benchmark comparison", "Compare measured results across Android devices and configurations."),
        .init("Changelog", "Reconcile release notes with the relevant commits, issues and pull requests."),
        .init("Compose animations", "Choose Compose animation APIs for visibility, changing values and coordinated transitions."),
        .init("Compose component design", "Design reusable composable APIs with clear parameters and modifier behavior."),
        .init("Compose focus navigation", "Handle keyboard, TV and accessibility focus in Compose interfaces."),
        .init("Compose performance", "Investigate recomposition, compiler stability and expensive state reads."),
        .init("Compose state and effects", "Review where Compose state lives and how effects and streams update it."),
        .init("Compose UI testing patterns", "Test Compose interactions, semantics, screenshots and focus."),
        .init("Delegation", "Plan and review work handed to other agents."),
        .init("Gradle run", "Run Gradle tasks and interpret build, lint and test failures."),
        .init("Grounded writing", "Review developer writing against the evidence behind its claims."),
        .init("Implement with subagents", "Carry out ticket or plan work with subagents and inspect their delivery."),
        .init("Kotlin API design", "Evaluate Kotlin types, function placement and multiplatform interfaces."),
        .init("Kotlin concurrency and Flow", "Review coroutine ownership, cancellation, Flow and concurrency boundaries."),
        .init("Kotlin control flow", "Simplify branches and use Kotlin exhaustiveness and smart casts."),
        .init("Lead task", "Coordinate implementation and review for one code task assigned by an orchestrator."),
        .init("Orchestrate", "Lead repository work from a configured board or a named issue."),
        .init("Release Kotlin library", "Check API snapshots and changelogs before publishing a Kotlin library."),
        .init("Sharpen", "Challenge the scope and goals of a task before making a plan."),
        .init("Shepherd", "Monitor pull requests and triage review feedback and CI failures."),
        .init("Simplify changes", "Find worthwhile simplifications in a proposed or existing change."),
        .init("To plan", "Prepare or update a plan with a clear next step and verification criteria."),
    ]

    private static let designSkills: [Self] = [
        .init("Accessibility", "Review UI accessibility, including contrast, keyboard use and assistive technology."),
        .init("Apple featuring", "Plan App Store featuring nominations and In-App Events."),
        .init("Link previews", "Fix the title, image and other metadata that appears when a page is shared."),
        .init("Logo design", "Develop and review marks, wordmarks and app icons for different sizes and platforms."),
        .init("Regional pricing", "Compare App Store pricing across territories and review the effect of a price change."),
        .init("UX psychology", "Review interfaces and flows for confusing choices and unnecessary effort."),
        .init("Video", "Plan and refine code-driven video with Remotion or HyperFrames."),
        .init("Visual design", "Choose or review typography, color, spacing and component styling."),
    ]

    private static let workflowSkills: [Self] = [
        .init("Clean branches", "Find and remove local branches whose changes have already landed."),
        .init("Commit", "Prepare a Git commit in the repository’s style and scan staged changes for secrets."),
        .init("Create branch", "Create a branch that follows the project’s naming and issue conventions."),
        .init("Create PR", "Prepare a pull request with a description and reviewer assignment."),
        .init("GitHub Actions", "Set up or audit workflows, action version pins and permissions."),
        .init("GitHub issues", "File or update issues using project templates and assignment conventions."),
        .init("Release", "Prepare version changes, release notes and publishing steps for software releases."),
        .init("Xcode Cloud", "Set up or review Xcode Cloud workflows and TestFlight testing notes."),
    ]

    private static let qualitySkills: [Self] = [
        .init("AI integration", "Maintain model calls, tool definitions and streaming behavior with a shared provider configuration."),
        .init("Internationalization", "Prepare strings, formatting and layout for different languages and regions."),
        .init("Naming and format", "Review file and export naming for consistency with repository conventions."),
        .init("Project structure", "Decide where code and files belong as a project or monorepo grows."),
        .init("Refactor", "Find dead code and simplify difficult control flow or structure."),
        .init("SDK configuration", "Check how an SDK reads credentials before keeping or removing duplicate configuration checks."),
    ]

    private static let toolingSkills: [Self] = [
        .init("Setup", "Choose and configure formatting, linting and Git hooks for a project’s language."),
        .init("Testing", "Find the project’s test runner, then write or run checks and diagnose failures."),
        .init("Update project", "Bring README files and agent instructions up to date with the code."),
    ]

    private static let businessSkills: [Self] = [
        .init("Business report", "Prepare a recurring report from product, financial or operational data."),
        .init("Fact check", "Verify numbers, claims and citations in a draft before it goes out."),
        .init("Idea validation", "Evaluate demand and decide what to test before pursuing a product idea."),
        .init("Monetization", "Compare ways a product could earn revenue."),
        .init("Pricing", "Evaluate what to charge and how to package the offer once a revenue model is chosen."),
        .init("Proposal", "Draft or review a proposal, estimate or statement of work."),
    ]

    private static let naxSkills: [Self] = [
        .init("Spec review", "Check a specification against the codebase, or compare a generated requirements document with the spec."),
        .init("Spec writing", "Turn an agreed design into a specification with implementation stories and acceptance criteria."),
    ]

    private static let deconstructSkills: [Self] = [
        .init("Argument analysis", "Map the claims, evidence and missing rebuttals in a long-form argument."),
        .init("Artifact analysis", "Examine an interface, deck or document through its audience, structure and design choices."),
        .init("Surface assumptions", "Identify hidden assumptions and describe how each could be tested."),
        .init("Using Deconstruct Toolkit", "Choose an approach based on the material and what the reader wants to understand."),
    ]

    private static let fourDxSkills: [Self] = [
        .init("Execution audit", "Review a goal, its measures, scoreboard and meeting cadence together."),
        .init("Translate a goal across teams", "Connect the organization’s priority to goals each team can influence."),
        .init("Formulate a goal", "Set a measurable finish, a deadline and a clear owner."),
        .init("Choose lead measures", "Pick weekly actions that predict progress and are within the team’s control."),
        .init("Design a scoreboard", "Show the outcome and the actions that drive it on a scoreboard the team can read quickly."),
        .init("Run a weekly goal meeting", "Review commitments and choose the next actions for the week."),
        .init("Assess fit", "Decide whether this approach fits the goal and the team’s operating context."),
        .init("Onboard team leaders", "Prepare the people who will lead their teams through the rollout."),
        .init("Assess competing work", "Review time spent on ongoing responsibilities before committing capacity to a goal."),
        .init("Evaluate an execution cycle", "Score the team’s practices and identify the next improvement."),
        .init("Restore momentum", "Find the failing part of a stalled goal and choose where to restart."),
        .init("Using Four Disciplines of Execution", "Choose an exercise for an individual contributor, team member or lead."),
    ]

    private static let philosophySkills: [Self] = [
        .init("First principles", "Break a problem into its fundamentals and rebuild an approach from them."),
        .init("Aristotle’s four causes", "Examine what something is made of, its form, how it came to be and its purpose."),
        .init("Methodical doubt", "Test what you take for granted and identify what the evidence supports."),
        .init("Hansei", "Reflect on a setback and identify what you would do differently."),
        .init("Hegelian dialectics", "Explore a position and its opposing view to develop a new synthesis."),
        .init("Ikigai", "Explore the purpose of a career, product or project across four dimensions."),
        .init("Kaizen", "Identify small, repeatable improvements to a process."),
        .init("Falsifiability", "Turn a vague claim into a hypothesis and identify what would disprove it."),
        .init("Shu-ha-ri", "Adapt guidance to the learner’s stage of practice and mastery."),
        .init("Socratic method", "Use focused questions to examine assumptions and sharpen reasoning."),
        .init("Using Philosophers Toolkit", "Choose a reasoning approach for a problem, decision or reflection."),
        .init("Wabi-sabi", "Consider what can be simplified and where imperfection belongs in a design."),
    ]

    private static let debateSkills: [Self] = [
        .init("Debate", "Develop the strongest case on each side of a proposal before committing."),
        .init("Review a plan through questions", "Ask the decision maker about unresolved trade-offs in focused rounds."),
        .init("Draft a questionnaire", "Turn open decisions into questions for the people who can answer them."),
    ]

    private static let eli5Skills: [Self] = [
        .init("Explain at five levels", "Build from an accessible analogy to the technical details and current limits."),
    ]

    private static let goSkills: [Self] = [
        .init("Go library selection", "Compare libraries for common service, data, CLI and test requirements."),
        .init("Go packaging", "Organize modules, internal packages and workspaces."),
        .init("Go profiling", "Measure performance with benchmarks, pprof and execution traces."),
        .init("Go quality checks", "Run the project’s build, format, lint and race checks."),
        .init("Go testing", "Write table tests, HTTP tests and fuzz tests."),
        .init("Go development guide", "Choose the relevant Go workflow for a development task."),
    ]

    private static let pythonSkills: [Self] = [
        .init("Python library selection", "Compare packages for services, data, telemetry and testing."),
        .init("Python packaging", "Design package boundaries, workspaces and dependency groups."),
        .init("Python persistence", "Work with SQLAlchemy sessions, Alembic migrations and test databases."),
        .init("Python profiling", "Profile CPU and memory use and compare benchmarks."),
        .init("Python quality checks", "Run the project’s dependency, lint, type and test checks."),
        .init("Python testing", "Write pytest fixtures, parametrized tests and property tests."),
        .init("Python types", "Use static types, protocols, typed dictionaries and Pydantic models."),
        .init("Python development guide", "Choose the relevant Python workflow for a development task."),
    ]

    private static let rustSkills: [Self] = [
        .init("Rust CI", "Build GitHub Actions workflows with compiler tools and caching."),
        .init("Rust library selection", "Compare crates for services, data, CLI, telemetry and testing."),
        .init("Rust packaging", "Design crate boundaries, workspace lint rules and dependency features."),
        .init("Rust persistence", "Manage SQLx migrations, offline query metadata and database tests."),
        .init("Rust profiling", "Measure CPU time, allocations and benchmark changes."),
        .init("Rust quality checks", "Run the project’s formatting, linting and test checks."),
        .init("Tauri desktop apps", "Build, sign and test desktop apps and prepare their updates."),
        .init("Rust testing", "Choose between unit, integration, property and snapshot tests."),
        .init("Rust development guide", "Choose the relevant Rust workflow for a development task."),
    ]

    private static let typeScriptSkills: [Self] = [
        .init("TypeScript library selection", "Compare packages for services, tooling, data and testing."),
        .init("TypeScript packaging", "Design monorepo package boundaries, project references and exports."),
        .init("TypeScript profiling", "Use Node or Bun CPU profiles, heap snapshots and benchmarks."),
        .init("TypeScript quality checks", "Run the project’s type, format, lint and test checks."),
        .init("TypeScript testing", "Use Vitest or Bun with mocks, snapshots and property tests."),
        .init("TypeScript types", "Use strict compiler options, exhaustive unions and validation at boundaries."),
        .init("TypeScript development guide", "Choose the relevant TypeScript workflow for a development task."),
    ]
}

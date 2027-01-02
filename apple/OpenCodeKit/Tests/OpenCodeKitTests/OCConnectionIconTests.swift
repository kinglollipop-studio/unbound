import Foundation
import Testing
@testable import OpenCodeKit

struct OCConnectionIconTests {
    @Test func connectionMarksUseOpenIconsOrTheDocumentedMonogram() {
        let iconMarks: Set<String> = [
            "airtable", "anthropic", "antigravity", "astro", "atlassian", "aws", "buildkite", "claude",
            "clickup", "cloudflare", "cloudinary", "coda", "contentful", "datadog", "drawio", "elevenlabs",
            "exa", "expo", "figma", "firecrawl", "framer", "github", "gitlab", "gmail",
            "google", "google-calendar", "google-colab", "google-drive", "google-tasks", "grok", "huggingface", "intercom",
            "langchain", "linear", "livekit", "lucid", "microsoft", "mintlify", "miro", "mixpanel",
            "neon", "notion", "openai", "opencode", "penpot", "posthog", "prisma", "railway",
            "sanity", "sentry", "square", "stripe", "supabase", "svelte", "tavily", "todoist",
            "vercel", "webflow", "x"
        ]
        for mark in iconMarks {
            #expect(ConnectionLogo.asset(for: mark) == "connection-" + mark)
        }
        let monogramMarks: Set<String> = [
            "amplitude", "attio", "better-design", "composio", "context7", "fellow", "fireflies", "google-contacts",
            "granola", "graphban", "honeycomb", "launchdarkly", "monday", "otter", "recap", "slack", "spinach",
            "voiceflow"
        ]
        for mark in monogramMarks {
            #expect(ConnectionLogo.asset(for: mark) == nil)
        }
        #expect(ConnectionLogo.asset(for: "mixpanel-eu") == "connection-mixpanel")
        #expect(ConnectionLogo.asset(for: "x-api") == "connection-x")
        #expect(ConnectionLogo.asset(for: "googlecontacts") == nil)
        #expect(ConnectionLogo.asset(for: "native:linear") == nil)
        #expect(ConnectionLogo.asset(for: "custom") == nil)
    }

    @Test func providerMarksMatchBundledOpenIcons() {
        let expected: Set<String> = [
            "aihubmix", "aimlapi", "alibaba", "alibaba-cn", "alibaba-coding-plan", "alibaba-coding-plan-cn", "amd", "arcee",
            "baseten", "cerebras", "chutes", "cohere", "commandcode", "crusoe", "databricks", "deepinfra",
            "deepseek", "digitalocean", "dothoosh", "empiriolabs", "fireworks-ai", "friendli", "github-copilot", "gmicloud",
            "google-vertex", "greenpt", "groq", "hetzner", "inception", "inceptron", "inference", "infomaniak",
            "io-net", "kilo", "kong", "llmgateway", "lmstudio", "longcat", "meta", "minimax",
            "minimax-cn", "mistral", "modal", "modelscope", "moonshotai", "moonshotai-cn", "morph", "nebius",
            "nvidia", "ollama", "ollama-cloud", "openrouter", "ovhcloud", "perplexity", "perplexity-agent", "phala",
            "poe", "qiniu-ai", "reflection", "sakana", "sambanova", "scaleway", "sensenova", "siliconflow",
            "siliconflow-cn", "stepfun", "submodel", "tencent-coding-plan", "togetherai", "upstage", "venice", "vllm",
            "volcengine", "vultr", "xiaomi", "zai", "zai-coding-plan", "zenmux", "zhipuai"
        ]
        #expect(OCProviderGuide.providerMarks == expected)
        #expect(!OCProviderGuide.providerMarks.contains("openai"))
        #expect(!OCProviderGuide.providerMarks.contains("anthropic"))
        #expect(OCProviderGuide.logo(for: "openai") == "openai")
        #expect(OCProviderGuide.logo(for: "anthropic") == "anthropic")
        #expect(OCProviderGuide.logo(for: "xai") == "grok")
        #expect(OCProviderGuide.logo(for: "amazon-bedrock") == "aws")
        #expect(OCProviderGuide.logo(for: "azure") == "microsoft")
        #expect(OCProviderGuide.logo(for: "google-vertex") == nil)
        #expect(OCProviderGuide.logo(for: "elevenlabs") == nil)
        #expect(OCProviderGuide.providerMarks.contains("deepseek"))
        #expect(OCProviderGuide.providerMarks.contains("google-vertex"))
    }

    @Test func monogramFallbackPrefersTitleThenService() {
        #expect(ConnectionLogo.monogram(title: "Figma", service: "figma") == "F")
        #expect(ConnectionLogo.monogram(title: "…", service: "google-drive") == "G")
        #expect(ConnectionLogo.monogram(title: " 7 Things", service: nil) == "7")
        #expect(ConnectionLogo.monogram(title: "  ", service: nil) == "+")
    }
}

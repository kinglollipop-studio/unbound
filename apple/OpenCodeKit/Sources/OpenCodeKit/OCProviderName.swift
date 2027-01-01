import SwiftUI

/// The name people know a model provider by. OpenCode lets an owner give a
/// provider any ID, so an unknown ID stays exactly as it was written.
enum OCProviderName {
    private static let names = [
        "amazon-bedrock": "Amazon Bedrock", "anthropic": "Anthropic", "azure": "Azure", "cerebras": "Cerebras",
        "claude-agent": "Claude Agent", "deepseek": "DeepSeek", "fireworks-ai": "Fireworks AI",
        "github-copilot": "GitHub Copilot", "google": "Google", "google-ai-plan": "Google AI Plan", "google-vertex": "Google Vertex AI", "groq": "Groq",
        "huggingface": "Hugging Face", "llama.cpp": "llama.cpp", "lmstudio": "LM Studio", "lm-studio": "LM Studio",
        "mistral": "Mistral", "mlx": "MLX", "moonshotai": "Moonshot AI", "nvidia": "NVIDIA", "ollama": "Ollama",
        "omlx": "oMLX", "openai": "OpenAI", "opencode": "OpenCode", "opencode-go": "OpenCode Go",
        "openrouter": "OpenRouter", "rapid-mlx": "Rapid-MLX", "togetherai": "Together AI", "vercel": "Vercel",
        "vllm": "vLLM", "xai": "xAI", "zai": "Z.ai"
    ]
    private static let local: Set<String> = [
        "llama.cpp", "lmstudio", "lm-studio", "mlx", "ollama", "omlx", "rapid-mlx", "vllm"
    ]

    /// Prefer the name OpenCode reports unless it only repeats the ID.
    static func title(_ id: String, reported: String? = nil) -> String {
        let known = names[id.lowercased()]
        if let reported, !reported.isEmpty, reported.lowercased() != id.lowercased(),
           reported.lowercased() != known?.replacingOccurrences(of: " ", with: "").lowercased() { return reported }
        return names[id.lowercased()] ?? reported ?? id
    }

    /// These servers normally run on a computer the owner controls.
    static func isLocal(_ id: String) -> Bool { local.contains(id.lowercased()) }

    static func symbol(_ id: String) -> String { isLocal(id) ? "desktopcomputer" : "cloud" }
}

extension OCModelReference {
    /// A readable name when OpenCode's catalog has not been read.
    var title: String { modelID + " · " + OCProviderName.title(providerID) }
}

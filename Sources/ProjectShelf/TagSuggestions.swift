import Foundation

/// Finder gets the script's single category. The app also offers the repository's topics.
enum TagSuggestions {
  // Precompile the ordered sync.sh categories once. RAG uses term boundaries so that
  // storage and coverage utilities do not get classified as retrieval projects.
  private static let rules: [(String, Regex<Substring>)] = [
    (
      "LLM/RAG",
      #/llm|\b(?:rag|graphrag|lightrag|fastrag|nanorag|ragas|ragflow)\b|langchain|openai|gpt|claude|ollama|embedding|vector.stor|chatbot|llama|anthropic|gemini|mistral|hugging.?face|langgraph|crewai|autogen|agentic|retrieval.augment/#
    ),
    (
      "AI/ML/DS",
      #/machine.?learning|deep.?learning|neural.?net|pytorch|tensorflow|keras|scikit|sklearn|pandas|numpy|data.?science|data.?analysis|dataset|nlp|computer.?vision|jupyter|notebook|analytics|statistic|prediction|classification|regression|clustering|reinforcement/#
    ),
    (
      "Browser Extensions",
      #/browser.?ext|chrome.?ext|firefox.?ext|userscript|webextension|manifest.?v[23]|content.?script|browser.?plugin|greasemonkey|tampermonkey/#
    ),
    (
      "DevX",
      #/devx|developer.?experience|dx.tool|scaffolding|boilerplate|generator|yeoman|plop|hygen|cookiecutter|starter.?kit|project.?template|code.?gen|eslint|prettier|linter|lint|husky|commitlint|changeset|turborepo|monorepo|build.?tool|webpack.?plugin|vite.?plugin|babel.?plugin|rollup.?plugin|dotfiles|nvm|mise|asdf|version.?manager/#
    ),
    (
      "Command Line",
      #/\b(?:cli|terminal|shell|bash|zsh|fish)\b|command.?line|dotfiles|homebrew|brew.?formula|alias|prompt|zoxide|fzf|iterm|kitty|wezterm|tmux|vim.?plugin|neovim|oh.?my.?zsh|starship/#
    ),
    (
      "Semantic Web/Knowledge Management",
      #/ontology|rdf|sparql|semantic.?web|knowledge.?graph|linked.?data|\b(?:owl|ttl)\b|turtle|json.?ld|wikidata|triplestore|dbpedia|skos|foaf|vocab|schema.?org|knowledge.?base|knowledge.?manag|second.?brain|zettelkasten|obsidian.?plugin|roam|logseq/#
    ),
    (
      "Node.js Modules",
      #/\bnpm.?package\b|\bnpm.?module\b|node.?module|node.?lib|node.?util|\bpublish.?npm\b|\bmiddleware\b|express.?middleware|koa.?middleware|\bplugin\b/#
    ),
  ]

  static func tags(for remote: RemoteProject) -> [String] {
    let name = remote.slug.components(separatedBy: "/").last ?? remote.slug
    let language = remote.language?.lowercased() ?? ""
    let text = ([name, language, remote.description] + remote.topics)
      .joined(separator: " ").lowercased().replacingOccurrences(of: "_", with: "-")
    let category = rules.first { text.contains($0.1) }?.0 ?? fallback(for: text, language: language)
    return ProjectMetadata(tags: [category] + remote.topics, description: "").tags
  }

  static func finderDetails(for remote: RemoteProject) -> ProjectMetadata {
    let name = remote.slug.split(separator: "/").last.map(String.init) ?? remote.slug
    let language = remote.language?.lowercased() ?? ""
    let description = remote.description.replacingOccurrences(
      of: #"[\t\r\n]"#, with: " ", options: .regularExpression)
    let text = [name, language, remote.topics.joined(separator: ","), description]
      .joined(separator: " ").lowercased()
    // Match the script's literal RAG substring and JS/TS suffix test, including legacy cases.
    let category: String
    if text.contains("rag") {
      category = "LLM/RAG"
    } else if let rule = rules.first(where: { text.contains($0.1) }) {
      category = rule.0
    } else if ["javascript", "typescript"].contains(language), text.contains(#/spa\b/#) {
      category = "Web Applications"
    } else {
      category = fallback(for: text, language: language)
    }
    var details = ProjectMetadata(tags: [category], description: description)
    // Keep GitHub's spacing for Finder, except for entirely blank descriptions.
    if !details.description.isEmpty { details.description = description }
    return details
  }

  private static func fallback(for text: String, language: String) -> String {
    let web = text.contains(
      #/react|vue|angular|next.?js|gatsby|svelte|nuxt|remix|astro|frontend|web.?app|\bspa\b|dashboard|portal|landing.?page|website/#
    )
    if language == "javascript" || language == "typescript" {
      return web || text.contains("site") || text.contains("landing")
        ? "Web Applications" : "Node.js Modules"
    }
    if web
      || text.contains(
        #/\b(?:html|css)\b|tailwind|bootstrap|ruby.?on.?rails|django|flask|fastapi|laravel|rails/#)
    {
      return "Web Applications"
    }
    switch language {
    case "python": return "AI/ML/DS"
    case "shell", "bash", "zsh": return "Command Line"
    case "ruby": return "Web Applications"
    default: return "DevX"
    }
  }
}

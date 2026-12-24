# Release policy — llm-monitor

The app version lives in one Swift source constant (see CLAUDE.md "Version
Management"). The packaging script reads it back from the executable it just
built and writes that value into both bundle version fields, so the `bump:`
command below edits the constant and nothing else.

## version-source

- read: `sed -n 's/.*static let current = "\([0-9.]*\)".*/\1/p' menubar-app/LLMMonitor/Sources/UsageStore.swift`
- bump: `sed -i '' "s/static let current = \"[0-9.]*\"/static let current = \"$1\"/" menubar-app/LLMMonitor/Sources/UsageStore.swift`

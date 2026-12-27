# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

AgentiSH (code name and Xcode project: agentios) is an iOS 27 app (iPhone and iPad) that runs a small AI agent on the device. Commands run in Alpine Linux emulated by iSH (`Vendor/ish`, git submodule) linked into the app; the model is an on-device MLX model or a server model (OpenAI-compatible, Anthropic). It started as a copy of GUeeeChat (`~/Projects/gueee`) with ideas from harness (`~/Projects/harness`). Never edit those two projects or upstream files in `Vendor/ish`. The whole app is GPLv3 because of iSH.

## Commands

```sh
# Packages
cd Packages/AgentKit && swift test                        # engine, tools, MCP, transcript (macOS)
swift test --filter AgentToolsTests                       # one target; --filter "<suite or test>" for one test (Swift Testing)
cd Packages/AgentLocal && xcodebuild test -scheme AgentLocal -destination 'platform=macOS' -skipPackagePluginValidation
TEST_RUNNER_AGENT_LOCAL_INTEGRATION=1 xcodebuild test ...  # + real Qwen3.5 0.8B (downloads ~0.6 GB)

# Release (repo root)
Tools/testflight.sh --no-upload                           # Release archive + App Store export → build/testflight/*.ipa
Tools/testflight.sh                                       # same, and upload to App Store Connect (only when the user asks)
swift Tools/make-icon.swift                               # redraw the app icon (light + dark) into the asset catalog

# App (repo root)
xcodegen generate                                         # after adding/moving files or editing project.yml
xcodebuild -scheme agentios -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -skipPackagePluginValidation build
xcodebuild ... test -only-testing:ISHKitTests             # real iSH in the simulator, hosted in the app
xcodebuild ... test -only-testing:agentiosUITests/SmokeTests/testAgentRunsACommandInLinux
```

- `swift test` can't run MLX code (no Metal shaders without Xcode): AgentLocal tests use xcodebuild.
- `-skipPackagePluginValidation` is needed on the command line for SwiftTerm's build plugin.
- UI tests need `python3 Tools/MockServer/mock_server.py --port 8080 --vision --tps 200` running and a fresh install (`xcrun simctl uninstall booted <bundle ID>`: `local.agentish.app`, or the one in `Config/Local.xcconfig`). The first launch opens New Project.
- Building iSH needs `brew install meson ninja llvm lld`. `ISHKit/Build/build-ish.sh` runs meson/ninja into `$(CONFIGURATION_TEMP_DIR)/ish-meson`; `Tools/fetch-rootfs.sh` downloads iSH's Alpine rootfs to `ISHKit/Resources/rootfs.tar.gz` (git-ignored).
- Language modes: App target Swift 5 with targeted concurrency (UI is `@MainActor` explicitly); packages Swift 6.

## Architecture

**Modules.** `AgentKit` (SwiftPM): `AgentCore` (chat engine, providers, models, GRDB database), `AgentTools` (the agent's tools, prompt, `CommandRunner` protocol), `AgentMCP`, `AgentMarkdown`, `AgentTranscript`, `AgentTesting` (`FakeProvider`, `HostCommandRunner` for macOS tests). `AgentLocal`: MLX provider and runtime. `ISHKit` (Xcode framework): C bridge `ISHKit/Bridge/ISHBridge.{h,c}` over iSH's kernel plus Swift `ISHKernel`, `ISHRuntime`, `ISHPtySession`. ISHKit must not depend on AgentKit: a package product linked by both the app and a framework becomes a dynamic framework that fails to link. The app adapts it (`App/Linux/ISHCommandRunner.swift`).

**Agent loop.** `AgentCore/Chat/ChatEngine.swift` streams a reply, asks `AgenticDelegate.requestPermission` for each tool call, runs it through `ToolRouter`, appends results and loops (turn limit → `requestContinue`). `fitContext` keeps requests under 75% of `GenerationOptions.contextBudgetTokens`: first old tool results are sent as `PromptAssembler.shortenedToolResult` (cut point `Conversation.toolResultsShortenedBefore`, only moves forward), then a summary turn stores a `Message(compaction: true)`; `PromptAssembler.requestPath` starts at the newest summary. A tool call named `ToolCall.invalidCallName` (from MLX's rejected calls) is answered with an error so the model retries.

**Projects.** A `Workspace` is a project: `name`, `folder` (slug), `permissionMode`, model (`connectionID`/`modelID`, changeable). `App/Models/WorkspaceModel.swift` builds `AgentToolSource` with `GuestPaths` for the folder, decides permissions (`allowsWithoutAsking`: read-only tools always), builds the system prompt (`AgentPrompts.system` + `AGENT.md` + the user's system prompt) and `generationOptions()`. Changing the model drops the `WorkspaceModel` so it's rebuilt.

**Tools and paths.** `GuestPaths`: `/projects/<slug>` in iSH = `Documents/Projects/<slug>` on the device. File tools read/write host files directly inside `/projects`; any other path goes through `CommandRunner` (`cat`, `cat >`). Never write into the rootfs `data/` folder from the host: fakefs keeps metadata in `meta.db`. `run_command` refuses apt/yum/brew/systemctl/docker with advice, strips `sudo`, and adds an `install_package` hint on exit 127. Output is capped per result (`AgentToolLimits`: 6 KB on device, 30 KB for servers).

**iSH.** The kernel is a process-wide singleton, booted once (`ISHKernel.boot`, idempotent) and never restarted; "Reset Linux Environment" deletes the rootfs at the next launch. Boot follows iSH's `AppDelegate -boot`: fakefs root, procfs, devpts, realfs mount of `Documents/Projects` at `/projects`, our `/etc/inittab` (no gettys or OpenRC), `/sbin/init` as pid 1. `ish_spawn` makes a child of init (its own session and process group) with host pipes as fds 0–2; exits come through iSH's `exit_hook` (wait status: code in bits 8–15, signal in low 7). Spawns go through `ISHKernel.queue` one at a time (iSH's `current` is thread-local). `start_task` unblocks SIGUSR1 while creating task threads: iSH interrupts blocking host calls with SIGUSR1, and GCD/Swift concurrency threads block it, so without this killed processes keep running. Timeouts kill the process group (`ish_kill_group`) and then the stragglers. Pty sessions keep a tty reference until `ish_pty_close`; the driver's write callback runs with `tty->lock` held.

**On-device KV reuse.** `AgentLocal/MLXSessionCache` keeps one `ChatSession`. A request that is the previous request + the model's reply + new tool/user messages continues it via `streamDetails(to:)` (only new tokens are prefilled); anything else starts a new session. Qwen3.5 is hybrid (linear attention can't be trimmed), so reuse works for tool-result steps; a new user message re-renders earlier assistant turns and rebuilds. Unloading a model invalidates the session. Never turn thinking off for on-device models to help caching: small models need it to plan their steps.

**UI.** Projects → Tasks → Task (`App/Projects/ProjectsListView.swift`, `ChatListView`, `ChatView`); New Project / Change Model sheets share `ModelChooserSections`. The terminal (`App/Terminal/`) is one `TerminalSession` per project kept in `AppModel`; SwiftTerm uses a steady cursor (a blinking one keeps an animation running, which also stalls XCTest's idle wait).

**Persistence.** `AppDatabase` (GRDB) stores JSON blobs per row, so new optional fields need no migration; schema changes get a new named migration, never an edit to an existing one.

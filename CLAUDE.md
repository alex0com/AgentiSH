# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Local Agent Shell (Home Screen name LocalAgent; repository, Xcode project and scheme: LocalAgentShell) is an iOS 27 app (iPhone and iPad) that runs a small AI agent on the device. Each project's commands run in a 64-bit ARM Linux distribution of its own (Debian by default), in a container run by SwiptermKit (SwiftPM, prebuilt frameworks); the model is an on-device MLX model or a server model (OpenAI-compatible, Anthropic). It started as a copy of GUeeeChat (`~/Projects/gueee`) with ideas from harness (`~/Projects/harness`); parts of `Packages/AgentLinux` are adapted from Swipterm (a reference clone may be in `Swipterm/`, git-ignored). Never edit those projects. The whole app is GPLv3 because of SwiptermKit, whose license also forbids using the name "Swipterm" in the app (credit only in NOTICE.md and About).

## Commands

```sh
# Packages
cd Packages/AgentKit && swift test                        # engine, tools, MCP, transcript (macOS)
swift test --filter AgentToolsTests                       # one target; --filter "<suite or test>" for one test (Swift Testing)
cd Packages/AgentLinux && swift test                      # containers: exit marker, console, OS release (macOS)
AGENT_LINUX_INTEGRATION=1 swift test --filter ContainerIntegrationTests   # + real Alpine (AGENT_LINUX_DISTRIBUTION=debian)
cd Packages/AgentLocal && xcodebuild test -scheme AgentLocal -destination 'platform=macOS' -skipPackagePluginValidation
TEST_RUNNER_AGENT_LOCAL_INTEGRATION=1 xcodebuild test ...  # + real Qwen3.5 0.8B (downloads ~0.6 GB)

# Release (repo root)
Tools/testflight.sh --no-upload                           # Release archive + App Store export → build/testflight/*.ipa
Tools/testflight.sh                                       # same, and upload to App Store Connect (only when the user asks)
swift Tools/make-icon.swift                               # redraw the app icon (light + dark) into the asset catalog

# App (repo root)
xcodegen generate                                         # after adding/moving files or editing project.yml
xcodebuild -scheme LocalAgentShell -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -skipPackagePluginValidation build
xcodebuild ... test -only-testing:LinuxTests              # real containers in the simulator, hosted in the app
xcodebuild ... test -only-testing:LocalAgentShellUITests/SmokeTests/testAgentRunsACommandInLinux
```

- `swift test` can't run MLX code (no Metal shaders without Xcode): AgentLocal tests use xcodebuild.
- `-skipPackagePluginValidation` is needed on the command line for SwiftTerm's build plugin.
- UI tests need `python3 Tools/MockServer/mock_server.py --port 8080 --vision --tps 200` running and a fresh install (`xcrun simctl uninstall booted <bundle ID>`: `local.localagent.app`, or the one in `Config/Local.xcconfig`). The first launch opens New Project.
- App tests set containers up from the network unless `TEST_RUNNER_LOCALAGENT_LINUX_ARCHIVE` points at a rootfs archive: `Tools/fetch-test-rootfs.sh` downloads Alpine (3.6 MB, with OpenRC) to `build/test-rootfs/` and prints its path. The UI tests forward it to the app.
- Language modes: App target Swift 5 with targeted concurrency (UI is `@MainActor` explicitly); packages Swift 6.

## Architecture

**Modules.** `AgentKit` (SwiftPM): `AgentCore` (chat engine, providers, models, GRDB database), `AgentTools` (the agent's tools, prompt, `LinuxSystem`/`PackageManager`, `CommandRunner` protocol), `AgentMCP`, `AgentMarkdown`, `AgentTranscript`, `AgentTesting` (`FakeProvider`, `HostCommandRunner` for macOS tests). `AgentLocal`: MLX provider and runtime. `AgentLinux` (SwiftPM, depends on AgentKit and SwiptermKit's `SwiptermRuntime`, pinned exactly): containers, catalog, provisioning, `ContainerCommandRunner`, `ContainerTerminal`. Only the app links AgentLinux.

**Agent loop.** `AgentCore/Chat/ChatEngine.swift` streams a reply, asks `AgenticDelegate.requestPermission` for each tool call, runs it through `ToolRouter`, appends results and loops (turn limit → `requestContinue`). `fitContext` keeps requests under 75% of `GenerationOptions.contextBudgetTokens`: first old tool results are sent as `PromptAssembler.shortenedToolResult` (cut point `Conversation.toolResultsShortenedBefore`, only moves forward), then a summary turn stores a `Message(compaction: true)`; `PromptAssembler.requestPath` starts at the newest summary. A tool call named `ToolCall.invalidCallName` (from MLX's rejected calls) is answered with an error so the model retries.

**Projects.** A `Workspace` is a project: `name`, `folder` (slug), `permissionMode`, model (`connectionID`/`modelID`, changeable), `linux: LinuxEnvironment?` (distribution, release key, kernel; `nil` for old projects = `AppSettings.defaultLinux`). `App/Models/WorkspaceModel.swift` builds `AgentToolSource` with `GuestPaths` for the folder, the container's runner and `LinuxSystem`, decides permissions (`allowsWithoutAsking`: read-only tools always), builds the system prompt (`AgentPrompts.system` + `AGENT.md` + the user's system prompt) and `generationOptions()`. Changing the model drops the `WorkspaceModel` so it's rebuilt.

**Tools and paths.** `GuestPaths`: `/projects/<slug>` in the project's Linux = `Documents/Projects/<slug>` on the device (virtiofs mount of that one folder). File tools read/write host files directly inside `/projects`; any other path goes through `CommandRunner` (`cat`, `cat >`): the rest of the root is an ext4 image. `install_package`, the "not installed" hints and the prompt follow `LinuxSystem.packageManager` (from `/etc/os-release`; names map through Debian's in `PackageNames`). `run_command` refuses other systems' package managers with advice, strips `sudo`, and adds an `install_package` hint on exit 127. Output is capped per result (`AgentToolLimits`: 6 KB on device, 30 KB for servers).

**Linux containers.** `LinuxContainers` (in `AppModel.linux`) owns one `LinuxContainer` per project (`Application Support/LocalAgentShell/containers/<project ID>/`: `root/` = SwiptermKit root image `root.ext4`, `container.json` = `Installation`, `downloads/` until setup ends). One machine: `claimMachine` lets one container set up or run; it stops an idle owner (no running agent command, not setting up) or throws `BusyError`. States: notInstalled → installing → stopped ⇄ booting → running, or failed (with Retry and an alternative kernel). `runningRuntime()` sets up and boots on demand, trying each once per call. Setup (`ContainerBuilder`): catalog release (`DistributionCatalog`: linuxcontainers.org simplestreams, OCI registries, per-distro sources) → download → `LinuxRootImageBuilder` → template/root preparation → the distribution's kernel packages for the Distribution kernel (`KernelBootstrap`) → `finish()` → a `.managed` runtime with the built-in kernel runs `SetupScript` on a terminal (stages recorded in the guest, so a retry continues). Boot: `.system` init, the chosen kernel (`.native(.swipterm)` = Built-in, `.installed`/`.release`), mounts the project folder and registers `localagent-fetch` (host downloads) in the `prepare` closure, then `waitReady`. Commands (`ContainerCommandRunner`): `login(user: "root", pipes…)` runs `<root shell> -c <wrapper>`; the wrapper prints `\x1e<token>:<status>\x1e` on stderr and the runner returns at the marker plus a short drain, because `LinuxProcess.termination` waits until the output pipes close (a background job keeps them open). The runner must close its own `PipeWriter`s; SwiptermKit doesn't. `send(.kill)` signals the command's process group. Never join a task group on `termination` (it ignores cancellation); use `Race`. Lifecycle: `BackgroundLocation` (adapted from Swipterm's host location "caffeinate"; Settings → Keep Running in the Background, on by default) runs coarse background location updates while the machine owner sets up, boots or runs, so iOS keeps the app and Linux running in the background; otherwise Linux is suspended when the app is in the background and no reply runs (`BackgroundActivity.onIdleInBackground`). UI tests turn it off with `LOCALAGENT_NO_BACKGROUND_LOCATION`. Resumed when active, `reclaimMemory()` on memory warnings. Removing a project deletes its container. Ports (`PortForwarding`, adapted from Swipterm's `NetworkMonitor`/`PortForwardingStore`; `container.ports`): SwiptermKit mirrors a guest port on the device's 127.0.0.1 automatically only when its program is in a login session (terminal, agent commands); services the init system starts (nginx) need `setForwarding`, from the Ports screen (`App/Linux/LinuxPortsView.swift`, inspector and terminal bar). Choices are kept in the container's `ports.json` (kept across a reset) and passed as `Configuration.forwarding` at boot.

**Model storage.** `LocalModelStore` keeps models in `Application Support/LocalAgentShell/Models` or a folder the user chose in Files (`OnDeviceLibrary.useModelsFolder`, a bookmark in `localagent.modelsFolderBookmark`, security-scoped access kept for the app's life); both are listed, downloads go to the chosen one. A model is a folder `org__name[__variant]` (or `org/name`) with this app's `.localagent-model.json` (older builds wrote `.agentios-model.json`), GUeeeChat's `.gueee-model.json`, or just `config.json` + all indexed `.safetensors`; `.localagent-downloading` hides an unfinished download. Keep this layout compatible with GUeeeChat.

**On-device KV reuse.** `AgentLocal/MLXSessionCache` keeps one `ChatSession`. A request that is the previous request + the model's reply + new tool/user messages continues it via `streamDetails(to:)` (only new tokens are prefilled); anything else starts a new session. Qwen3.5 is hybrid (linear attention can't be trimmed), so reuse works for tool-result steps; a new user message re-renders earlier assistant turns and rebuilds. Unloading a model invalidates the session. Never turn thinking off for on-device models to help caching: small models need it to plan their steps.

**UI.** Projects → Tasks → Task (`App/Projects/ProjectsListView.swift`, `ChatListView`, `ChatView`); New Project / Change Model sheets share `ModelChooserSections`; New Project also picks the Linux (`App/Linux/LinuxViews.swift`: `LinuxEnvironmentForm`, `LinuxStatusRow`, `LinuxSetupCard`, `LinuxInspectorSection`). The terminal (`App/Terminal/`) is one `TerminalSession` per project kept in `AppModel`, a `ContainerTerminal` that shows setup/boot output while it waits; SwiftTerm uses a steady cursor (a blinking one keeps an animation running, which also stalls XCTest's idle wait).

**Names and data from earlier versions.** The app was called AgentiSH (code name agentios). `App/Services/LegacyData.swift` moves that data once at launch, before `AppModel` exists: `Application Support/agentios` → `LocalAgentShell` (and `agentios.sqlite` → `LocalAgentShell.sqlite`), UserDefaults `agentios.*` → `localagent.*`, Keychain service `agentios` → `localagent`; the database migration `v4-local-agent-shell-tool-ids` renames the built-in tools' source ID `agentios.tools` → `localagent.tools`. Don't remove these. The bundle ID in the git-ignored `Config/Local.xcconfig` stays as App Store Connect has it.

**Persistence.** `AppDatabase` (GRDB) stores JSON blobs per row, so new optional fields need no migration; schema changes get a new named migration, never an edit to an existing one.

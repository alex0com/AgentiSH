# agentios: an on-device iOS agent (gueee chat + minimal agent + iSH)

## Context

agentios is a new iOS app. It runs a **minimal** agent directly on the phone with a small local MLX model, and the agent's commands execute in an embedded **iSH** (Alpine Linux, i386, emulated).
- The chat UI, on-device models, remote API servers and MCP over HTTP/SSE come from gueee (`~/Projects/gueee`).
- The agent idea comes from harness (`~/Projects/harness`), heavily reduced: phone models are small, so the prompt and tools are written new and kept tiny rather than copied.
- Small models do better with purpose-built tools than with improvised shell pipelines. File tools (read, write, edit, grep, list, find) are therefore native Swift, and the shell is only for running programs and installing packages.
- The model is taught that iSH is Alpine with `apk`, BusyBox and musl, not a full Linux distro.

Decisions so far:
- License: GPLv3, because iSH is linked in.
- Terminal: SwiftTerm.
- Model sources kept: on-device MLX models, remote API servers and MCP over HTTP/SSE.
- Dropped: Foundation Models, image generation, containers/VMs and harness's large prompt library.

Hard rules: never edit `~/Projects/gueee`, `~/Projects/harness` or upstream files in `Vendor/ish`. Everything the agent runs executes inside iSH; native file tools touch only `/projects`.

---

## 1. Repo layout (`~/Projects/agentios`)

```
App/                         iOS app (from gueee/App, reshaped)
Packages/AgentKit/           SwiftPM, platforms iOS 26 + macOS 26 (macOS so `swift test` runs)
  AgentCore                  ← gueee GueeeCore (minus image gen / ShowImageTool) + small engine changes
  AgentMarkdown              ← GueeeMarkdown (verbatim)
  AgentTranscript            ← GueeeTranscript (+ command-output rows)
  AgentMCP                   ← GueeeMCP (HTTP/SSE; stdio stays behind its #if os(macOS) guard)
  AgentTools                 NEW: tool definitions, native file tools, shell tools, prompt text,
                             CommandRunner protocol (+ ExecSpec/ExecResult/CapturedOutput from harness)
  AgentTesting               ← harness HarnessTesting FakeProvider + HostSandbox, adapted
Packages/AgentLocal/         ← gueee GueeeLocal, MLX only (+ KV prefix reuse)
ISHKit/                      Xcode framework target: C bridge over iSH + Swift ISHKernel/ISHRuntime/ISHPty
  Build/xcode-meson.sh, Build/xcode-ninja.sh   ← adapted from Vendor/ish/app/
Vendor/ish/                  git submodule github.com/ish-app/ish (pinned); nested: deps/libarchive only
Tools/MockServer, Tools/MockMCP   ← gueee (mock server extended, see §9)
Tools/fetch-rootfs.sh        downloads iSH's stock Alpine rootfs → App/Resources/rootfs.tar.gz
Config/{Shared,Signing}.xcconfig, Local.xcconfig.example  ← gueee, renamed
project.yml, CLAUDE.md, README.md, LICENSE (GPLv3), docs/
```

- **Identity:**
  - bundle ID `local.agentios.app`, product name `agentios`;
  - Keychain service `agentios`;
  - database at `AppSupport/agentios/agentios.sqlite`;
  - models in `AppSupport/agentios/Models`, rootfs in `AppSupport/agentios/rootfs`;
  - projects in `Documents/Projects`.
- **Entitlements:** copy from `gueee/App/Resources/GUeeeChat.entitlements` (increased memory limit and extended virtual addressing).
- **Info.plist:** copy gueee's and add `UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace`, so Files shows projects. Drop the camera and photo-add usage descriptions if image features go.
- **Language modes:** the app stays Swift 5 with targeted concurrency; the packages are Swift 6 (swift-tools 6.2, `.iOS(.v26)`), as in gueee.

## 2. AgentCore (from GueeeCore): small engine changes only

Copy `gueee/Packages/GueeeKit/Sources/GueeeCore` and remove:
- `Chat/ImageGenerationRun.swift`, `Models/ImageGeneration.swift`, `Providers/ImageGenerationClient.swift`;
- `Tools/ShowImageTool.swift` and its uses (`PromptAssembler.swift:70-72`, `ChatEngine.swift:378-386`);
- `OnDevice` keeps `LocalModels.swift`.

Changes in `Chat/ChatEngine.swift`, which already loops stream → tool calls → permission → `ToolRouter` → results:
1. **Tool source:** in `Tools/ToolDefinition.swift`, change `ToolSourceKind.app` to mean the built-in agent tools. Delete the special `.app` branch at `ChatEngine.swift:378`, so every tool goes through `delegate.requestPermission` and `toolRouter.execute`. Auto-allowing read-only tools is the delegate's decision (§7).
2. **Context budget:** add `contextBudgetTokens: Int?` to `GenerationOptions`. Before each turn, estimate the prompt size from the last assistant message's `metrics.promptTokens` plus the characters added since ÷ 4 (the same estimate as `ContextUsage.estimate` in `Metrics/GenerationMetrics.swift`). Above 75% of the budget:
   - **Step A (cheap):** replace the bodies of all tool results except the last 3 with `[output removed to save space]`. Do this in `PromptAssembler`, at request time only, so stored messages are untouched. Record the cut in `Conversation.toolResultsShortenedBefore: Date?`, following harness's `HarnessCore` `Conversation` field. The cut point only moves forward, so the KV prefix stays stable until the next cut.
   - **Step B (if still above 75%):** a summary turn. It is a request with no tools and the prompt `AgentPrompts.compaction`, stored as a `Message` with `compaction: true`. `PromptAssembler` then starts the request path at the newest compaction message. Port a minimal version of harness's `compact(upTo:)` and `Message.compaction`/`requestPath()` (`harness/Packages/HarnessKit/Sources/HarnessCore/Chat/ChatEngine.swift`, `Models/Message.swift`).
3. **Turn limit:** keep `maxAgenticTurns`, but default it to 25 for agent projects. The existing `requestContinue` handles running past it.
4. Keep `takeSteeringMessage` (typing while the agent runs) and sequential tool execution.

`AppDatabase`: this is a new app, so rewrite migration `v1` as the full schema: gueee's tables plus `workspace` reshaped as a project (§7) and `conversation.toolResultsShortenedBefore`. All later changes get new named migrations, append-only.

## 3. AgentTools (new): tools built for small models

### 3.1 Runtime boundary
`AgentTools/CommandRunner.swift`:
- Copy `ExecSpec`, `ExecResult`, `CapturedOutput` and the cancellation semantics from `harness/Packages/HarnessKit/Sources/HarnessContainer/ContainerRuntime.swift`. Leave out `SandboxConfig` and the container types.
- The protocol:
  ```swift
  public protocol CommandRunner: Sendable {
      func exec(_ spec: ExecSpec) async throws -> ExecResult   // cancelling kills the command
  }
  ```
- `ISHRuntime` (ISHKit) implements it on device. `HostCommandRunner` (AgentTesting, macOS, `Process` running `/bin/sh -c`, adapted from `HarnessTesting/HostSandbox.swift`) implements it for tests.
- Copy `OutputCap.swift` verbatim from `harness/.../HarnessTools/OutputCap.swift`.

### 3.2 Paths (`GuestPaths`)
- The project lives at guest path `/projects/<slug>`, which is host `Documents/Projects/<slug>`.
- Path resolution:
  - relative paths resolve against the project;
  - `/projects/...` maps to host paths;
  - `~` is `/root`.
- Writes are allowed only inside `/projects`. Any other absolute path (`/etc`, `/usr`, …) goes through `CommandRunner`: `cat` to read, and `sh -c 'mkdir -p "$(dirname "$1")" && cat > "$1"' _ path` with stdin to write. The reason is that fakefs keeps metadata in `meta.db`, so the host must never write into rootfs `data/`.
- Resolved paths are standardized, and anything escaping `/projects` via `..` or symlinks is routed through iSH as well.

### 3.3 Tool set
`AgentToolSource: ToolProviding`, with `sourceKind: .app` and `sourceName: "iSH"`. Each description is one line, and every argument has a one-line description.

| Tool | Args | Implementation | Read-only |
|---|---|---|---|
| `run_command` | `command`, `timeout_seconds?` (default 60, max 600) | iSH `/bin/sh -c` in the project folder. Result: `exit N` + stdout + `[stderr]` section, capped | no |
| `install_package` | `packages: [string]` | iSH `apk add --no-progress`. Runs `apk update` once per app session first. Maps Debian/brew names via an alias table (`python`/`python3-pip`/`pip` → `python3`/`py3-pip`, `build-essential`/`gcc`/`g++`/`make` → `build-base`, `nodejs`/`npm` → `nodejs npm`, `vim` → `vim`, `ssh` → `openssh-client`, …). On "no such package" it runs `apk search -q <name>` and `apk search -q cmd:<name>` and returns up to 8 suggestions | no |
| `read_file` | `path`, `start_line?`, `max_lines?` (default 300) | native; numbered lines; rejects binary; 1 MB file limit; says "lines X–Y of Z" | yes |
| `write_file` | `path`, `content` | native, creates parent folders; returns byte and line count | no |
| `edit_file` | `path`, `old_text`, `new_text`, `replace_all?` | native exact replace. If there's no exact match it retries ignoring leading/trailing whitespace per line, but only for a unique match. If there's still none it returns the 3 most similar line windows with line numbers. If the match isn't unique it says how many matched and asks for more context | no |
| `list_files` | `path?`, `depth?` (default 2) | native tree with sizes; skips `.git`, `node_modules`, `__pycache__`; 200 entries max | yes |
| `find_files` | `pattern` (glob, `**` supported) | native `fnmatch`-style matcher; 200 results max | yes |
| `grep` | `pattern`, `path?`, `file_glob?`, `ignore_case?` | native `NSRegularExpression`, falling back to a literal search if the regex doesn't compile; `file:line: text`; 200 lines max; skips binary files and the skipped folders above | yes |
| `fetch_url` | `url` | native `URLSession` (not iSH, since the emulator is slow); HTML turned into text with the stripping logic from harness's `web_fetch` in `HarnessTools/BuiltinTools.swift`; capped | yes (network) |

**`run_command` guard rails:** these help small models, and each says what it did in the result.
- If the command starts with `apt`, `apt-get`, `yum`, `dnf`, `brew` or `pacman`, it isn't run. The result says: "This is Alpine Linux (iSH). Use install_package, e.g. install_package(["python3"])."
- A leading `sudo ` is removed and a note is added: "you are root".
- `systemctl` or `service` returns "no init system/services in iSH; run the program directly (background with `&` and `nohup`)".
- Exit code 127 (`sh: X: not found`) makes it run `apk search -q cmd:X` and append "Not installed. Try install_package(["<suggestion>"])".
- On a timeout the process group is killed, and the result says it timed out and suggests a longer `timeout_seconds` or running the program in the background.

**Output limits:**
- `ToolOutputLimits` is about 6 KB for on-device connections and 30 KB for remote ones, chosen by `WorkspaceModel` from the connection's `APIStyle`.
- Results use `OutputCap.apply`, which keeps the head and the tail.

**Enabling tools:** each tool can be turned off per project through gueee's existing `ToolSelection.disabledToolKeys` UI.

### 3.4 Prompts (`AgentTools/AgentPrompts.swift`)
These are plain Swift strings, not a template library. Draft of the system prompt (about 250 tokens; `{…}` filled in at request time):

```
You are a coding agent on an iPhone. You work in project folder {project_path} inside iSH.

About iSH:
- Alpine Linux, 32-bit x86, emulated. Not a full Linux distro. Commands run slowly.
- Install software with the install_package tool (Alpine apk). Never apt, yum or brew.
  Alpine names: python3, py3-pip, build-base (gcc, make), nodejs, npm, git, curl, bash.
- Default shell is BusyBox sh. Many commands have fewer options than on Ubuntu.
- musl libc: programs built for glibc or 64-bit don't run. No systemd, no services, no Docker.
- You are root. There is no sudo.

How to work:
- Use read_file, list_files, find_files and grep to look at files, not cat or ls in run_command.
- Use edit_file for small changes and write_file for new files.
- Use run_command to run programs, scripts and tests. Keep commands short.
- Do one step at a time. Check each result before the next step.
- When the task is done, say what you did in a few sentences.

Today is {date}. Files in the project: {top_level_listing}
```

- `{top_level_listing}` is at most 30 entries, from `list_files depth 1`.
- An optional project instructions file, `AGENT.md` in the project root, is appended if it exists (capped at 2 KB).
- `AgentPrompts.compaction` is a short summary prompt (goal, done, files changed, next step), and `AgentPrompts.title` reuses gueee's title prompt.
- The same prompt is used for remote models.

## 4. AgentLocal (from GueeeLocal)

Copy `gueee/Packages/GueeeLocal`:
- Delete `AppleModelProvider.swift` and its branch in `OnDeviceProvider.swift`.
- Rename the storage paths to agentios.

Changes in `MLXProvider.swift`/`MLXRuntime.swift`:
1. **Surface rejected tool calls.** `MLXProvider.swift:80` falls through `default:` for `Generation.rejectedToolCall`. Turn it into a synthetic tool call named `__invalid_tool_call` carrying the raw text. The engine then answers it with an error result: "Your tool call could not be parsed. Use the exact JSON format: {…}". The model gets feedback instead of the loop silently ending.
2. **KV prefix reuse.**
   - First check whether `ModelContainer.generate(input:parameters:tools:)` already reuses anything: `info.cachedPromptTokenCount` is already reported, at `MLXProvider.swift` in the `.info` case.
   - If it doesn't, keep `(tokens: [Int], cache: [KVCache])` per conversation in `MLXRuntime`. It is invalidated on a model change, an unload or another conversation.
   - Each request:
     1. `container.perform { context in … }`;
     2. prepare the input to get the prompt tokens;
     3. find the common prefix with the cached tokens;
     4. if `canTrimPromptCache(cache)`, `trimPromptCache(cache, numTokens: cached − common)`; otherwise reuse only an exact full prefix, or rebuild;
     5. feed only the suffix via `MLXLMCommon.generate(input:cache:parameters:context:…tools:)` (`Evaluate.swift:1757`/`1832`);
     6. after generation, store prompt + generated tokens as the new cache contents.
   - `ChatSession.swift` (the token ledger, and hybrid/recurrent caches as in Qwen3.5) is the reference implementation.
   - Thinking stays on (the model's default): small models need it to plan. Reuse still works for tool-result steps, where templates keep the turn's reasoning.
   - **Don't set `GenerateParameters.maxKVSize`.** Rotating caches break prefix reuse; the budget is enforced by the engine (§2.2) instead.
3. **Context budget:** `contextBudgetTokens` = min(the model's `contextLength`, 16,384 when more than about 5 GB is available, else 8,192), passed through `GenerationOptions`.
4. **Catalog:** add `agentCapable: Bool` to `LocalModelEntry` (`AgentCore/OnDevice/LocalModels.swift`). Recommend Qwen3.5 4B by default and 9B where `MemoryFit` says `.fits`. The library sorts agent-capable models first.
5. **Background:** keep gueee's rule that on-device runs stop when the app goes to the background. Continue resumes the agent loop.

## 5. iSH integration (Vendor/ish + ISHKit)

### 5.1 Getting and building iSH
- `git submodule add https://github.com/ish-app/ish Vendor/ish`, pinned to the current master commit. Then `git -C Vendor/ish submodule update --init deps/libarchive`.
- Dev Mac prerequisites: `brew install meson ninja lld` (documented in CLAUDE.md).
- `project.yml` adds XcodeGen **legacy targets**, which mirror iSH's `iSH.xcodeproj`:
  - `ISHMeson` runs `ISHKit/Build/xcode-meson.sh`, a copy of `Vendor/ish/app/xcode-meson.sh` with the source dir set to `Vendor/ish`. It writes the darwin/aarch64 cross file and runs meson setup/configure into `$(CONFIGURATION_BUILD_DIR)/meson`.
  - `ISHNinja` runs `ISHKit/Build/xcode-ninja.sh` with `libish.a libish_emu.a libfakefs.a`. It depends on `ISHMeson`.
  - Keep iSH's fixes: unset `SDKROOT` for meson's native compiler check (iSH issues #671/#689), find meson/ninja on the login-shell `PATH`, and the source path must contain no spaces and not be in iCloud.
- The `ISHKit` framework target (iOS):
  - depends on `ISHNinja`;
  - `LIBRARY_SEARCH_PATHS` = the meson build dir;
  - links `-lish -lish_emu -lfakefs`, the meson-built libarchive, and `libsqlite3.tbd`;
  - `HEADER_SEARCH_PATHS` = `Vendor/ish`, `Vendor/ish/deps/...` and the meson build dir (generated headers).
  - It exposes only our own C header, `ISHKit/Bridge/ISHBridge.h`, via a module map. iSH headers are included only in our `.c`/`.m` files.
  - It depends on the `AgentTools` package product for `CommandRunner`.
- Simulator builds use iSH's arm64 gadgets, the same as device builds.

### 5.2 Rootfs
- `Tools/fetch-rootfs.sh` downloads iSH's stock Alpine x86 rootfs from the `ROOTFS_URL` in `Vendor/ish/app/iSH.xcconfig` into `App/Resources/rootfs.tar.gz`. It runs as a build phase that skips the download if the file is present (git-ignored).
- It also runs iSH's `app/gen_apk_repositories.py` logic so `/etc/apk/repositories` points at iSH's Alpine mirror.
- Nothing extra is preinstalled; the agent installs what it needs with `install_package`.

### 5.3 C bridge (`ISHKit/Bridge/`, ported from iSH `app/AppDelegate.m`, `app/Roots.m`, `app/Terminal.m`, `app/TerminalViewController.m`, `kernel/init.c`)

```c
int  ish_import_rootfs(const char *tar_gz, const char *root_dir, void (*progress)(double, void*), void *ctx); // fakefs_import → root_dir/{data,meta.db}
int  ish_boot(const char *root_dir, const char *projects_host_dir, char *err, size_t errlen);
void ish_set_exit_handler(void (*cb)(int pid, int status, void *ctx), void *ctx);
int  ish_spawn(const char *const *argv, const char *const *envp, int in_fd, int out_fd, int err_fd, int *pid_out);
typedef struct ish_pty ish_pty;
ish_pty *ish_pty_spawn(const char *const *argv, const char *const *envp, int rows, int cols,
                       void (*on_output)(const char *, size_t, void *), void (*on_exit)(int, void *), void *ctx);
void ish_pty_write(ish_pty *, const char *, size_t);   // tty_input
void ish_pty_resize(ish_pty *, int rows, int cols);
void ish_pty_close(ish_pty *);                         // SIGHUP to its session
```

**`ish_boot`** follows `AppDelegate -boot`:
1. `mount_root(&fakefs, root_dir/data)`;
2. `become_first_process()`;
3. `FsInitialize`-equivalent, `create_some_device_nodes`;
4. procfs at `/proc`, devpts at `/dev/pts`;
5. **realfs mount of `projects_host_dir` at `/projects`**, creating the mount point first;
6. write `/etc/resolv.conf` from `res_ninit` (`configureDns`), and refresh it on reachability changes from Swift;
7. install our `exit_hook`, which reports every child of init to the registered handler, not only pid 1 like iSH's `ios_handle_exit`;
8. a console tty driver that discards output;
9. pid 1 = `/bin/sh -c 'while :; do sleep 3600; done'`, so orphans get reaped.

It is idempotent and runs once per process; the kernel is never torn down.

**`ish_spawn`** runs on **one dedicated spawner pthread**, because iSH's `current` is thread-local. It sends requests through a queue:
1. `become_new_init_child()`;
2. `setsid` (its own process group, for kill);
3. wrap the host pipe fds as guest fds 0, 1 and 2 with our own copy of `kernel/init.c`'s static `open_fd_from_actual_fd`, built from `fd_create` + `realfs_fdops`;
4. `do_execve`, `task_start`;
5. return the pid and reset `current`.

**`ish_pty_spawn`** follows `startSession` and `Terminal.m`:
- `pty_open_fake` with our `tty_driver` ops (the `write` callback calls `on_output`);
- `create_stdio("/dev/pts/N", …)`;
- set the winsize, `do_execve`, `task_start`.

Exact iSH function names are confirmed against the pinned `Vendor/ish` sources when the bridge is written.

### 5.4 Swift layer (`ISHKit/`)
- **`ISHKernel`** (actor, a singleton owned by `AppModel`):
  - states: `.notInstalled → .installing(progress) → .booting → .ready | .failed(msg)`;
  - imports the rootfs on first launch;
  - boots on a background thread at app launch;
  - runs `apk fix` once after the first import;
  - offers "Reset Linux environment", which deletes the rootfs and re-imports it on the next launch (an alert asks the user to restart).
- **`ISHRuntime: CommandRunner`:**
  - `exec(spec)` builds argv `["/bin/sh","-c","cd -- \"$0\" && exec \"$@\"", workdir, …spec.argv]` with the environment (`PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin`, `HOME=/root`, `TERM=dumb`, plus `spec.environment`);
  - creates 3 pipes, writes stdin, and reads stdout and stderr on background queues up to `captureLimit`, counting `droppedBytes`;
  - waits for the exit handler's status;
  - on a timeout or task cancellation, runs `ish_spawn(["/bin/kill","-KILL","-<pgid>"])` and returns `timedOut`.
- **`ISHPtySession`** feeds bytes to SwiftTerm and forwards input and resize events.

## 6. Terminal pane (`App/Terminal/`)
- SPM dependency `migueldeicaza/SwiftTerm` 1.20.0, as in `harness/project.yml`.
- `TerminalPane` wraps SwiftTerm's iOS `TerminalView` in a `UIViewRepresentable` and connects it to `ISHPtySession`, which runs `/bin/sh -l` with cwd = the project.
- Accessory keys: Esc, Tab, Ctrl, arrows.
- Each project keeps one session that stays alive while the app runs. The terminal and the agent share the kernel and the files.

## 7. App (`App/`, from gueee)

- **Model:** `Workspace` becomes a project. In `AgentCore/Models/Workspace.swift`, add `name`, `slug`, `connectionID`, `modelID` and `permissionMode` (`.ask | .allowEdits | .allowAll`), and keep the per-model settings overrides and `tools: ToolSelection`. Conversations (tasks) are unchanged.
- **Navigation** (`Navigation/RootView.swift`, `Navigator.swift`): **Projects → Tasks → Task.**
  - `ModelsListView` becomes `ProjectsListView`.
  - A new project sheet takes a name, a connection and a model. It defaults to "On This iPhone" with the recommended local model, and links to the model library to download one.
  - It creates `Documents/Projects/<slug>`.
  - Keep `ChatListView` (tasks) and `RecentlyDeletedView`.
- **Task screen** (`Chat/ChatView.swift`):
  - The transcript and composer are unchanged.
  - On iPad the terminal sits in a bottom split; on iPhone a segmented control switches between Chat and Terminal.
  - The toolbar shows the iSH boot state.
  - In `AgentTranscript` and `Transcript/TranscriptRows.swift`, rows for `run_command`/`install_package` show `$ command`, a collapsible monospaced output and the exit code; `edit_file` shows a small diff (old → new); other tools use the existing compact tool row.
- **`Models/WorkspaceModel.swift`:**
  - `rebuildEngine()` (line 71) uses `ToolRouter(providers: [agentTools, app.mcpHost])`, with `agentTools = AgentToolSource(runner: app.ish, paths: GuestPaths(project), limits: …)`.
  - `tools(for:)` (line 156) appends the agent tools and drops `ShowImageTool`.
  - The `GenerationOptions` it passes (via `ChatController`) set `workingDirectory = /projects/<slug>`, `contextBudgetTokens` and `maxAgenticTurns: 25`.
  - `requestPermission`: allow if `readOnlyHint == true`; allow if the mode is `.allowAll`, or `.allowEdits` for write/edit tools; allow if a `ToolGrant` exists; otherwise the existing UI continuation.
  - The system prompt is built at request time from `AgentPrompts.system(…)` and replaces the server or model system prompt for agent projects.
- **`Models/AppModel.swift`:**
  - owns `ish: ISHRuntime` and `ishKernel`;
  - starts the boot in `init` (in the background);
  - keeps `OnDeviceProvider.register()` and the "On This iPhone" connection;
  - removes the Foundation Models entries.
- **Inspector** (`Inspector/InspectorView.swift`): adds the permission mode, the agent tool toggles and the context gauge (the existing one, fed by the budget); drops image and Foundation Models controls.
- **Removed:** `Transcript/ImageViews.swift`, the image model UI and the Foundation Models UI.
- **Kept:** Servers, MCP, Settings and the model library.
- **Help:** `Help/HelpView.swift` is rewritten (what iSH is, apk, where files are).

## 8. Docs
- **`CLAUDE.md`:**
  - commands (`swift test` per package, `xcodegen generate`, `xcodebuild`, meson/ninja prerequisites, rootfs fetch);
  - the architecture (the iSH boot/spawn flow and spawner thread, `CommandRunner`, `GuestPaths` rules, the tool set, KV reuse);
  - the hard rules above.
- **`README.md`:** features, requirements, building, and acknowledgements and licenses (iSH GPLv3 + `LICENSE.IOS`, SwiftTerm, gueee's package list).
- **`LICENSE`:** GPLv3.

## 9. Milestones
1. **Scaffold:** copy gueee into the layout above, rename it, strip image gen, Foundation Models and `ShowImageTool`, and write the new `project.yml`. The app builds and chats in the Simulator with the mock server, and `swift test` passes in both packages.
2. **AgentTools + engine changes:**
   - `HostCommandRunner`, plus `FakeProvider` adapted from `harness/.../HarnessTesting/FakeProvider.swift` to AgentCore's `InferenceProvider`.
   - Tests for every tool: path rules, the edit-file fallbacks, the grep literal fallback, the `run_command` guard rails (apt, sudo, 127 hint), the alias table, output caps, the compaction steps, and denial.
3. **iSH build:** the submodule, legacy targets, rootfs fetch and `ish_boot`. `ISHKitTests` boots iSH and runs `uname -m` (prints `i686`).
4. **Exec and wiring:** `ish_spawn`, `ISHRuntime` and `AgentToolSource` wired in `WorkspaceModel`, using the mock-server agent UI test.
5. **Terminal:** the pty bridge and the SwiftTerm pane.
6. **AgentLocal:** rejected tool calls, KV reuse and the budget; device runs with Qwen3.5 4B.
7. Docs, help and polish.

## 10. Verification
- **macOS packages:**
  - `cd Packages/AgentKit && swift test` runs the gueee suites, the tool tests and the engine tests, using `HostCommandRunner` and `FakeProvider`.
  - `swift test --filter AgentToolsTests` runs just the tool tests.
  - `cd Packages/AgentLocal && swift test` runs the request-mapping tests, plus a prefix-cache test behind `AGENT_LOCAL_INTEGRATION=1`: two consecutive agent turns, where turn 2 reports `cachedPromptTokenCount` > 0.
- **`ISHKitTests`** (iOS Simulator, `xcodebuild test -scheme agentios -destination 'platform=iOS Simulator,name=iPhone 17'`):
  - boot reaches `.ready`;
  - `echo hi` gives stdout `hi`, exit 0;
  - `echo e >&2; exit 3` gives separate stderr and exit 3;
  - stdin `abc` through `cat` gives `abc`;
  - `sleep 100` with a 1 s timeout gives `timedOut`, and `ps` shows no sleep;
  - task cancellation kills the command;
  - a file written through `run_command` in `/projects/t` appears in `FileManager` and vice versa;
  - a pty session echoes typed input.
- **UI test** (`UITests/`, against `Tools/MockServer/mock_server.py`, extended so a message containing "agent" returns a `run_command` call `echo agent-ok > out.txt && cat out.txt`, then a final answer):
  1. create a project;
  2. send "agent";
  3. approve;
  4. check the row shows `agent-ok` and `Documents/Projects/<p>/out.txt` exists;
  5. switch to Terminal, type `ls` and see `out.txt`.
- **Device** (MLX doesn't run in the Simulator), on an iPhone with 12 GB:
  - download Qwen3.5 4B and give it "install python3, then write primes.py that prints primes below 50 and run it". Expected: `install_package(["python3"])` (not apt), `write_file`, `run_command python3 primes.py`, and correct output;
  - check that steps after the first prefill fast (cached tokens in the speed stats);
  - try a deliberate `apt-get` prompt to see the guard rail;
  - fill the context to watch the step A/B compaction;
  - keep an eye on memory with the model loaded and iSH running.

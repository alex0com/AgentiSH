<p align="center">
  <img src="docs/icon.png" width="160" alt="AgentiSH icon">
</p>

<h1 align="center">AgentiSH</h1>

<p align="center">
  <b>An AI agent that lives on your iPhone.</b><br>
  It runs a model on the phone, works in a real Linux shell inside the app, installs packages,
  writes and runs code, and tells you what it did. No server needed.
</p>

<p align="center">
  <img src="docs/screenshots/python-install.png" width="260" alt="The agent installs Python and checks its version">
  <img src="docs/screenshots/python-script-1.png" width="260" alt="The agent writes a Python script and runs it">
  <img src="docs/screenshots/fetch-url.png" width="260" alt="The agent reads Hacker News and summarizes it">
</p>

> **Early version.** Runs on iOS / iPadOS 27. Tested on an iPhone 17 Pro Max with Qwen3.5 4B,
> and in the iOS Simulator with server models.

## What it does

AgentiSH combines three things in one app:

- **A model on the device.** Open-weight models (Qwen3.5, Gemma 4, LFM2.5, …) run on the phone
  with [MLX](https://github.com/ml-explore/mlx-swift-lm), downloaded from Hugging Face. Qwen3.5 4B
  runs at about 24 tokens/s on an iPhone 17 Pro Max. A model on your own server or a cloud API
  (OpenAI-compatible or Anthropic) works too.
- **A Linux system.** [iSH](https://github.com/ish-app/ish) is built into the app: Alpine Linux,
  emulated, with `apk` for packages. Each project is a folder the agent works in, also visible in
  the Files app.
- **A small agent made for small models.** A short system prompt that explains the environment,
  and a handful of purpose-built tools instead of improvised shell pipelines.

| | | |
|:---:|:---:|:---:|
| <img src="docs/screenshots/projects-empty.png" width="240"><br>**Projects**, the Linux environment and models | <img src="docs/screenshots/new-task.png" width="240"><br>**A new task** in a project | <img src="docs/screenshots/who-are-you.png" width="240"><br>**Thinking** shown as its own block |
| <img src="docs/screenshots/tool-call.png" width="240"><br>**Permissions** before commands and installs | <img src="docs/screenshots/python-install.png" width="240"><br>**`install_package`** and **`run_command`** | <img src="docs/screenshots/python-script-2.png" width="240"><br>The agent checks its work and reports |
| <img src="docs/screenshots/terminal.png" width="240"><br>**A terminal** in the project's folder | <img src="docs/screenshots/settings.png" width="240"><br>**Project settings**: folder, permissions, context | <img src="docs/screenshots/models.png" width="240"><br>**On-device models** with a memory check |

## How it works

### Projects and tasks

A project is a folder: `/projects/<name>` in Linux and Files → AgentiSH → Projects on the device.
It has a model, which you can change at any time, and its own tasks (conversations). An
`AGENT.md` in the folder gives the agent standing instructions for that project.

### The agent's tools

| Tool | What it does | Where it runs |
|---|---|---|
| `read_file`, `write_file`, `edit_file` | Read and change files, with line numbers | Directly on the project folder (fast) |
| `list_files`, `find_files`, `grep` | Look around the project | Directly on the project folder |
| `run_command` | Run a program or script | BusyBox `sh` in iSH |
| `install_package` | Install Alpine packages | `apk` in iSH |
| `fetch_url` | Read a web page as text | The phone's network stack |

Small models make predictable mistakes, so the tools help:

- **`run_command`:** `apt`, `yum` and `brew` are answered with the Alpine way, `sudo` is dropped
  (you are root), and a missing command comes back with the package that provides it.
- **`install_package`:** Debian names are mapped to Alpine (`python3-pip` → `py3-pip`,
  `build-essential` → `build-base`), and an unknown name returns suggestions.
- **`edit_file`:** line numbers copied from `read_file` and wrong indentation are tolerated, and
  when the text isn't found, the closest lines are shown.

### Permissions

Reading is always allowed. Each project chooses: **Ask Every Time**, **Allow File Edits**, or
**Allow Everything**. When asked, you can allow once, always allow a tool, or deny.

### Long tasks on a small model

- **Cache reuse.** Each step of a task only processes what's new since the last step: the
  model's KV cache is reused between tool calls.
- **Live progress.** Token counts and speed update live, including while the model writes a
  long tool call, which shows as "Writing a tool call… N tokens".
- **Fitting the context.** When the context fills up, old tool output is shortened first, then
  the task is summarized so the agent can keep going.

### The Linux environment

iSH emulates a 32-bit x86 Linux (Alpine 3.19) without a JIT, so programs run slower than on a
computer but work: Python, Node.js, git, compilers and the rest of Alpine's packages. Linux runs
while the app is open; the terminal and the agent share it. **Settings → Reset Linux
Environment** starts it fresh (project folders are kept).

## Build it

### Requirements

- A Mac with Apple silicon, Xcode 27 or later, iOS / iPadOS 27 or later on the device
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), and the tools iSH's build needs: meson,
  ninja, and LLVM's clang + lld (iSH's vDSO is an i386 ELF library)

```sh
brew install xcodegen meson ninja llvm lld
```

### Steps

```sh
git clone --recurse-submodules <this repository> agentish
cd agentish
# If you cloned without --recurse-submodules:
git submodule update --init Vendor/ish
git -C Vendor/ish submodule update --init deps/libarchive

xcodegen generate
open agentios.xcodeproj
```

Choose the **agentios** scheme and run it in a simulator or on a device. The first build
downloads iSH's Alpine root filesystem (`Tools/fetch-rootfs.sh`) and builds iSH's kernel with
meson and ninja (`ISHKit/Build/build-ish.sh`). Xcode asks once to trust SwiftTerm's build plugin;
on the command line add `-skipPackagePluginValidation`.

### On your iPhone

Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig` (git-ignored) and set your team
and a bundle ID:

```
PRODUCT_BUNDLE_IDENTIFIER = com.example.agentish
DEVELOPMENT_TEAM = ABCDE12345
CODE_SIGN_STYLE = Automatic
```

Then build and install from Xcode, or:

```sh
xcodebuild -project agentios.xcodeproj -scheme agentios -destination 'id=<device id>' \
  -derivedDataPath build/DerivedData -skipPackagePluginValidation -allowProvisioningUpdates build
xcrun devicectl device install app --device <device id> \
  build/DerivedData/Build/Products/Debug-iphoneos/agentios.app
```

On-device models need the **Increased Memory Limit** capability on your App ID; automatic signing
adds it. In the app, tap **New Project → Get Models…** and download Qwen3.5 4B to start.

### TestFlight

`Tools/testflight.sh` archives a Release build (the build number is the date and time) and
uploads it to App Store Connect; `--no-upload` only exports `build/testflight/agentios.ipa`. It
needs `Config/Local.xcconfig`, an app record with that bundle ID in App Store Connect, and Xcode
signed in to your account (or an App Store Connect API key in `ASC_KEY_PATH`, `ASC_KEY_ID`,
`ASC_ISSUER_ID`).

### Screenshots and icon

- `Tools/screenshot.sh --loop` takes screenshots of a connected iPhone into `docs/screenshots/`.
- `swift Tools/make-icon.swift` redraws the app icon (light and dark).

## Tests

| What | Command |
|---|---|
| Agent tools, engine, MCP, transcript (macOS; the host shell stands in for iSH) | `cd Packages/AgentKit && swift test` |
| MLX request mapping and session reuse | `cd Packages/AgentLocal && xcodebuild test -scheme AgentLocal -destination 'platform=macOS' -skipPackagePluginValidation` |
| …with a real model (downloads Qwen3.5 0.8B) | prefix the line above with `TEST_RUNNER_AGENT_LOCAL_INTEGRATION=1` |
| iSH in the app: boot, commands, timeouts, files, terminal | `xcodebuild test -scheme agentios -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -skipPackagePluginValidation -only-testing:ISHKitTests` |
| UI: create a project, the agent runs a command in iSH, the terminal | see below |

The UI tests use the mock server and start from a fresh install:

```sh
python3 Tools/MockServer/mock_server.py --port 8080 --vision --tps 200 &
xcrun simctl uninstall booted local.agentish.app   # or your bundle ID from Config/Local.xcconfig
xcodebuild test -scheme agentios -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -skipPackagePluginValidation -only-testing:agentiosUITests/SmokeTests/testAgentRunsACommandInLinux
```

## Project structure

| Folder | Contents |
|---|---|
| `App/` | The iOS app: SwiftUI screens, the UIKit transcript, the SwiftTerm terminal |
| `Packages/AgentKit/` | Chat engine, the agent's tools and prompt, MCP, transcript; tests run on macOS |
| `Packages/AgentLocal/` | On-device models (MLX) and KV cache reuse |
| `ISHKit/` | A C bridge to iSH's kernel and its Swift layer: boot, commands, terminals |
| `ISHKitTests/` | iSH tests, run inside the app in the simulator |
| `Vendor/ish/` | iSH (git submodule) |
| `Tools/` | Mock servers, rootfs download, TestFlight, screenshots, icon |
| `docs/` | Icon and screenshots |
| `plans/` | The design plan |

The repository and Xcode project are named agentios, the app's working title. `CLAUDE.md`
describes the architecture in more detail.

## License

AgentiSH is free software under the **GNU General Public License v3**, because it includes iSH.
See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md): iSH's App Store statement, where the code comes
from, and the licenses of the packages it uses.

Built on [iSH](https://github.com/ish-app/ish), [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-lm),
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), [GRDB](https://github.com/groue/GRDB.swift),
the [MCP Swift SDK](https://github.com/modelcontextprotocol/swift-sdk) and the other packages listed
in NOTICE.md. Claude, an AI model from Anthropic, wrote the source code; Alex Birkovsky directed
the work.

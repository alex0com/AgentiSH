import AgentCore
import SwiftUI

/// In-app help: short topics, written for iPhone and iPad.
struct HelpView: View {
    var body: some View {
        List {
            ForEach(HelpTopic.all) { topic in
                NavigationLink {
                    HelpTopicView(topic: topic)
                } label: {
                    Label(topic.title, systemImage: topic.icon)
                }
            }
        }
        .navigationTitle("Help")
    }
}

private struct HelpTopicView: View {
    let topic: HelpTopic

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(topic.sections, id: \.heading) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        if !section.heading.isEmpty {
                            Text(section.heading).font(.headline)
                        }
                        ForEach(section.paragraphs, id: \.self) { paragraph in
                            Text(LocalizedStringKey(paragraph))
                                .font(.body)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !section.code.isEmpty {
                            ForEach(section.code, id: \.self) { line in
                                Text(line)
                                    .font(.callout.monospaced())
                                    .textSelection(.enabled)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                            }
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(topic.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct HelpTopic: Identifiable {
    struct Section {
        var heading: String
        var paragraphs: [String]
        var code: [String] = []
    }

    var id: String { title }
    var title: String
    var icon: String
    var sections: [Section]

    static let all: [HelpTopic] = [
        HelpTopic(title: "Getting Started", icon: "sparkles", sections: [
            Section(heading: "", paragraphs: [
                "Local Agent Shell runs an AI agent on your iPhone or iPad. You give it a task; it reads and writes files and runs commands in a small Linux system inside the app, then tells you what it did.",
                "1. Tap **New Project…**, give the project a name and choose a model: a model on this device (tap **Get Models…** to download one; Qwen3.5 4B is a good start) or a model on a server.",
                "2. Describe a task, for example \"Write a Python script that prints the primes below 50 and run it.\"",
                "3. Allow the agent's commands as it asks, or let it work on its own in the project's settings (ⓘ).",
            ]),
            Section(heading: "Projects and tasks", paragraphs: [
                "A project is a folder the agent works in, with a model and its own tasks. You can switch a project to another model at any time (title menu → **Change Model…**); its tasks and files stay.",
                "Each task is a conversation with the agent. Long tasks are summarized automatically when the model's context fills up, so the agent can keep going.",
            ]),
        ]),
        HelpTopic(title: "The Linux Environment", icon: "terminal", sections: [
            Section(heading: "", paragraphs: [
                "Each project has a Linux of its own: a 64-bit ARM distribution such as Debian, Ubuntu, Fedora, Arch or Alpine, which you choose when you create the project. It is set up once (a download of 30–100 MB) and runs inside the app. Programs run more slowly than on a computer.",
                "The **Built-in** kernel runs as native code, so only programs are emulated; it's the fastest. The **Distribution** kernel is the distribution's own, emulated too: slower, but the real kernel and its modules. Change it in the project's settings (ⓘ).",
                "Install software with the distribution's package manager. The agent has a tool for it, and you can use the terminal, for example on Debian:",
            ], code: ["apt-get install -y python3-pip git", "apt-cache search nodejs"]),
            Section(heading: "Files", paragraphs: [
                "Each project's folder is /projects/<name> in Linux. The same folder is in the Files app under LocalAgent → Projects, so you can open, share or add files there.",
                "Packages you install and files outside /projects stay in the project's Linux. **Reset Linux…** in the project's settings (ⓘ) sets it up again, optionally as another distribution; the project folder is kept. Removing a project deletes its Linux.",
            ]),
            Section(heading: "Terminal", paragraphs: [
                "Tap the terminal button in a task to open a shell in the project's folder: instead of the chat on iPhone, under it on iPad. Each project keeps its terminal while the app runs.",
                "The bar above the keyboard has Esc, Ctrl, Tab and the arrow keys.",
            ]),
            Section(heading: "Limits", paragraphs: [
                "One project's Linux runs at a time: another project's commands stop it when it's idle. Linux pauses when you leave the app (after a running reply ends) and continues when you come back; long commands may be cut short. Programs built for x86 don't run: install the distribution's ARM packages instead.",
            ]),
        ]),
        HelpTopic(title: "Agent Tools and Permissions", icon: "hammer", sections: [
            Section(heading: "", paragraphs: [
                "The agent reads files (read_file, list_files, find_files, grep), changes them (write_file, edit_file), runs commands (run_command), installs packages (install_package) and reads web pages (fetch_url).",
                "Reading never needs permission. For everything else, the project's **Agent Permissions** setting decides: **Ask Every Time**, **Allow File Edits**, or **Allow Everything**. When the agent asks, you can allow once, always allow that tool, or deny.",
                "Commands run in the app's Linux system and can't reach the rest of your device, but they can change or delete the project's files.",
            ]),
            Section(heading: "Project instructions", paragraphs: [
                "Put an AGENT.md file in a project's folder to give the agent standing instructions for that project, such as the language to use or how to run the tests.",
            ]),
        ]),
        HelpTopic(title: "Models on This Device", icon: "iphone", sections: [
            Section(heading: "", paragraphs: [
                "Models under **On This iPhone** (or iPad) run on the device itself, with no network. Tap **Get Models…** to download one. Models marked good for agents use tools reliably.",
                "Downloaded models are open-weight models converted for MLX, from Hugging Face. The library suggests models that fit this device; you can also enter any mlx-community model ID.",
                "Models are kept inside the app unless you choose a folder: **Get Models… → Storage → Choose Folder…**, for example On My iPhone → Models. Then they survive deleting or replacing the app, other apps such as GUeeeChat can use the same folder, and MLX model folders you copy there with Finder or AirDrop (named like mlx-community__Qwen3.5-4B-4bit) appear in the library.",
            ]),
            Section(heading: "Memory", paragraphs: [
                "iOS gives an app only part of the device's memory: about 6 GB on a 12 GB iPhone. A model needs its download size plus room for the task. The library marks each model **Fits**, **Tight fit** or **Too big**, and the app checks again before loading one.",
                "One model is in memory at a time. **Free Memory** (in the model's menu in the list) unloads it.",
            ]),
            Section(heading: "Speed", paragraphs: [
                "Each step of a task only reads what's new since the last step, so later steps start quickly. A new task or an edited message makes the model read everything again.",
                "Small models do best with clear, concrete tasks, one at a time.",
            ]),
            Section(heading: "When you leave the app", paragraphs: [
                "iOS doesn't let apps use the GPU in the background, so a reply from an on-device model stops when you switch apps or lock the screen. Tap **Continue** or **Retry** when you're back.",
            ]),
            Section(heading: "Storage and battery", paragraphs: [
                "Models take 1 to 5 GB each and aren't included in backups. Delete them in the library to free space; their tasks stay.",
                "Running a model uses a lot of power and can make the device warm.",
            ]),
        ]),
        HelpTopic(title: "Models on a Server", icon: "wifi", sections: [
            Section(heading: "", paragraphs: [
                "A project can use a model on a server instead: OpenAI, Anthropic, or any OpenAI-compatible server on your network. Larger models follow instructions better and work faster.",
                "Tap **Add Server…**, type its address, for example 192.168.1.20:8000/v1, or choose OpenAI or Anthropic and enter your API key.",
            ]),
            Section(heading: "Same network", paragraphs: [
                "Your iPhone or iPad must be on the same Wi-Fi network as the computer that runs the server, or connected to it through a VPN such as Tailscale.",
                "Servers usually listen only on their own computer at first. Start yours so it listens on the network; most have a host option for this, such as 0.0.0.0.",
            ]),
            Section(heading: "Still not found?", paragraphs: [
                "• Allow incoming connections in the computer's firewall.",
                "• Check Settings → Privacy & Security → Local Network → Local Agent Shell is on.",
                "• Use **Test Connection** in the server's settings; each step says what went wrong.",
            ]),
        ]),
        HelpTopic(title: "Working with Tasks", icon: "checklist", sections: [
            Section(heading: "", paragraphs: [
                "Replies stream in as they're written. Each tool call shows as a row: tap it to see what the agent sent and what came back.",
                "While the agent works, you can type a message for its next step. Tap stop to end the task's current run.",
                "Long-press a message for **Copy**, **Select Text**, **Share**, **Edit**, **Regenerate** and more. Editing or regenerating keeps the old version: use ‹ › under a message to switch between versions.",
                "Tap **+** to attach files or photos (photos only when the model understands images).",
            ]),
        ]),
        HelpTopic(title: "Settings and Precedence", icon: "slider.horizontal.3", sections: [
            Section(heading: "", paragraphs: [
                "Sampling (temperature, top-p…) and an extra system prompt can be set for **this task**, for **this project**, or for the **server**. The first level that has a value wins: task, project, then server. Values that aren't set anywhere aren't sent.",
                "The agent's own instructions (how to use the project's Linux and its tools) always come first; a system prompt you set is added after them.",
                "Thinking follows the model's default, which is on for most on-device models: small models need it to plan their steps. Change it in a task's or project's settings.",
            ]),
        ]),
        HelpTopic(title: "Tools and MCP", icon: "wrench.and.screwdriver", sections: [
            Section(heading: "", paragraphs: [
                "MCP servers add more tools (search, APIs…), prompts and resources. Add them in Settings → Tools & MCP, then turn them on for a project in its settings (ⓘ in a task).",
                "iPhone and iPad connect to MCP servers over HTTP. Servers that only run as local programs (stdio) need an HTTP bridge.",
                "Type / in the message box for MCP prompts and @ for resources.",
            ]),
        ]),
        HelpTopic(title: "Keyboard Shortcuts", icon: "keyboard", sections: [
            Section(heading: "With a keyboard on iPad", paragraphs: [
                "Hold ⌘ to see all shortcuts.",
                "⌘N new task · ⌘F search · ⌘. stop · ⌘R regenerate · ⌘E edit last message · ⌥⌘I task settings · ⌘, settings.",
                "Return sends and ⇧Return starts a new line (change it in Settings → Chat).",
            ]),
        ]),
        HelpTopic(title: "Data and Privacy", icon: "lock", sections: [
            Section(heading: "", paragraphs: [
                "Projects, tasks, servers and settings are stored on this device. API keys and MCP tokens are kept in the Keychain.",
                "Local Agent Shell has no analytics. With a model on this device, nothing leaves the device unless the agent downloads something (packages, web pages). With a server model, your tasks go to that server.",
                "Deleted tasks stay in Recently Deleted for the number of days set in Settings → General.",
            ]),
        ]),
    ]
}

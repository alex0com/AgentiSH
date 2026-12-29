# Local Agent Shell Privacy Policy

_Last updated: December 27, 2026_

Local Agent Shell is an app that runs an AI agent on your iPhone or iPad. This policy explains what
happens to your data.

## What we collect

**Nothing.** Local Agent Shell has no accounts, no analytics, no tracking and no advertising. The
developer does not receive your projects, tasks, files, messages or usage data.

## What stays on your device

- Your projects and their files (in Files → LocalAgent → Projects)
- Your tasks (conversations with the agent) and settings
- Downloaded models and the app's Linux environment
- API keys you enter for servers, stored in the iOS Keychain

Deleting the app deletes all of this.

## When the app uses the network

Local Agent Shell only connects to the internet when you, or the agent working on your request, need it:

- **Model downloads** from Hugging Face, when you download an on-device model.
- **Linux distributions**, when a project's Linux is set up: the list of releases and the
  distribution's files from its own servers (images.linuxcontainers.org, the distribution's
  mirrors, or a container registry such as Docker Hub), and its kernel packages if you choose the
  Distribution kernel.
- **Linux packages** from the distribution's package mirrors, when the agent or you install
  software.
- **Web pages** the agent fetches for a task (`fetch_url`, or commands like `curl` and `wget`).
- **Model servers you add** (for example OpenAI, Anthropic, or a server on your network): when a
  project uses a server model, its tasks are sent to that server under that provider's own
  privacy policy.
- **MCP servers you add**, when a project uses their tools.

With a model on the device and no internet access needed for the task, nothing leaves your
device.

## Children

Local Agent Shell is not directed at children under 13.

## Contact

Questions about this policy: open an issue at https://github.com/alex0com/LocalAgentShell/issues.

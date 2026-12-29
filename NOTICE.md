# Notices

Local Agent Shell is free software: you can redistribute it and/or modify it under the terms of the GNU
General Public License as published by the Free Software Foundation, version 3 (see
[LICENSE](LICENSE)). It includes SwiptermKit, which is licensed under the GPLv3, so Local Agent Shell as a
whole is distributed under the GPLv3. Anyone who receives the app must be able to get its complete
source code.

SwiptermKit's license adds one term (allowed by section 7 of the GPLv3): no derivative work may use
the name "Swipterm" or imply association with it without consent. Local Agent Shell doesn't use the name in
its interface; it appears only in these notices.

## SwiptermKit and the App Store

SwiptermKit's license has no exception for the conflict between the GPL and Apple's App Store
terms. Ask its author (nekohasekai, https://sekai.icu/about/) before distributing Local Agent Shell
through the App Store or TestFlight.

## Origins

- The app, its chat engine and its on-device models come from GUeeeChat (MIT), by the same author.
- The agent's runtime boundary, output capping and test helpers come from harness (by the same
  author).
- SwiptermKit (https://github.com/swipt-automation/SwiptermKit, GPLv3, copyright nekohasekai) runs
  each project's Linux: a user-space ARM64 emulator, a Linux kernel compiled into the app, root
  image building and a guest agent. It's a SwiftPM dependency with prebuilt frameworks built from
  its source.
- Parts of `Packages/AgentLinux` are adapted from Swipterm (https://github.com/swipt-automation/Swipterm,
  GPLv3, copyright nekohasekai): the distribution catalog, kernel installation, root preparation,
  the setup script and the download command. Each adapted file says so at the top.
- Linux distributions are downloaded from their own servers when a project is set up; their
  packages carry their own licenses.

## Third-party packages

| Package | License |
|---|---|
| SwiptermKit | GPL 3.0 |
| Swipterm (adapted code in AgentLinux) | GPL 3.0 |
| Linux kernel (built-in kernel) | GPL 2.0 |
| sing, sing-tun (SwiptermKit's network stack) | GPL 3.0 |
| XZ Utils, Zstandard (in SwiptermKit) | 0BSD, BSD 3-Clause |
| Go runtime and x/ packages (in SwiptermKit) | BSD 3-Clause |
| SwiftTerm | MIT |
| GRDB.swift | MIT |
| swift-markdown, swift-cmark | Apache 2.0, BSD 2-Clause |
| MCP Swift SDK | MIT / Apache 2.0 |
| swift-jinja | Apache 2.0 |
| SwiftMath | MIT |
| swift-log, swift-nio | Apache 2.0 |
| mlx-swift-lm, mlx-swift | MIT |
| swift-huggingface, swift-transformers | Apache 2.0 |

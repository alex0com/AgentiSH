# Notices

agentios is free software: you can redistribute it and/or modify it under the terms of the GNU
General Public License as published by the Free Software Foundation, version 3 (see
[LICENSE](LICENSE)). It includes iSH, which is licensed under the GPLv3, so agentios as a whole is
distributed under the GPLv3. Anyone who receives the app must be able to get its complete source
code.

## iSH and the App Store

iSH's developers have committed not to pursue license violations that result solely from the
conflict between the GPL and Apple's App Store terms, as long as the GPL is complied with in all
other respects. Their statement is in [Vendor/ish/LICENSE.IOS](Vendor/ish/LICENSE.IOS) and applies
to agentios's use of iSH.

## Origins

- The app, its chat engine and its on-device models come from GUeeeChat (MIT), by the same author.
- The agent's runtime boundary, output capping and test helpers come from harness (by the same
  author).
- iSH (https://github.com/ish-app/ish, GPLv3) is included as a git submodule in `Vendor/ish`.
  agentios's bridge to it (`ISHKit/Bridge`) follows iSH's `app/AppDelegate.m`, `app/Terminal.m`,
  `app/TerminalViewController.m` and `kernel/init.c`.
- The Alpine Linux root filesystem is the one iSH ships (downloaded at build time); its packages
  carry their own licenses.

## Third-party packages

| Package | License |
|---|---|
| iSH | GPL 3.0 |
| libarchive (built from iSH's submodule) | BSD 2-Clause |
| SwiftTerm | MIT |
| GRDB.swift | MIT |
| swift-markdown, swift-cmark | Apache 2.0, BSD 2-Clause |
| MCP Swift SDK | MIT / Apache 2.0 |
| swift-jinja | Apache 2.0 |
| SwiftMath | MIT |
| swift-log, swift-nio | Apache 2.0 |
| mlx-swift-lm, mlx-swift | MIT |
| swift-huggingface, swift-transformers | Apache 2.0 |

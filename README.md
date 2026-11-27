# Siftr

Native macOS menu-bar search utility built with C and Objective-C. Siftr indexes your files in the background and lives quietly in your menu bar.

## Features

- **Native Performance:** Core indexing, crawling, and search engine written in pure C (`index.c`, `crawler.c`, `search.c`) with a native Cocoa UI (`main.m`).
- **Menu-Bar First:** Runs unobtrusively from the macOS menu bar without cluttering your Dock or `Cmd+Tab` switcher.
- **Zero Dependencies:** Compiles directly against native macOS frameworks (`Cocoa`, `Carbon`, `QuartzCore`, `ApplicationServices`, `ServiceManagement`).

## Requirements

- macOS 11.0 (Big Sur) or later
- Xcode Command Line Tools (`clang` and `make`)

## Installation

1. **Clone the repository:**
   ```bash
   git clone https://github.com
   cd siftr
   ```

2. **Build and install to `/Applications`:**
   ```bash
   make install
   ```
   This compiles the binary, packages `Siftr.app`, signs it locally, copies it to `/Applications/Siftr.app`, and launches it.

### Other Make Commands

| Command | Description |
| :--- | :--- |
| `make` | Compiles the standalone binary to `build/siftr` |
| `make app` | Builds and ad-hoc signs `build/Siftr.app` |
| `make run` | Compiles and runs the binary directly in the terminal |
| `make clean` | Removes all build artifacts (`build/`) |

## Project Structure

```text
├── include/
│   └── siftr.h        # Shared structs, constants, and function declarations
├── src/
│   ├── crawler.c      # Filesystem traversal and directory scanning
│   ├── index.c        # In-memory / persistent file index management
│   ├── search.c       # Query matching and ranking logic
│   └── main.m         # macOS menu-bar UI, global hotkeys, and app lifecycle
├── Info.plist         # macOS bundle configuration (LSUIElement / agent app)
└── Makefile           # Build, bundle, code-signing, and install scripts
```

## Permissions

On first launch, macOS may prompt you to grant **Full Disk Access** or **Accessibility** permissions (depending on the directories you index and global shortcut usage) via **System Settings > Privacy & Security**.

## License

MIT

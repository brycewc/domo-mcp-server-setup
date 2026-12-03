# Domo MCP server setup

Adds every Domo MCP toolkit on your Domo instance to your AI tools in one step. You give it your instance name,
sign in to Domo once, pick toolkits from a list, and it adds them to your MCP settings.
Nothing already in your settings is changed or removed.

Works on macOS and Windows with nothing to install. Supported clients:

| Client | What gets updated |
| --- | --- |
| GitHub Copilot in VS Code (default) | Your VS Code user `mcp.json` |
| GitHub Copilot CLI and GitHub Copilot desktop app (default) | `~/.copilot/mcp-config.json`, which both share |
| Claude Code | User-scope MCP servers, added with `claude mcp add` |
| Antigravity | `~/.gemini/config/mcp_config.json` |

## Run it

**macOS** (Terminal):

```bash
curl -fsSL https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.sh | bash
```

**Windows** (PowerShell):

```powershell
irm https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.ps1 | iex
```

The script asks for your Domo instance (for example `acme` or `acme.domo.com`), then which AI client to set up.
Press Enter to set up GitHub Copilot (VS Code, GitHub Copilot CLI, and GitHub Copilot desktop app), or type the
numbers of the clients you use. It then opens your browser so you can sign in to Domo. After that it lists the
toolkits your instance offers, with all of them selected. Type numbers to turn toolkits on or off, then press Enter.

### Options

Pass options to choose other clients or skip the questions:

```bash
# macOS
curl -fsSL https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.sh | bash -s -- acme --client claude-code
```

```powershell
# Windows
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.ps1))) -Instance acme -Client claude-code
```

| macOS | Windows | What it does |
| --- | --- | --- |
| `acme` (first argument) | `-Instance acme` | The Domo instance |
| `--client NAME` | `-Client NAME` | Which client to set up: `copilot` (VS Code, GitHub Copilot CLI, and GitHub Copilot desktop app, the default), `vscode`, `copilot-cli`, `claude-code`, `antigravity`. Repeat it or separate names with commas to set up several. Skips the client question |
| `--all` | `-All` | Add every toolkit without showing the list |
| `--basic` | `-Basic` | Set up only the basic Domo MCP server, which every instance has. Skips the Domo sign-in and toolkit discovery |
| `--include-custom` | `-IncludeCustom` | Also list your instance's custom toolkits (not selected by default) |
| `--dry-run` | `-DryRun` | Show what would change, without changing anything |
| `--remove` | `-Remove` | Remove this instance's servers that the script added |

## After it runs: sign in to each server

Each Domo toolkit is its own MCP server, and your AI tool signs in to each one the first time it connects. You're
already signed in to Domo in your browser, so each one usually takes a single click to approve.

- **VS Code:** open **Chat** in the sidebar, enter `/mcp`, then click the **Authenticate** button.
- **GitHub Copilot CLI:** in the terminal, enter `copilot` to start the CLI, then enter `/mcp`. Arrow through each
  MCP server, press **Enter**, then **Authenticate (5)**.
- **GitHub Copilot desktop app:** open **Customize** > **Installed** in the desktop app, then click **Sign In** next to each
  server.
- **Claude Code:** the script offers to sign you in to every new server right away. To do it later, run
  `claude mcp login <server-name>`, or use `/mcp` inside Claude Code.
- **Antigravity:** open **Customizations** > **MCP Servers** and choose **Authenticate** on each `domo-*` server.

## How it keeps your settings safe

- It only adds servers. A server whose name is already taken, or whose URL is already set up under another name, is
  skipped and reported.
- Before changing a file, it saves a copy next to it named `<file>.bak-<date>-<time>`.
- Running it again adds only what's missing.
- `--remove` deletes only servers whose name follows the script's pattern (`domo-<toolkit>-<instance>`) and that
  point at that instance.
- VS Code allows comments in `mcp.json`. If your file has comments, they aren't kept in the updated file; the
  backup still has them.

Server names follow the pattern `domo-<toolkit>-<instance>`, such as `domo-cards-acme`. The main Domo MCP server is
`domo-basic-<instance>`.

## How it finds your toolkits

The script signs in with the same OAuth flow your AI tools use, then reads your instance's AI Library and asks each
Domo-provided toolkit for its tool list. Only toolkits that answer, and that your Domo user can use, are offered.
Your sign-in is used only while the script runs and is never saved. Once it has the toolkit list, the script signs
out and deletes the temporary sign-in client it registered with Domo.

## Troubleshooting

- **"No MCP toolkits on … answered" or "Could not read the AI Library":** your Domo role needs the **Use AI
  Services**, **Use AI Chat**, and **Use MCP** grants. Ask your Domo admin.
- **The browser doesn't open:** copy the sign-in link the script prints into your browser. The script waits up to 5
  minutes.
- **Windows says running scripts is disabled:** the `irm … | iex` command above works under the default
  policy. If you downloaded `setup.ps1` instead, run
  `powershell -ExecutionPolicy Bypass -File .\setup.ps1`.
- **Claude Code was skipped:** the `claude` command wasn't found. Install Claude Code, then run the script again with
  `--client claude-code`.

## Development

`setup.sh` (bash 3.2, as shipped with macOS) and `setup.ps1` (Windows PowerShell 5.1 and PowerShell 7) do the same
work and produce the same files. `setup.sh` does its JSON work in JavaScript for Automation (`osascript`), so it needs
no `jq` or Python. `toolkits.json` holds naming rules and toolkits the AI Library doesn't list. Both scripts read it
from this repo at run time. Notes on Domo's OAuth and MCP behavior are in [docs/oauth-notes.md](docs/oauth-notes.md).

Both test suites run the same fixtures in `test/fixtures`:

```bash
bash test/run-tests.sh          # macOS
```

```powershell
./test/run-tests.ps1            # Windows PowerShell or PowerShell 7
```

CI runs ShellCheck and the bash tests on macOS, and the PowerShell tests (5.1 and 7) plus PSScriptAnalyzer on
Windows.

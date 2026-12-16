# Domo MCP server setup

Adds your Domo instance's MCP toolkits to your AI tools in one step, grouped into a few MCP servers. You give it
your instance name, sign in to Domo once, pick the servers you want from a list, and it adds them to your MCP
settings. Nothing already in your settings is changed or removed, except single-toolkit servers the script added
that a new group server replaces (see [How it keeps your settings safe](#how-it-keeps-your-settings-safe)).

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
servers below, showing the toolkits each one includes on your instance. Type numbers to turn servers on or off,
then press Enter.

| Server | Toolkits | Selected by default |
| --- | --- | --- |
| Basic | `domo` | Yes |
| Admin | `user_admin_toolkit` | No |
| Automation | `code_engine_toolkit`, `hopper_queues_toolkit`, `odyssey_workflow_toolkit` | Yes |
| Content | `alerts_toolkit`, `app_studio_builder_toolkit`, `full_card_toolkit`, `embed_toolkit`, `meta_agent_toolkit`, `report_toolkit`, `sandbox_toolkit`, `workspaces_toolkit` | Yes |
| Data | `appdb_toolkit`, `dataset_toolkit`, `magic_etl_toolkit` | Yes |

Each toolkit is in only one server, so your AI tool never loads the same tools twice. A toolkit your instance
doesn't have, or that your Domo user can't use, is left out of its server. A server with none of its toolkits
available isn't offered.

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
| `--all` | `-All` | Add every server in the list, Admin included, without showing the list |
| `--basic` | `-Basic` | Set up only the basic Domo MCP server, which every instance has. Skips the Domo sign-in and toolkit discovery |
| `--include-custom` | `-IncludeCustom` | Also list each of your instance's custom toolkits as its own server (not selected by default) |
| `--toolkits LIST` | `-Toolkits LIST` | Set up only what the list names, without showing the list of servers. See [Choosing toolkits](#choosing-toolkits) |
| `--dry-run` | `-DryRun` | Show what would change, without changing anything |
| `--remove` | `-Remove` | Remove this instance's servers that the script added |

### Choosing toolkits

`--toolkits` (`-Toolkits` on Windows) takes a comma-separated list, and you can repeat it. Each value is one of:

- A server name from the table above (`basic`, `admin`, `automation`, `content`, `data`). You get that server with
  all of its toolkits that your instance has.
- A toolkit ID, either built-in (such as `dataset_toolkit`) or a custom toolkit's UUID. Each one gets a server of its
  own: `domo-dataset-acme` for `dataset_toolkit`, or the custom toolkit's name for a custom one.

```bash
# macOS
curl -fsSL https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.sh | bash -s -- acme --toolkits data,full_card_toolkit,5b9c592e-4da2-462c-9c0d-70f424978132
```

```powershell
# Windows
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/brycewc/domo-mcp-server-setup/main/setup.ps1))) -Instance acme -Toolkits data,full_card_toolkit,5b9c592e-4da2-462c-9c0d-70f424978132
```

The script still signs you in and checks each value. A value it can't find, or that gives your Domo user no tools,
is reported and left out. It also keeps the same tools from loading twice:

- A toolkit that's in a server you also listed (`data,dataset_toolkit`) is left out, since that server has it.
- A toolkit that a server you already set up has (for example `dataset_toolkit` when `domo-data-acme` is there) is
  skipped for that client.
- When you add a server and one of its toolkits already has a server of its own that the script added, such as
  `domo-dataset-acme` before you add `data`, that single-toolkit server is removed. Other servers that repeat some
  of its toolkits are kept and reported.

`--toolkits` can't be combined with `--basic`, `--all`, or `--remove`.

## After it runs: sign in to each server

Your AI tool signs in to each Domo server the first time it connects. You're already signed in to Domo in your
browser, so each one usually takes a single click to approve.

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
  skipped and reported. The one exception: when it adds a server such as `domo-data-acme`, it removes the
  single-toolkit servers it added earlier with `--toolkits` for that server's toolkits, such as `domo-dataset-acme`,
  so those tools don't load twice.
- Before changing a file, it saves a copy next to it named `<file>.bak-<date>-<time>`.
- Running it again adds only what's missing. If an earlier version of the script added one server per toolkit, run
  it with `--remove` first, then again without it, so the old servers don't duplicate the grouped ones.
- `--remove` deletes only servers whose name follows the script's pattern (`domo-<server>-<instance>`) and that
  point at that instance. That includes the one-server-per-toolkit entries earlier versions added.
- VS Code allows comments in `mcp.json`. If your file has comments, they aren't kept in the updated file; the
  backup still has them.

Server names follow the pattern `domo-<server>-<instance>`, such as `domo-content-acme`. The main Domo MCP server
is `domo-basic-<instance>`. A grouped server's URL lists its toolkits, for example
`https://acme.domo.com/mcp/toolkits?toolkitIds=appdb_toolkit,dataset_toolkit,magic_etl_toolkit`.

## How it finds your toolkits

The script signs in with the same OAuth flow your AI tools use, then reads your instance's AI Library and asks each
toolkit in the groups for its tool list. Only toolkits that answer, and that your Domo user can use, go into a
server's URL.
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
no `jq` or Python. `toolkits.json` defines the servers: the basic server's toolkit IDs, then each group's name,
label, toolkit IDs, and whether it is selected by default (`"selected": false` to leave it off). Both scripts read it
from this repo at run time, so changing a group needs no script change. Notes on Domo's OAuth and MCP behavior are in [docs/oauth-notes.md](docs/oauth-notes.md).

Both test suites run the same fixtures in `test/fixtures`:

```bash
bash test/run-tests.sh          # macOS
```

```powershell
./test/run-tests.ps1            # Windows PowerShell or PowerShell 7
```

CI runs ShellCheck and the bash tests on macOS, and the PowerShell tests (5.1 and 7) plus PSScriptAnalyzer on
Windows.

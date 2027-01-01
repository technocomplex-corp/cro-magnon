# Design: a light Orca Server image, agents, git accounts and MCP à la carte

Design for cro-magnon#145. It changes the `dev` component's image
([`images/orca`](../images/orca/)) and its console, described today in
[Dev in the cluster](dev.md).

**Validated by the owner (2027-01-01)**, with one change on the agents: they never update by
themselves; each one is installed on demand at the version the user chooses and updated when the
user asks (no agent is in the image, as proposed). Its choices are therefore **Decided** (owner,
2027-01-01), in particular:

- the image pins Orca's version, and Orca's auto-updater does not move it
  ([Orca's own updates](#orcas-own-updates));
- the agents' automatic updates are off; the console offers *Update* per agent, with the installed
  and the latest version ([versions and updates](#versions-and-updates)).

The implementation issues are [listed below](#implementation-issues).

Checked on 2027-01-01 against Orca **v1.4.329** (released 2026-12-31), by running its official Orca
Server tarball ([how it was tested](#how-it-was-tested)), and against Orca's documentation
(`docs/site/content/docs` in stablyai/orca).

## In short

**Decisions** (the recommendations, validated by the owner on 2027-01-01)

1. **Image**: build it on Orca's official **Orca Server** tarball (`orca-server-linux-x64.tar.gz`,
   pinned by version and SHA-256 as today) instead of the desktop AppImage. It keeps git, SSH, the
   console and a few system packages, and drops the AppImage, the desktop libraries, Xvfb, Claude
   Code, gh and tea. About **0.45 GB** instead of about **2 GB**. A second image built from the same
   Dockerfile adds the C toolchain for the factory's Dev, which builds code.
   **Orca's version is the image's** (**Decided**, owner, 2027-01-01): the server's automatic
   updates are turned off (nobody clicks *Update* for the server by hand), and an Orca upgrade is a
   new image.
2. **No browser client**: the runtime's public Ingress goes away. The desktop app and Orca Mobile
   pair on the LAN or VPN, as the owner already does. The preview stays.
3. **Agents**: none in the image. The console installs, updates and removes the five agents
   (Claude Code, Codex, OpenCode, Gemini CLI, Mistral Vibe) on the home volume, with their official
   installers, and shows each one's installed and latest version. **Decided** (owner, 2027-01-01):
   no agent updates by itself; each stays at the version installed (the latest by default, or one
   the user picks) until the user clicks *Update*. The desktop app signs the agents in (a link and
   a code for Claude Code and Codex); its own *Set up* and *Update* for agents are not used, since
   they install from the latest channel ([versions and updates](#versions-and-updates)).
4. **Git accounts**: the forges' own CLIs sign in (gh and glab with a link and a code; Gitea and
   Forgejo with a token), and one small credential helper from the image picks the account per
   repository from rules the console writes (host, organization or repository prefix). Git
   Credential Manager is not recommended here.
5. **MCP servers**: in Orca's own settings (*Settings → MCP servers*, from the desktop app). Not
   in the console. The factory's agent gateway stays the way to the factory's own MCP servers.
6. **Console**: four pages: pairing (with the right port), agents, git accounts and forge CLIs,
   and the SSH key and versions. Still behind Cloudflare Access.

**What changes for the owner**

- No more `orca.<domain>` page in a browser: use the desktop app or Orca Mobile (the terminal bug
  of cro-magnon#144 goes away with the browser client).
- Pairing links from the console work the first time (today they carry the wrong port).
- The first time, install the agents you want from the console (the latest version, or one you
  pick); sign them in from the desktop app. They stay at that version until you click *Update* for
  one of them in the console, which shows the installed and the latest version.
- Orca on the server changes version only with a new image. The desktop app keeps updating itself;
  when it says the server needs an update, the upgrade is the image's
  ([Orca's own updates](#orcas-own-updates)).
- Git accounts (GitHub, GitLab, Gitea or Forgejo, bots included) are added and removed from the
  console, with a link and a code where the forge allows it.
- MCP servers are added once in the desktop app, with the server selected, and every agent there
  gets them.
- Orca's built-in browser panes no longer run on the server (the Orca Server package has none);
  web apps are still seen through the preview.

## Contents

- [Base image](#base-image)
- [Browser client and pairing](#browser-client-and-pairing)
- [Agents](#agents)
- [Git accounts](#git-accounts)
- [Where secrets are stored](#where-secrets-are-stored)
- [MCP servers](#mcp-servers)
- [Console](#console)
- [Migration from today's image](#migration-from-todays-image)
- [Implementation issues](#implementation-issues)
- [How it was tested](#how-it-was-tested)

## Base image

### What Orca Server is

Each Orca release publishes, next to the desktop packages, the server alone for Linux x64 and
arm64: `orca-server-linux-<arch>.tar.gz`, its checksums in `orca-server-sha256sums.txt`, and an
installer, `install-orca-server.sh`. The tarball holds Orca's own Node server (orcad), the Node
runtime it needs, and the `orca-ide` command; no Electron, no Chromium, no GTK or X11 (checked: no
binary in it links a desktop library). It needs glibc 2.28 or newer and no root.

Today's image already runs orcad, not Electron: the AppImage's `serve` starts orcad from artifacts
it unpacks into the home (`~/.config/orca/orcad-artifacts`). The AppImage's 790 MB mostly carry
what the server does not use.

### Options

| Option | What it is | For | Against |
| --- | --- | --- | --- |
| **A. Orca Server tarball** (decided) | Download the tarball in the Dockerfile, check it against its SHA-256, unpack it into `/opt/orca-server` | Smallest; exactly what Orca supports for headless servers and containers; one file to pin, as today | No browser panes on the server (see below) |
| B. `install-orca-server.sh` | Run Orca's installer in the Dockerfile | Orca's own steps | It installs into the user's home (`~/.local/share/orca-server`), which the home volume hides at run time; it downloads the checksum next to the archive rather than pinning it |
| C. Keep the AppImage | Today's image | Browser panes, the browser client | About 2 GB, the desktop libraries, Xvfb, Chromium without its sandbox |

**Decided: A**, pinned as Orca's documentation advises for a pinned release: the version
and the SHA-256 of each architecture's tarball in the Dockerfile (taken from that release's
`orca-server-sha256sums.txt`), the build failing on a mismatch or a missing checksum, as today.
`bump.sh orca` reads the new release's `orca-server-sha256sums.txt` instead of the AppImage's asset
digests.

### What the image contains

| Part | Why |
| --- | --- |
| Ubuntu 24.04, pinned by digest (Renovate) | As today; on Orca's supported list |
| Orca Server, `/opt/orca-server`, `orca-ide` on the `PATH` | The runtime (`orca-ide serve`) and its command |
| git, openssh-client, ca-certificates, curl, xz-utils, unzip | Git, and what the agents' official installers need (they download with curl and unpack archives) |
| python3 | The console (standard library only, as today), and Mistral Vibe's installer bootstraps its own Python |
| bash, less, procps, jq | A usable terminal |
| The console, the entrypoint, the health check, `orca-pair`, the git credential helpers | As today, updated ([console](#console), [git](#git-accounts)) |

Nothing specific to one installation is baked in (no host, no account, no key), so anyone can use
the image as is: the instance gives its addresses and secrets through the environment, as today.

**Removed**: the AppImage and its extraction stage (and FUSE-free `unsquashfs`); the desktop
libraries (GTK, NSS, ATK, Mesa, X11, CUPS, ALSA), Xvfb and `LIBGL_ALWAYS_SOFTWARE`; Chromium's
settings (`ORCA_NO_SANDBOX`, the pod's `shmSize`); Claude Code, gh and tea, with their pins,
`DISABLE_UPDATES` and `DISABLE_AUTOUPDATER` (the latter moves to the chart, with
`OPENCODE_DISABLE_AUTOUPDATE`: [versions and updates](#versions-and-updates)); the browser client's
Ingress and `ORCA_PUBLIC_ADDRESS`.

**The factory's variant**: Dev builds code, and Rust, native npm and pip modules need a C compiler,
which cannot be installed at run time (no root). The same Dockerfile gets a second target,
`orca-dev`, that adds `build-essential` and `zlib1g-dev` to the light one. The factory publishes
both; the instance's `dev/values.yaml` names `orca-dev` for Dev.

### Size

| | Today | Light image | `orca-dev` |
| --- | --- | --- | --- |
| Orca | AppImage unpacked, 790 MB | Orca Server, 196 MB (75 MB compressed) | 196 MB |
| Agents and CLIs | Claude Code 384 MB, gh 40 MB, tea 28 MB | none | none |
| System packages | about 1.2 GB (desktop libraries, Mesa and LLVM, Xvfb, compilers) | about 150 MB | about 450 MB |
| **Total, unpacked** | **about 2 GB** | **about 0.45 GB** | **about 0.75 GB** |

Measured on today's image and on the v1.4.329 tarball; the light image's system packages are an
estimate, the smoke test prints the real size.

### Orca's own updates

**Decided** (owner, 2027-01-01): the image pins Orca's version (version and SHA-256, as today), and
Orca's auto-updater does not move it. An Orca upgrade is a new image.

**What Orca Server does by default**: it updates itself. It downloads a new release into
`.orca-remote/` in its data directory (on the home volume) and restarts on it once nothing runs
there, whatever the image's version. Its documentation ties this to `--supervise`, but on v1.4.329
the plain `orca-ide serve` reports the same: `installMode: supervised-headless-serve`,
`automatic: true` (tested). Leaving out `--supervise` is therefore not enough.

**The supported switch**: a setting of the server, `serverAutomaticUpdates`, which the desktop app
shows as **Update <server> automatically** (*Settings → General → Updates*, with the server
selected; Orca Mobile has it in *Edit computer*). Off, the server stops installing updates by itself
(its update schedule installs only while the setting is on). Tested on v1.4.329: it is on by
default, set off it is saved in the server's profile on the home volume, and it is still off after
the server restarts. There is no command-line flag or environment variable for it, and Orca's
managed policy (`/etc/orca/managed-policy.json`) has no update key.

**The design, then**:

- `orca-ide serve` without `--supervise` (Kubernetes restarts the container), as today.
- *Update <server> automatically* off, once, from the desktop app; it stays off across restarts and
  new images (it lives in the home). The migration, a restore and a new installation check it.
- **A short window remains**: a server that starts on a home without the setting (the migration,
  a new installation, a restore onto an empty volume) has automatic updates on until someone turns
  them off, and Orca has no supported way to set it before the first start (v1.4.329 has the setting,
  v1.4.327 does not, so today's v1.4.313 cannot be set in advance).
  Turn it off right after the first start. An update that got in during that window shows as a
  `.orca-remote/` directory and a running version newer than the image's (below); the next image
  with a newer Orca replaces it. Seeding the setting in the profile from the entrypoint would close
  the window but is not a supported interface: not done, as the owner asked.
- **Which version runs**: read it from the running server, not from `orca-ide --version` (which is
  the image's copy on the `PATH`, even when the server booted a newer copy from `.orca-remote/`):
  the server's row in the desktop app's *Settings → Remote hosts*, or the console's *This server*
  page, which asks the running server. `~/.config/orca/.orca-remote/` should not exist.
- An Orca upgrade goes through the existing flow: `images/orca/bump.sh orca` in a pull request, the
  next factory release publishes the image, the instance moves to its tag.
- What the setting does not block: a person choosing **Update** for the server by hand in the
  desktop app or in Orca Mobile (in their *Updates*). Don't: such an update lives in `.orca-remote/`
  and stays ahead of the image until an image with a newer Orca replaces it (Orca boots a base
  install strictly newer than its `.orca-remote/` copy, and ignores an equal or older one).

**The desktop app and the server at different versions**: the desktop app updates itself (its own
*Settings → General → Updates*, *Install* by default), so it is usually newer than the pinned
server. They speak a versioned protocol: within what the server supports, everything works; a
feature the server is too old for says so where it is used ("Update Orca on <server> to …"), and
when the gap is too wide the server's row in *Settings → Remote hosts* reports an incompatible
protocol version and the desktop cannot use it. Orca documents no supported gap. The desktop app
also lists the server's update in its updates pill: ignore it.

**How the owner upgrades both**: keep the desktop app on automatic updates; bump the image when the
desktop starts asking for a newer server, or on a regular rhythm (for example with each factory
release), so the gap stays small. If the server is ever reported incompatible: bump the image first
(`bump.sh orca` to the desktop's version), then reconnect. For a long freeze, set the desktop app to
*Check* instead of *Install*, and update it right after the image.

### Machine ID and saved credentials

Orca Server seals the credentials it saves (integrations, MCP sign-ins) with a key kept in its data
directory, **mixed with `/etc/machine-id`** (tested: its log says so, and today's runtime wrote the
same). Today's image carries an `/etc/machine-id` written when the image was built: an image built
again can carry another one, and Orca then refuses its saved credentials ("its key is bound to a
different machine ID") until they are entered again.

**Decided**: `/etc/machine-id` in the image is a link to a file on the home volume,
`<home>/.config/orca-machine-id`, which the entrypoint writes once (a random ID) if it is missing.
`<home>` is the image's home (its `ORCA_HOME`, which `/etc/passwd` names); the chart's `home.path`
must already be the same. The ID then follows the home, not the image. The migration copies
today's value there before the first start, so nothing is lost.

## Browser client and pairing

### The browser client goes

The Orca Server package has no web client: `orca-ide pair` returns `webClientUrl: null` (tested),
and Orca's documentation says a server-only install "has no browser panes, dictation or paired web
client". The runtime's Ingress (`ingress.hosts.runtime`), `runtime.publicAddress`, the console's
*Browser* link and `orca-pair --public` go away. The native clients keep pairing on the LAN or VPN
through the pairing Service, as today. The console's and the preview's Ingresses stay, behind
Cloudflare Access.

**cro-magnon#144** (the browser client's terminal takes no input) becomes moot: there is no
browser client left. It can be closed once the new image is deployed.

**What is lost with it**: Orca's browser panes on the server (a Chromium the server runs and shows
in the client) and dictation on the server. Agents that drive Orca's browser on the server lose it;
web apps an agent runs are still seen through the preview proxy.

### The pairing bug, and its fix

`orca-ide pair --address <host>` without a port writes the **runtime's own port** into the link
(tested: `--address 192.0.2.10` on a runtime listening on 16768 gives `ws://192.0.2.10:16768`; with
`192.0.2.10:30768` or `ws://192.0.2.10:30768`, the port given is kept). Today the entrypoint appends
the pairing Service's port to `ORCA_PAIRING_ADDRESS` (`ORCA_HOST_PORT`), which the runtime and the
terminals it starts inherit, but the console runs in another container and passes the variable as
the chart set it, without a port: its desktop and mobile links carry 6768 instead of the node port.
`orca-pair` in an Orca terminal is right; run through `kubectl exec`, it has the console's problem.

**Fix**: the chart computes the full pairing address once, with the same rule as the entrypoint:
the pairing Service's port (the node port for a `NodePort`) is added only when the address has no
port, is not a URL, and an IPv6 address gets its brackets (`runtime.pairingAddress` may already
carry the port, as its values comment says). The runtime and the console get that same value, and
the console passes it as is to `--address`. The entrypoint keeps its own rule for an address
without a port (`ORCA_HOST_PORT`), for the image run on its own (`docker run`, the smoke test).
A test renders the chart with a `NodePort`, with and without a port in the address, and checks the
console's variable carries the node port once.

## Agents

### What Orca does by itself on a server (tested)

From the desktop app, on a paired server (tested by calling the same methods the desktop calls,
on a running v1.4.329 server; see [how it was tested](#how-it-was-tested)):

| | Claude Code | Codex | OpenCode | Gemini CLI | Mistral Vibe |
| --- | --- | --- | --- | --- | --- |
| **Install** (desktop: *Set up*, which runs the command in a terminal on the server) | Yes: `curl -fsSL https://claude.ai/install.sh \| bash` | Yes: `curl -fsSL https://chatgpt.com/codex/install.sh \| sh` | Yes: `curl -fsSL https://opencode.ai/install \| bash` | Its command is `npm install -g @google/gemini-cli`, which fails: the image has no Node.js | No: Orca has no install command for it |
| Installed, as UID 1000, without root | `~/.local/share/claude`, `~/.local/bin/claude` (312 MB) | `~/.codex/packages`, `~/.local/bin/codex` (493 MB) | `~/.opencode/bin` (263 MB) | with Node.js in the home: `~/.local/lib/node_modules` (123 MB, plus Node.js 233 MB) | `curl -LsSf https://mistral.ai/vibe/install.sh \| bash`: uv, Python 3.14 and Vibe under `~/.local` (571 MB) |
| **Detected** (no restart; Orca reads the login shell's `PATH` and knows `~/.opencode/bin`) | Yes | Yes | Yes (and `opencode2`) | Yes | Yes |
| **Sign in from the desktop** | Yes: a link, then paste the code (*Add account*) | Yes: a link and a device code | In a terminal on the server: `opencode auth login` | In a terminal: `gemini`, then `/auth` | In a terminal: `vibe` (Mistral account or API key) |
| **Updates** | Orca updates it when it is in the home (its check lists it); it refuses one in `/usr/local/bin`: "this account can't write to" it | Orca's check lists it | Not in Orca's check; OpenCode updates itself | Not in Orca's check | Not in Orca's check; `uv tool upgrade mistral-vibe` |

Versions installed during the test: Claude Code 2.1.358, Codex 0.180.0, OpenCode 2.7.0, Gemini
CLI 0.74.1, Mistral Vibe 3.2.10.

Orca also keeps several saved accounts per agent for Claude Code, Codex and OpenCode
(*Settings → AI Provider Accounts*), on the server.

### What is left for the console

- **Gemini CLI**: install Node.js (the current LTS, from nodejs.org, checked against its
  `SHASUMS256.txt`) into `~/.local/share/node`, link `node` and `npm` into `~/.local/bin` (on the
  `PATH`: `gemini` starts with `#!/usr/bin/env node`), then `npm install -g
  @google/gemini-cli@<version>` with the prefix `~/.local`. Node.js is then there for the other
  npm-based agents too.
- **Mistral Vibe**: its official installer (for uv), then `uv tool install mistral-vibe==<version>`.
- **One list**: each of the five agents, installed or not, its installed and latest version, with
  *Install*, *Update* and *Remove*, always at an explicit version
  ([versions and updates](#versions-and-updates)). Removal deletes the agent's program, never its
  login or history unless asked.
- **No sign-in page**: signing in happens in the desktop app (its *Add account* for Claude Code and
  Codex, a terminal on the server for the others). The console shows whether each is signed in.

The console runs the same official installers as Orca, with a version. It runs them itself: its container is the same image, the same user and the same
home as the runtime's. Orca sees a new agent on its next check, without a restart (tested).

### Versions and updates

Who updates Claude Code and Codex today, and how each one is turned off (checked on v1.4.329 and in
the agents' own installers):

| Updater | Claude Code | Codex | How to turn it off |
| --- | --- | --- | --- |
| Orca (*Settings → Agents → Auto-update*, on by default: it installs updates while the agent is idle; its check listed both, tested) | Yes | Yes | Switch it to reminders in the desktop app |
| The agent itself | Claude Code's own auto-updater | The standalone Codex install updates itself only when installed from the `latest` channel (its installer writes `auto-update-version` only then) | Claude Code: `DISABLE_AUTOUPDATER=1` in the runtime's environment (today's image sets it, with `DISABLE_UPDATES=1`); Codex: install a given version (`install.sh --release <version>`) |

Both official installers take a version (`install.sh <version>` for Claude Code, `--release
<version>` for Codex), so a pinned version is possible without a catalog of our own. OpenCode,
Gemini CLI and Mistral Vibe are not in Orca's update check; OpenCode updates itself.

**Decided** (owner, 2027-01-01): **no automatic updates; updates on demand**. No agent is baked
into the image. Each one is installed on the home volume when the user asks, at the version the
user chooses (the latest by default), and stays at that version until the user updates it. Every
automatic updater is turned off:

| Agent | Automatic update turned off by | Installed at a given version with | *Update* runs |
| --- | --- | --- | --- |
| Claude Code | `DISABLE_AUTOUPDATER=1` in the runtime's environment (the chart); Orca's agent auto-update on reminders | `install.sh <version>` | `install.sh <version>` |
| Codex | Installed at a given version: its standalone install updates itself only from the `latest` channel; Orca's agent auto-update on reminders | `install.sh --release <version>` | `install.sh --release <version>` |
| OpenCode | `OPENCODE_DISABLE_AUTOUPDATE=1` in the runtime's environment (the chart) | `install --version <version>` | `install --version <version>` |
| Gemini CLI | `general.enableAutoUpdate: false` in `~/.gemini/settings.json` (the console writes it) | `npm install -g @google/gemini-cli@<version>` | the same |
| Mistral Vibe | **Open**: Vibe 3.x appears only to report a new version (its `enable_auto_update` setting is retired), not verified; the agents issue checks it, and the console shows "not verified" until then | `uv tool install mistral-vibe==<version>` | the same |

**Always an explicit version**: *Install* and *Update* with the default (the latest) first look up
the latest release number, then call the installer with that number (`--release 0.180.0`, never
the `latest` channel or no version): for Codex, only that keeps its own updates off.

Orca's agent auto-update (*Settings → Agents → Auto-update*) is a setting of the desktop app, on by
default: it is switched to reminders by hand on **each paired desktop**, as soon as the console's
agents page is in use, and checked at the migration, a restore and turning Dev on; the agents page
reminds it. `DISABLE_UPDATES` is **not** set: it would also block `claude update` and `claude
install`, which Claude Code's installer runs. Today's image sets it: until the new image, the
console runs the installers with `DISABLE_UPDATES` removed from their environment.

**The console's *Agents* page** lists each agent with its installed version and the latest release
(from the publisher's own source: the installer's version lookup, the npm or PyPI registry, the
GitHub release), and offers *Install* (the latest, or a version typed in), *Update* (to the latest,
or a version typed in) and *Remove*. Nothing runs without a click. Versions are the publishers'
official releases, installed by their official installers, and not pinned by SHA-256 in this
repository (a catalog of checksums for five agents released weekly or daily would need a pull
request each time).

**Orca's own *Update* for an agent**: Orca still shows its reminders (its check covers Claude Code and
Codex). For Claude Code, Orca updates the install in the home (its check said so, tested);
`DISABLE_AUTOUPDATER` is an environment variable, so it still holds afterwards. For Codex, Orca's
update command (read in its code) is Codex's installer without a version, the latest channel, which turns Codex's own automatic
updates back on: update Codex from the console, not from Orca. The desktop app's *Set up* likewise
installs the latest, and Codex from the `latest` channel: install agents from the console.

The forge CLIs (gh, glab, tea) are pinned by version and SHA-256 in a catalog in the image, which
the console installs from ([git](#git-accounts)): they are few and rarely updated.

**In the backup**: the agents are in the home, so the nightly backup holds them (about 2 GB for all
five, deduplicated by restic from one night to the next). Their programs can be left out
(`homeBackup.excludes`: `.local/share/claude/versions`, `.codex/packages`, `.opencode/bin`,
`.local/share/uv`, `.local/share/node`, `.local/lib/node_modules`); a restore then needs the agents
installed again. Kept in the backup, for a restore that works at once. One
exception already applies: the chart leaves every `node_modules` out (`homeBackup.excludes`), which
includes Gemini CLI (`~/.local/lib/node_modules`); after a restore, Gemini CLI is installed again
from the console (or the exclude is narrowed to the projects).

## Git accounts

### The need

Several accounts on several forges (GitHub, GitLab, Gitea or Forgejo), bots with fewer rights
included, added and removed from the console, the account chosen per repository, and the sign-in
done with a link and a code where the forge allows it.

### Sign-in per forge

| Forge | Link and code (device flow) | Otherwise |
| --- | --- | --- |
| GitHub | Yes: `gh auth login` (the default flow shows a one-time code to enter at github.com) | A token (`gh auth login --with-token`) |
| GitLab (gitlab.com and self-managed) | Yes: `glab auth login --device`, GitLab 17.9 or later | A token (`glab auth login --stdin`), or OAuth in a browser on the same machine (`--web`), which a server cannot receive |
| Gitea | Since Gitea 29.0 (released 2026-12-28), the server offers the device flow (RFC 8628) to an OAuth application; tea does not use it (its `--oauth` redirects to a local address), so the console would run it itself | A token; `tea login add --token`, or `--user` and `--password` to create one |
| Forgejo (the factory's forge) | Not verified in Forgejo (Gitea's change is recent); treat it as absent | A token, as for Gitea |

So: GitHub and GitLab with a link and a code, Gitea and Forgejo with a token pasted in the console
(a scoped token, created in the forge's *Settings → Applications*); a Gitea 29 or later can get
the link and the code later, in its own issue. The factory's forge keeps its
token from the secret store, as today (`FORGE_DEV_TOKEN`).

### Options

| Option | What it is | For | Against |
| --- | --- | --- | --- |
| A. Git Credential Manager | Microsoft's credential helper, several accounts per host | One tool for git on GitHub, GitLab, Bitbucket, Azure DevOps | Its OAuth for GitLab and generic hosts (Gitea, Forgejo) redirects to `localhost`, which a headless server cannot receive, so those fall back to tokens; on a headless Linux without a keyring it stores them in plain files or needs `gpg` and `pass`; it does not sign in gh or glab, which Orca's integrations and the agents use: each account would be signed in twice; a .NET program of about 100 MB |
| B. Each forge CLI as git's credential helper | `gh auth setup-git`, `glab auth login --setup-git-credential-helper`, `tea login add --git-credentials` | One sign-in serves git, the CLI and Orca's integration; device flow where the forge has one | Each CLI answers for its host with its active account: no choice per organization or repository |
| **C. B, plus one small helper that routes per repository** (decided) | The forge CLIs sign in and keep the tokens; the image's `orca-git-credential` answers git by picking the account from rules (URL prefix → account) and asking that CLI for that account's token | B's advantages, and the choice per host, organization or repository | One small script to maintain, tested in pull requests like today's `orca-forge-credential` |

**Decided: C.**

- **Rules**: a file on the home volume, `~/.config/orca-git/accounts.json`, written by the console:
  an ordered list of URL prefixes (`https://github.com/`, `https://github.com/acme-bots/`,
  `https://gitlab.example.com/team/repo`) and the account each uses; the longest prefix wins. Git
  sends the path to the helper (`credential.useHttpPath`, set for these hosts only).
- **Tokens**: where each CLI keeps them (`gh auth token --hostname <host> --user <account>` for
  GitHub, which holds several accounts per host); for an account the CLI cannot hold next to another
  on the same host (glab keeps one login per host), the console stores the token itself, in
  `~/.config/orca-git/tokens/<id>`, mode 0600.
- **Commit identity**: the same rules can set the author per prefix (git's
  `includeIf "hasconfig:remote.*.url:<prefix>**"`), so a bot's commits carry the bot's name.
- **SSH**: the generated SSH key stays (GitHub over SSH, as today); the rules apply to HTTPS remotes.
- **The factory's forge**: not on this page: its token from the secret store, given to the forge's
  Service only by the image's `orca-forge-file-credential`, which reads it from the Secret's read-only file
  (Orca removes `ORCA_GITEA_TOKEN` from its terminals, below), never written to the home
  ([dev.md](dev.md#the-forge)).

### Orca's own forge integrations

Orca shows pull requests and checks with its own credentials, separate from git's:

| Forge | What Orca uses (tested on v1.4.329) | In this design |
| --- | --- | --- |
| GitHub | The `gh` login on the server, its active account | gh installed from the console; its active account is the owner's, not a bot's |
| GitLab | The `glab` login (`glab auth status`) or `GITLAB_TOKEN` | glab installed from the console |
| Gitea and Forgejo | `ORCA_GITEA_API_BASE_URL` and `ORCA_GITEA_TOKEN` in the server's environment: **one forge**, read at start | The factory's forge, from the chart, as today; another Gitea or Forgejo works for git and tea, not in Orca's pull request panel |

Orca removes `ORCA_GITEA_TOKEN` from the environment of the terminals and agents it starts (tested:
0 occurrences in a terminal's `env`, the base URL kept), as the current image relies on.

An agent's own `gh` uses the active account. For an agent that must act as a bot on one
repository, Orca's *Project Settings → Secrets & environment* gives that project its own
`GH_TOKEN` (or `GITLAB_TOKEN`) on that host; the console does not need to.

## Where secrets are stored

Everything is on the home volume, readable by the pod's user only (UID 1000), as today:

| What | Where |
| --- | --- |
| Agents' logins | `~/.claude`, `~/.codex`, `~/.local/share/opencode`, `~/.gemini`, `~/.vibe`; Orca's saved accounts under `~/.config/orca` |
| Forge CLIs' logins | `~/.config/gh/hosts.yml`, `~/.config/glab-cli/config.yml`, `~/.config/tea/config.yml` (plain files, mode 0600: there is no keyring in the container) |
| The console's accounts | `~/.config/orca-git/` (rules, and tokens mode 0600) |
| Orca's saved credentials (integrations, MCP sign-ins) | `~/.config/orca`, sealed with a key beside them ([machine ID](#machine-id-and-saved-credentials)) |
| The git SSH key | `~/.ssh` |
| The factory's forge token, the console's Access settings | Kubernetes Secrets from the secret store, never in the home |

**What a backup then holds**: all of the above but the last row. The nightly backup is encrypted
by restic, with a password the owner keeps; anyone with that password and the bucket can read
every login in it. Orca says the same of its own store: "anyone who can read this account's files
on this host, or a backup of them, can unseal them". This is already true today (Claude Code's
and gh's logins, the SSH key); the design adds more logins to the same place and changes nothing
else. A compromised account is revoked at its forge or provider, as today.

## MCP servers

| Option | For | Against |
| --- | --- | --- |
| **A. Orca's own MCP settings** (decided) | One list per host, edited from the desktop app with the server selected; Orca signs in once for every agent; a switch per agent and per workspace; stored in the home (`~/.config/orca/mcp-servers`); imports servers already in an agent's settings (*Move to Orca*) | Edited from the desktop app, not from the console |
| B. The console | A page next to the git accounts | Rebuilds what Orca already does, and Orca would not know those servers (no per-agent switch, no shared sign-in) |

**Decided: A**, and nothing about MCP in the console. Tested: adding a server by its URL
from a client (`mcpServers.add`) stores it on the server and lists it in `orca-ide mcp list`; an
unreachable address is refused when it is added.

**The factory's agent gateway stays** the way to the factory's own MCP servers (Kubernetes,
Grafana, the forge), which hold their own access. Connecting Dev's agents to it is its own work,
already planned ([agent gateway](agent-gateway.md)): the gateway identifies an agent by a
ServiceAccount token, which changes over time, while a header Orca stores for an MCP server is a
fixed value, so that connection needs its own design (for example a local proxy in the pod that
adds the current token). It is out of this design's scope.

## Console

Still one small page, Python standard library only, behind Cloudflare Access, checking the Access
token of every request itself, as today.

| Page | Actions |
| --- | --- |
| **Pairing** | A desktop link and an Orca Mobile QR code, with the pairing Service's port ([the fix](#the-pairing-bug-and-its-fix)); *Replace the unused link*; the paired devices, *Revoke*. No browser link |
| **Agents** | Claude Code, Codex, OpenCode, Gemini CLI, Mistral Vibe: installed or not, installed and latest version, signed in or not; *Install* and *Update* (the latest, or a version typed in), *Remove*; Node.js installed with Gemini CLI; each agent's automatic update off |
| **Git accounts** | The accounts (forge, host, account, bot or not), *Add* (GitHub and GitLab: a link and a code; Gitea and Forgejo: a token), *Remove*; the rules (URL prefix → account, and the commit author); the forge CLIs gh, glab and tea: installed or not, pinned version, *Install*, *Remove* |
| **This server** | The git SSH public key (as today); Orca's version and whether its automatic updates are off |

What moves out of the console: Claude Code's version and its sign-in (both in the *Agents* page or
in the desktop app), the GitHub sign-in page (into *Git accounts*).

## Migration from today's image

In this order, once the new images are published:

1. **Before**, still on today's image, once the console's agents and git pages are deployed:
   install the agents and the forge CLIs wanted from the console (Claude Code at the latest or at
   the image's version), and switch *Settings → Agents → Auto-update* to reminders on each paired
   desktop. Check a backup ran, and copy today's machine ID onto the volume, from a terminal in
   Orca (still today's image): `cat /etc/machine-id > ~/.config/orca-machine-id`. Check that
   `~/.config/orca/.orca-remote/` does not exist (it is expected not to: the image's README says Orca
   does not update an extracted AppImage, not tested here); if it does, a newer Orca would keep
   booting from it after the migration.
2. **Deploy** the new image (`orca-dev` for Dev) with the chart that drops the runtime's Ingress and
   passes the full pairing address. The home is unchanged: Orca's state, pairings, projects and
   worktrees stay (the same profile path, `~/.config/orca`).
3. **Machine ID**: the entrypoint finds the ID copied in step 1 and keeps it, so Orca's saved
   credentials keep opening.
4. **Orca updates**, right after the first start: in the desktop app, *Settings → General →
   Updates*, select the server and turn *Update <server> automatically* off; check it is still off
   after the next restart, and that the running version is the image's
   ([which version runs](#orcas-own-updates)). Check *Settings → Agents → Auto-update* is still on
   reminders.
5. **Agents**: the image's Claude Code (`/usr/local/bin/claude`) is gone; the one installed in step
   1 in the home takes over, with its login in `~/.claude`. Check the console lists every agent
   at its version.
6. **Forge CLIs**: gh and tea from step 1 take over (their logins in `~/.config` stay); the image's
   tea wrapper for the factory's forge runs the tea in the home.
7. **Pairing**: paired desktops and phones keep working (their records are in Orca's state). The
   browser client's pairing stops: revoke it in the console.
8. **Cloudflare Access**: delete the runtime host's Access application and its DNS record, in the
   private infra repository and at Cloudflare.

Rollback: the previous factory release as a whole (its chart and its image tag, with the instance's
previous values: the old chart's runtime Ingress and public address come back with it); the home is
compatible both ways (the agents installed in the home are then found before the image's). The same
holds for an Orca upgrade that goes wrong: the previous image's tag brings the previous Orca back,
unless something in `.orca-remote/` is newer (an update someone clicked), which Orca then keeps
booting: check the running version after a rollback ([which version runs](#orcas-own-updates)). Orca's state in the home is not migrated back:
roll back soon, or from the nightly backup ([restore](dev.md#restore)).

## Implementation issues

Four issues, one pull request each, in this order. The console's pages come before the image
change, so that when the new image is deployed, the agents and the forge CLIs can be installed at
once; they also work on today's image (what they install in the home comes first in the `PATH`).

1. **fix(dev): pairing links carry the pairing Service's port**: the chart computes the full
   pairing address once and gives it to the runtime and the console; the entrypoint keeps its rule
   for an address without a port. Independent.
2. **feat(console): the agents page**: the five agents installed at a chosen version (the latest by
   default), their installed and latest versions, *Update* and *Remove*, each one's automatic update
   off (`DISABLE_AUTOUPDATER`, `OPENCODE_DISABLE_AUTOUPDATE`, Gemini's setting, Codex at a release),
   Node.js for Gemini CLI; always an explicit version; a reminder to switch Orca's agent
   auto-update to reminders; on today's image, installers run without `DISABLE_UPDATES`.
   Independent of 1.
3. **feat(console): git accounts and forge CLIs**: the pinned catalog of gh, glab and tea,
   `orca-git-credential` and its rules, device flows for GitHub and GitLab, tokens for Gitea and
   Forgejo, commit authors, the tea wrapper on the tea in the home (falling back to the image's);
   tested without a cluster, with git and fake helpers. Independent of 1 and 2.
4. **feat(images): the Orca Server image**: the light image and `orca-dev` on the Orca Server
   tarball pinned by version and SHA-256, `bump.sh orca` on its checksum file, the machine ID on the
   volume, no agent, gh or tea and no `DISABLE_*` variable in the image; the `dev-images` workflow's
   guard and the smoke test changed to match (no Claude Code, gh or tea pins; the served version is
   the pinned one; no desktop library); the chart without the runtime's Ingress, `publicAddress` and
   `shmSize`; `docs/dev.md` (Orca pinned by the image, its update setting off and checked at the
   migration, a restore and turning it on; the desktop app at another version; agents à la carte;
   git accounts; Orca's agent auto-update on reminders on each desktop) and the migration runbook. Needs 2 and 3. It references cro-magnon#144, closed by
   hand once the image is deployed.

Later, separately, not in this design: Dev's agents through the agent gateway
([MCP servers](#mcp-servers)).

## How it was tested

On 2027-01-01, in the development container of this workspace (Ubuntu 24.04, UID 1000, no root),
which is today's Orca image. No Docker or other container runtime was available there, so the
Orca Server ran as separate processes with its **own empty home** and a clean environment
(`env -i`), on loopback ports, next to the running Orca and without touching it. Consequences for
the results: the desktop libraries of today's image were present (the tarball was checked not to
link any), and `/usr/local/bin/claude` of today's image was on the login shell's `PATH` (it is
what gave the "cannot write `/usr/local/bin`" result).

The desktop app calls the server's methods over its paired connection; the test called the same
methods over the server's local socket (`~/.config/orca/orca-runtime.json` names it, with its
token), with a 20-line Python client (newline-delimited JSON requests
`{"id", "authToken", "method", "params"}`).

**Download and check** (the release's own checksum file):

```sh
base=https://github.com/stablyai/orca/releases/download/v1.4.329
curl -fsSLO "$base/orca-server-linux-x64.tar.gz" -O "$base/orca-server-sha256sums.txt"
sha256sum --check --ignore-missing orca-server-sha256sums.txt
#   orca-server-linux-x64.tar.gz: OK
#   (89c52084f26cd86fb73d9b83814c097b2831b7fbbf7f77461690c52ff1f2f9b9, 75,264,505 bytes)
tar -xzf orca-server-linux-x64.tar.gz -C /tmp/orca-srv
du -sh /tmp/orca-srv/orca-server-1.4.329-linux-x64      # 196M: orcad 75M, Node runtime 122M
# ldd on every ELF file in it: no gtk, X11 or nss library
```

**Start** (a clean environment, its own home):

```sh
env -i HOME=/tmp/orca-lab/home PATH=/tmp/orca-srv/orca-server-1.4.329-linux-x64/bin:/usr/bin:/bin ... \
  orca-ide serve --port 16768 --bind 127.0.0.1 --pairing-address 192.0.2.10 --json
# {"type":"orca_server_ready", ..., "advertisedEndpoint":"ws://192.0.2.10:16768",
#  "pairing":{"available":true, ..., "webClientUrl":null, "scope":"runtime"}, ...}
```

**Pairing address and port**:

```sh
orca-ide pair --address 192.0.2.10 --json              # endpoint ws://192.0.2.10:16768 (the runtime's port)
orca-ide pair --address 192.0.2.10:30768 --json        # endpoint ws://192.0.2.10:30768
orca-ide pair --address ws://192.0.2.10:30768 --json   # endpoint ws://192.0.2.10:30768
orca-ide pair --mobile --address 192.0.2.10 --json     # endpoint ws://192.0.2.10:16768, scope mobile, a QR code
# webClientUrl is null in every answer; the endpoint inside the orca://pair code matches
```

**Agents**: each official install command, run as the server's user in its home, then the
server's detection and update check:

```sh
curl -fsSL https://opencode.ai/install | bash           # opencode 2.7.0 in ~/.opencode/bin
curl -fsSL https://chatgpt.com/codex/install.sh | sh    # codex 0.180.0 in ~/.codex, ~/.local/bin/codex
curl -LsSf https://mistral.ai/vibe/install.sh | bash    # vibe 3.2.10 with uv in ~/.local
curl -fsSL https://claude.ai/install.sh | bash          # claude 2.1.358 in ~/.local/share/claude
command -v npm                                          # none: Gemini's `npm install -g` cannot run
# Node.js v26.15.1 (nodejs.org, SHASUMS256.txt checked) into ~/.local/share/node,
# node and npm linked into ~/.local/bin, then:
npm config set prefix ~/.local && npm install -g @google/gemini-cli   # gemini 0.74.1
```

| Call | Result |
| --- | --- |
| `preflight.refreshAgents` before installing | `claude` only (today's `/usr/local/bin/claude`) |
| `agentCliUpdate.check` before installing | Claude Code 2.1.332, latest 2.1.358, `runnable: false`: "Orca can't update Claude Code: it's installed in /usr/local/bin, which this account can't write to" |
| `preflight.refreshAgents` after each install | `codex`, `opencode`, `opencode2`, `mistral-vibe`, `gemini` added, without a restart; `pathSource: shell_hydrate` |
| `agentCliUpdate.check` after installing | `current: [claude 2.1.358, codex 0.180.0]`, no other agent listed |
| `accounts.hostSignInStart {provider: codex}`, then `accounts.hostSignInWait` | `phase: waiting`, `url: https://auth.openai.com/codex/device`, a device code; cancelled |
| `accounts.hostSignInStart {provider: claude}`, then `accounts.hostSignInWait` | `phase: waiting`, a `https://claude.ai/oauth/authorize?...` link, `needsCode: true`; cancelled |
| `accounts.hostSignInStart` with another provider | Refused: the method takes `claude` or `codex` only |

Orca's install commands per agent are in its source
(`src/shared/agent-session/lifecycle/launch/agent-session-setup-commands.ts`, the same table as in
the server's bundle); Mistral Vibe has none.

**Forge integrations**: a second server, started with `ORCA_GITEA_API_BASE_URL` and
`ORCA_GITEA_TOKEN` set:

| Call | Result |
| --- | --- |
| `preflight.check` without them | `git` and `gh` installed, `glab` not, `gitea: configured false` |
| `preflight.check` with them | `gitea: configured true, tokenConfigured true, baseUrlFromEnv true` |
| A terminal opened by the server (`orca-ide terminal create`), `env \| grep -c ORCA_GITEA_TOKEN` | `0`; `ORCA_GITEA_API_BASE_URL` still set |

**Saved credentials**: started with a home under `/tmp`, Orca stores them unencrypted ("a
temporary profile"); with a home elsewhere, its log says: "Orca's headless server seals credentials
with a key kept beside them in its private credential directory, mixed with this machine ID". It
reads `/etc/machine-id`.

**MCP**: `mcpServers.add {source: "https://mcp.deepwiki.com/mcp"}` (a public server without
sign-in) stored the server under `~/.config/orca/mcp-servers` and `orca-ide mcp list` listed it;
`https://mcp.example.com/mcp` was refused ("Can't reach this app").

**Orca's updates**:

| Version, start | Result |
| --- | --- |
| v1.4.327 (an older release), `orca-ide serve` | `updater.getStatus`: `installMode: unsupported-headless-serve`, `automatic: false`, `manual-service-update-required` |
| v1.4.327, `orca-ide serve --supervise` | `installMode: supervised-headless-serve`, `automatic: true`; the pairing link is hidden ("this supervised server is not writing to a terminal"); v1.4.327 has no `serverAutomaticUpdates` setting |
| v1.4.329, `orca-ide serve` (no `--supervise`) | `installMode: supervised-headless-serve`, `automatic: true`, `reason: available` |
| v1.4.329, `settings.get` on a new profile | `serverAutomaticUpdates: true` |
| v1.4.329, `settings.update {"serverAutomaticUpdates": false}`, server stopped and started again | `settings.get`: `serverAutomaticUpdates: false`; `updater.getStatus`: `state: idle` |

No release newer than v1.4.329 existed, so an update being refused with the setting off could not
be observed; that it gates installs is read in the server's code (its update schedule installs only
while `serverAutomaticUpdates` is on). Claude Code's and Codex's installers were read for their
version arguments (`install.sh [stable|latest|VERSION]`, `install.sh --release VERSION`).

Every test server, its terminal daemon and its home were removed afterwards.

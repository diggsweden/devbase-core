<!--
SPDX-FileCopyrightText: 2026 Digg - Agency for Digital Government

SPDX-License-Identifier: CC0-1.0
-->

# AI tools through nono-wrapper

The **ai** pack is included in DevBase's default pack selection (you can
deselect it during setup or with `devbase-reconfigure`). DevBase installs stable
host OpenCode, nono, and nono-wrapper versions through mise. OpenAI Codex CLI is
available in the separate optional **codex** pack (not installed by default).

| Responsibility | Owner |
| --- | --- |
| Host agent and sandbox-runtime versions | DevBase's `packages.yaml`, updated by Renovate. |
| Agent command dispatch | Fish/Bash functions and Mise wrappers, delegated to `nono-wrapper`. |
| Sandbox profiles, official signed packs, plugins and session reports | `nono-wrapper`. |
| Reproducible container-test agent archives | `nono-wrapper`'s independent test pins. |

## Setup and launch

DevBase installs [nono-wrapper](https://github.com/diggsweden/nono-wrapper)
through Mise as part of the `ai` pack alongside `nono` and `opencode` (and
optionally `codex` when the `codex` pack is selected), and runs
`nono-wrapper install-profiles` during installation to install its bundled
profiles and pinned official packs. If setup ran offline or inside an existing
sandbox, run `nono-wrapper install-profiles` from your normal terminal
afterward. DevBase supplies the agent and wrapper binaries; nono-wrapper
supplies their policy.

After installation, run `nono-wrapper doctor opencode` and/or
`nono-wrapper doctor codex` from your normal terminal. These check prerequisites
and baseline offline confinement, not account login or a full agent session.

Open a new shell, change to a project directory below `~/development` (or
configure `NONO_WRAPPER_ROOT` as described in the wrapper's usage guide), and run:

```sh
opencode
codex
```

DevBase's `opencode` and `codex` Fish functions call `command nono-wrapper`
with the agent name and exact arguments. The missing-wrapper message guides
users to install the wrapper and profiles; it never starts a raw agent or
suggests bypassing the sandbox. These Fish functions also cover a session
without Mise activation.

Setup also appends the same thin entry points to `.bashrc` before the Fish
handoff. Bash sessions that stay in Bash do not depend on Mise activation to
get the sandboxed default. The block is installed once, preserving personal
configuration. Linked `.bashrc` files are preserved by the configuration
lifecycle; their owner must source the supplied agent block manually.

For activated shells and `mise exec`, the generated configuration supplies
the same delegation:

```toml
[wrappers.opencode]
command = "nono-wrapper"
args = ["opencode"]

[wrappers.codex]
command = "nono-wrapper"
args = ["codex"]
```

Mise handles activated shells and `mise exec -- opencode` or
`mise exec -- codex`. It removes its own command wrapper from lookup before
calling the delegate. nono-wrapper resolves the real agent binary and applies
one sandbox using its bundled and user profiles. There is no second DevBase
launcher, runtime metadata file or independent profile lifecycle.

Delegation follows logical package names (`opencode`, `codex`, `nono`), not
backend strings. Selecting a registry name, another release backend or backend
options in an organization overlay changes installation without removing the
agent's sandbox delegate. Package selection and skip tags still apply.

A missing nono-wrapper fails launch; there is no fallback to an unsandboxed
agent. Applications outside these shell entry points and Mise activation use
`nono-wrapper opencode` or `nono-wrapper codex` explicitly. Personal aliases
and unrelated installations can shadow commands: inspect
`type -a opencode codex` after setup.

## Versions and permissions

The current manifest pins OpenCode `v2.2.5`, Codex `0.164.0` (upstream tag
`rust-v0.164.0`) and nono `0.81.0`. OpenCode and nono match the wrapper's tested
baseline; its independent Codex container-test pin is not the host version pin.
Renovate follows stable agent releases under the shared seven-day release-age
policy. OpenCode is restricted to `>=2.1.0 <3.0.0`: the wrapper accepts only
major 2, and its official pack requires 2.1 or later. OpenCode 3 and nono 1.x
require a joint compatibility review with nono-wrapper's profiles.
Codex's numeric Aqua pin is extracted from its stable `rust-v` release tags.

### Upgrading from the initial integration

Update the selected AI tools through DevBase, then rerun `just install-local`
from the updated nono-wrapper checkout. Its installer removes the retired
OpenCode 1 pack and installs the V2 pack and bundled profiles, preserving user
allowances. It does not migrate agent data. Review custom profiles and remove
old host-port or `no_proxy` grants before starting standalone OpenCode.

On Linux, the wrapper adds `--standalone` and private network/loopback isolation.
OpenCode owns the server inside that sandbox. The host must permit user/network
namespaces; `nono-wrapper doctor opencode` checks this. Ubuntu may need the
targeted AppArmor setup documented by nono-wrapper. WSL2 needs the same startup
check, and native WSL2 acceptance remains unverified by that project.

First-time ChatGPT browser login needs the wrapper's explicit sandboxed
server/client workflow because a host browser cannot reach private-loopback
callbacks. Follow its [OpenCode 2 setup guide][opencode-setup] for login,
AppArmor, macOS explicit-server requirements and conflicting allowances.

[opencode-setup]: https://github.com/diggsweden/nono-wrapper/blob/main/docs/opencode-2-evaluation.md

### Persistent permissions

Use nono-wrapper's configuration interface for persistent permissions, from
your normal terminal outside the sandbox:

```sh
nono-wrapper config opencode allow-domain api.github.com
nono-wrapper config codex open-port 3000
nono-wrapper config codex show
```

TCP port grants are not loopback-only: on Linux they can permit direct
connections to non-loopback addresses on the granted port, bypassing domain
filtering where permitted. OpenCode standalone and Linux Codex offline private
loopback reject host-port and `no_proxy` grants. For host-local HTTP services,
follow the wrapper's local-hostname/proxy setup instead. See nono-wrapper's
network allowance matrix for exact domains, HTTPS endpoint rules and removal.
Changes apply to new sessions. Run `nono-wrapper doctor opencode` or
`nono-wrapper doctor codex` to check prerequisites and baseline offline
confinement; these checks do not validate account login or custom permissions.

The owner can still select a raw binary or override trusted mise settings.
This is a managed launch default, not an OS policy against the machine owner.

## Development checks

`tests/config-preservation.bats` checks Bash dispatch without activation,
configuration preservation, idempotence and placement before the Fish handoff.
`tests/ai-fish-functions.bats` checks automatic Fish delegation, exact
arguments, streams, exit status, function shadowing and a missing wrapper.
`tests/ai-tools.bats` checks selected versions, delegation for both agents,
exact arguments, raw-binary lookup and a missing delegate. Set
`DEVBASE_TEST_MISE_BIN` to mise for native dispatch tests. Combined native
validation uses the generated AI configuration with nono-wrapper's isolated
integration suite; see that repository's development notes.

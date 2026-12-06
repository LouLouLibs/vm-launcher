# Apptainer on a Slurm cluster

A shared HPC cluster has no KVM, no tap pool and no root, but it usually has
Slurm and Apptainer with unprivileged user namespaces. `vm-launcher apptainer`
runs the same policy there, as an Apptainer instance inside a Slurm job. The
agent still gets the same tools, binds and egress fence (#18).

## The two halves

**1. An image of the policy's tools, built by Nix.** `mkImage` resolves tool
names the way the microVM guest does (`pkgs.${name}`, through the same module
evaluation), so a site's overlays apply unchanged. Build it wherever Nix runs,
usually the site's CI, and push it to a registry:

```nix
# in the site flake
packages.x86_64-linux.agent-image = inputs.vm-launcher.mkImage {
  name = "myproject-tools";
  tools = [ "git" "gh" "jq" "ripgrep" "uv" "julia-bin" "claude-code" ];
  rPackages = [ "readxl" ];
  extraModules = [ ./my-site-guest.nix ];   # the overlays mkGuest uses
};
```

```bash
nix build .#agent-image                     # a docker archive
skopeo copy docker-archive:result docker://ghcr.io/myorg/myproject-tools:latest
```

On the cluster, nothing is built; you only pull:

```bash
apptainer pull myproject-tools.sif docker://ghcr.io/myorg/myproject-tools:latest
```

Or build it on the cluster itself, if Nix runs there (for example in an
unprivileged `nixos/nix` Apptainer sandbox with `sandbox = false`), and
convert the archive directly. Apptainer's `docker-archive:` reader wants the
outer tar uncompressed, and mksquashfs is much faster with a node-local
temp dir:

```bash
nix build .#agent-image && gunzip -c result > image.tar
APPTAINER_TMPDIR=$TMPDIR apptainer build myproject-tools.sif docker-archive://image.tar
```

The tool list is part of the image. Changing `tools` means a new image.

**2. The transcriber.** `vm-launcher apptainer` reads the policy and writes a
Slurm job that runs the image:

```bash
vm-launcher apptainer --policy envs/vm/microvm.ncl --image myproject-tools.sif   # print the job
vm-launcher apptainer --policy … --image … --submit --time 1-00:00:00 --partition small
vm-launcher apptainer --policy … --image … --attach-to 123456   # inside an existing allocation
vm-launcher apptainer --policy … shell                          # a login shell in the cage
```

- **`--submit`** stages the session and runs `sbatch`. CPUs and memory come
  from `resources`.
- **`--attach-to JOBID`** starts the same job as a step of an allocation you
  already hold (`srun --overlap`). Use it with a long-lived allocation, so the
  cage outlives your login without queueing each time. That job's CPUs and
  memory apply, not `resources`.
- **`shell`** opens a login shell in the instance, through `srun --overlap
  --pty` on the job's node. Open as many as you like.

## How each policy field maps

| policy | in the cage |
|---|---|
| `project` | bound at `/work`; `--project DIR` overrides a path that only exists on the NixOS host |
| `work.default`, `work.readOnly` | `/work` rw or ro; each expanded `readOnly` match re-bound `:ro` on top |
| `work.hidden` | an empty read-only dir over a directory, `/dev/null` over a file |
| `inputs`, `shares` | binds at `/inputs/<basename>` and at their `mountPoint` |
| `egress.hosts`, `proxyAuth` | see below |
| `secrets` (`'agent`), `env` | `/etc/vm-launcher/agent-secrets/`, `env-vars`, sourced by every login shell |
| `secrets` (`'proxy`) | read by the host-side proxy only; shadowed in the cage |
| `git` | `/etc/vm-launcher/gitconfig` (identity, `allowedGithubOrgs` rewrites) |
| `auth = 'bind`, agent profiles | config dir bound read-only; `~/<configDir>` built from it as in the guest |
| `resources` | `--cpus-per-task`, `--mem` |
| `startup.commands` | run in `/work` before the session is marked ready |
| `guest.hostname`, `guest.username` | `--hostname`, `$HOME=/home/<username>` |

`$HOME` lives in `<stateDir>/apptainer/home`. It persists across sessions,
so an agent's login and history survive a new job.

Extra binds a site needs, for example the target of a symlink inside the
project, go on the command line: `--bind /scratch/depot` or
`--bind SRC:DST:ro`.

## Egress

The cage runs with `--net --network none`: it has loopback and nothing else.
The allowlisting proxy, `vm-egress-proxy`, runs from the same image on the
host side of the job, with the host's network. It listens on a socket in a
`0700` directory that is also bound into the cage. Inside, `vm-egress-proxy
--relay-from 127.0.0.1:3128 --relay-to unix:…` gives tools the usual
`HTTPS_PROXY=http://127.0.0.1:3128`. So the allowlist is enforced, not
advisory: a process that ignores the proxy variables has no route out.

The proxy's per-session CA is appended to the image's CA bundle at
`/tmp/vm-ca-bundle.crt`, and `SSL_CERT_FILE` and friends point there.
`--egress` modes map as: `fenced` (the default) as above; `airgap` is
`--network none` with no proxy; `unfenced` uses the host's network.

## Contract path

Policies import the contract from the NixOS host path
`/run/current-system/sw/share/vm-launcher/contract.ncl`. Where that path does
not exist, the launcher exports a sibling copy of the policy that imports
`$VM_LAUNCHER_CONTRACT` instead (default:
`<prefix>/share/vm-launcher/contract.ncl` next to the binary).

## Differences from the microVM

- **Isolation:** namespaces, not a guest kernel. This is weaker than a VM.
  The fence holds, but a kernel bug is shared with the host.
- **Shares:** binds, not virtiofs.
- **Memory:** Slurm's cgroup sets the limit; there is no balloon and no OOM
  bookkeeping in `vm-launcher ls`.
- **Packages:** the tool set is fixed in the image, and `nix` is not
  available inside the cage.

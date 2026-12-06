(** Apptainer backend (#18): run a policy as an Apptainer instance on a
    Slurm cluster instead of as a microVM.

    Pure rendering only; {!Stage} still writes the [etc] files (egress
    hosts, instructions, secrets, env vars, proxy CA) and the CLI in
    [bin/main.ml] decides whether to print, [sbatch] or [srun] the job.

    The session lives in [<state_dir>/apptainer]:
    - [etc/]  the staged [/etc/vm-launcher] (bound read-only; its
      [proxy-secrets/] and [proxy-ca-key.pem] are shadowed in the cage),
    - [home/] the agent's [$HOME], persistent across sessions,
    - [run/]  mode-0700 dir holding the egress socket,
    - [job.sh] the rendered job, [job.id] the Slurm job it runs in.

    Differences from the microVM, by design: binds instead of virtiofs,
    user namespaces instead of a guest kernel, the host's Slurm cgroup
    instead of the VM's memory limit. *)

type opts = {
  image : string;  (** SIF path or [docker://...] reference (from [mkImage]). *)
  state_dir : string;  (** Host dir for this session; see the layout above. *)
  instance : string;  (** Apptainer instance name. *)
  project : string;  (** Host project dir bound at [/work]. *)
  time : string option;  (** [sbatch --time]; [None] = cluster default. *)
  partition : string option;
  account : string option;
  gpu : string option;
      (** [sbatch --gres] value (e.g. ["gpu:1"]). Also turns on [--nv]. *)
  extra_binds : bind list;
      (** Site binds from [--bind], mounted last (e.g. the target of a
          symlink in the project that points outside it). *)
}

and bind = { src : string; dst : string; ro : bool }

val parse_bind : string -> (bind, string) result
(** [SRC], [SRC:DST] or [SRC:DST:ro]|[:rw], as Apptainer spells it.
    [SRC] must be absolute; [DST] defaults to [SRC]. *)

val fenced : Policy.t -> bool
(** Egress goes through the allowlisting proxy (mode [Allowlist] and not
    [egress.none]). *)

val home : Policy.t -> string
(** [/home/<guest.username>] — needs a resolved policy. *)

val with_host_configs : home:string -> Policy.t -> Policy.t
(** For [auth = bind]: each agent's [config_host] as [home/<config_dir>],
    unless already set, without touching the disk ([--print]). The
    staging path uses [Boot.prepare_host_paths], which also creates the
    directories so their binds do not fail. *)

val binds : ?is_file:(string -> bool) -> Policy.t -> opts -> bind list
(** Every bind of the cage, in mount order (a read-only carve-out comes
    after the share it narrows). [work.hidden] entries are covered by an
    empty read-only dir, or by [/dev/null] where [is_file] says the host
    path is a file (default: none are). *)

val profile : Policy.t -> string
(** The login profile sourced by every shell in the cage
    ([/etc/vm-launcher/profile.sh]): agent-scoped secrets, then
    [policy.env], proxy and CA variables, git and Julia paths. *)

val gitconfig : Policy.t -> string
(** The cage's system gitconfig: identity, [safe.directory], and the
    [allowedGithubOrgs] rewrites — same text as the microVM guest's. *)

val init_script : Policy.t -> string
(** Main process of the instance ([/etc/vm-launcher/init.sh]): starts
    the in-cage egress relay, builds each agent's config dir in [$HOME],
    runs [startup.commands], marks the session ready, then sleeps. *)

val job_script : ?is_file:(string -> bool) -> Policy.t -> opts -> string
(** The Slurm job: [#SBATCH] header from [resources] and [opts], the
    host-side egress proxy, [apptainer instance run], then a wait that
    lasts as long as the instance (and stops it when the job ends). Runs
    unchanged under [srun --overlap] in an existing allocation, where the
    header is ignored. *)

val shell_command : instance:string -> string list
(** argv that opens a login shell in the running instance (run on the
    job's node, e.g. via [srun --overlap --jobid <id> --pty]). *)

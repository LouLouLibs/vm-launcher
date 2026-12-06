(* Apptainer backend (#18): the rendered binds, profile, gitconfig,
   init.sh and job.sh for a resolved policy. Pure rendering — nothing
   here runs apptainer or Slurm; the scripts are only syntax-checked
   with [bash -n]. *)

open Vm_launcher_lib

let read_file path =
  let ic = open_in path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

let contains needle hay =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

let index_of needle hay =
  let n = String.length needle and h = String.length hay in
  let rec go i =
    if i + n > h then -1 else if String.sub hay i n = needle then i else go (i + 1)
  in
  go 0

let check label cond = if not cond then failwith ("assertion failed: " ^ label)

(* The vm-testing fixture, resolved the way main.ml would: guest names
   filled in, project and state dir set. *)
let policy ?(mode = Policy.Allowlist) () =
  let json = Yojson.Safe.from_string (read_file "fixtures/vm-testing.json") in
  let p = match Policy.of_json json with Ok p -> p | Error e -> failwith e in
  { p with
    project = "/data/myproject";
    state_dir = Some "/state/myproject";
    guest = { hostname = Some "myhost"; username = Some "alice-vm" };
    egress = { p.egress with mode };
    agent = { p.agent with config_host = Some "/home/alice/.claude" } }

let opts ?gpu ?(extra_binds = []) () : Apptainer.opts =
  { image = "/images/tools.sif"; state_dir = "/state/myproject";
    instance = "vml-myhost"; project = "/data/myproject"; time = Some "1-00:00:00";
    partition = Some "small"; account = None; gpu; extra_binds }

let bash_n label script =
  let f = Filename.temp_file "apptainer-test" ".sh" in
  let oc = open_out f in
  output_string oc script;
  close_out oc;
  let rc = Sys.command (Printf.sprintf "bash -n %s" (Filename.quote f)) in
  Sys.remove f;
  check (label ^ ": bash -n") (rc = 0)

let test_binds_order () =
  let p = policy () in
  let bs = Apptainer.binds p (opts ()) in
  let dsts = List.map (fun (b : Apptainer.bind) -> b.dst) bs in
  check "work first" (List.hd dsts = "/work");
  let work = List.hd bs in
  check "work rw" (not work.ro);
  let carve = List.find (fun (b : Apptainer.bind) -> b.dst = "/work/env/vm") bs in
  check "readOnly carve-out is ro" carve.ro;
  check "carve-out source under project" (carve.src = "/data/myproject/env/vm");
  let cfg = List.find (fun (b : Apptainer.bind) -> b.src = "/home/alice/.claude") bs in
  check "agent config bound ro" cfg.ro;
  check "etc bound ro"
    (List.exists (fun (b : Apptainer.bind) -> b.dst = "/etc/vm-launcher" && b.ro) bs);
  check "proxy CA key shadowed when fenced"
    (List.exists
       (fun (b : Apptainer.bind) ->
         b.dst = "/etc/vm-launcher/proxy-ca-key.pem" && b.src = "/dev/null")
       bs);
  check "run dir rw"
    (List.exists (fun (b : Apptainer.bind) -> b.dst = "/run/vm-launcher" && not b.ro) bs)

let test_binds_hidden_and_extra () =
  let p = policy () in
  let p = { p with work = { p.work with hidden = [ ".env"; "secrets" ] } } in
  let extra = { Apptainer.src = "/scratch/depot"; dst = "/scratch/depot"; ro = false } in
  let bs =
    Apptainer.binds ~is_file:(fun f -> Filename.basename f = ".env") p
      (opts ~extra_binds:[ extra ] ())
  in
  let find d = List.find (fun (b : Apptainer.bind) -> b.dst = d) bs in
  check "hidden file -> /dev/null" ((find "/work/.env").src = "/dev/null");
  check "hidden dir -> empty dir"
    ((find "/work/secrets").src = "/state/myproject/apptainer/empty");
  check "extra bind last" (List.nth bs (List.length bs - 1) = extra)

let test_parse_bind () =
  let ok s = match Apptainer.parse_bind s with Ok b -> b | Error e -> failwith e in
  check "src only" (ok "/a" = { src = "/a"; dst = "/a"; ro = false });
  check "src:dst" (ok "/a:/b" = { src = "/a"; dst = "/b"; ro = false });
  check "src:dst:ro" (ok "/a:/b:ro" = { src = "/a"; dst = "/b"; ro = true });
  check "relative rejected" (Result.is_error (Apptainer.parse_bind "a:/b"));
  check "bad mode rejected" (Result.is_error (Apptainer.parse_bind "/a:/b:xx"))

let test_job_fenced () =
  let p = policy () in
  let j = Apptainer.job_script p (opts ()) in
  bash_n "job fenced" j;
  check "cpus from resources" (contains "--cpus-per-task=2" j);
  check "mem from resources" (contains "--mem=2048M" j);
  check "time" (contains "#SBATCH --time=1-00:00:00" j);
  check "no account line" (not (contains "--account" j));
  check "cage has no network" (contains "'--net' '--network' 'none'" j);
  check "host proxy on a unix socket"
    (contains "vm-egress-proxy '--listen' 'unix:/run/vm-launcher/egress.sock'" j);
  check "proxy gets the host's DNS"
    (contains "--bind /etc/resolv.conf:/etc/resolv.conf:ro" j
     && index_of "/etc/resolv.conf" j < index_of "apptainer instance run" j);
  check "proxy before the cage"
    (index_of "vm-egress-proxy" j < index_of "apptainer instance run" j);
  check "hostname" (contains "'--hostname' 'myhost'" j);
  check "home" (contains "'/state/myproject/apptainer/home:/home/alice-vm'" j);
  check "no GPU" (not (contains "--nv" j));
  (* `apptainer instance run` has no --pwd flag and exits with its usage. *)
  check "no --pwd for instance run" (not (contains "--pwd" j));
  (* The site's 64 MB sessiondir tmpfs is too small for /tmp. *)
  check "/tmp on node-local disk" (contains "--workdir \"$TMPW\"" j);
  check "tmp dir removed on exit" (contains "rm -rf \"$TMPW\"" j);
  (* The caller's environment must not leak into the cage. *)
  check "shell is cleanenv"
    (List.mem "--cleanenv" (Apptainer.shell_command ~instance:"i"))

let test_job_unfenced_gpu () =
  let p = policy ~mode:Policy.Unrestricted () in
  let j = Apptainer.job_script p (opts ~gpu:"gpu:1" ()) in
  bash_n "job unfenced" j;
  check "no proxy" (not (contains "vm-egress-proxy" j));
  check "host network" (not (contains "'--network' 'none'" j));
  check "gres" (contains "#SBATCH --gres=gpu:1" j);
  check "nv" (contains "'--nv'" j)

let test_job_airgap () =
  let p = policy ~mode:Policy.Airgap () in
  let j = Apptainer.job_script p (opts ()) in
  check "airgap: no network" (contains "'--network' 'none'" j);
  check "airgap: no proxy" (not (contains "vm-egress-proxy" j))

let test_profile () =
  let p = policy () in
  let pr = Apptainer.profile p in
  bash_n "profile" pr;
  check "proxy env when fenced" (contains "HTTPS_PROXY=http://127.0.0.1:3128" pr);
  check "CA bundle" (contains "SSL_CERT_FILE=/tmp/vm-ca-bundle.crt" pr);
  check "env after secrets"
    (index_of "agent-secrets" pr < index_of "env-vars" pr);
  check "system gitconfig" (contains "GIT_CONFIG_SYSTEM=/etc/vm-launcher/gitconfig" pr);
  let pu = Apptainer.profile (policy ~mode:Policy.Unrestricted ()) in
  check "no proxy env unfenced" (not (contains "HTTPS_PROXY" pu));
  let pj = Apptainer.profile { p with tools = "julia-bin" :: p.tools } in
  check "julia project" (contains "JULIA_PROJECT='/work/env/julia'" pj);
  check "julia depot" (contains "JULIA_DEPOT_PATH=/work/.julia" pj)

let test_gitconfig () =
  let g = Apptainer.gitconfig (policy ()) in
  check "catch-all blocked" (contains "[url \"https://blocked.invalid/\"]" g);
  check "org allowed" (contains "insteadOf = https://github.com/LouLouLibs/" g);
  check "repo .git rule" (contains "insteadOf = https://github.com/alice/myproject.git" g);
  check "safe dir" (contains "directory = /work" g)

let test_init () =
  let p = policy () in
  let p =
    { p with
      startup =
        { p.startup with
          commands =
            [ { command = "echo 'hi'"; on_failure = Policy.On_failure_warn };
              { command = "make setup"; on_failure = Policy.On_failure_block } ] } }
  in
  let i = Apptainer.init_script p in
  bash_n "init" i;
  check "relay to the host socket"
    (contains "--relay-to unix:/run/vm-launcher/egress.sock" i);
  check "startup quoted" (contains "bash -c 'echo '\\''hi'\\'''" i);
  check "block exits" (contains "exit 1" i);
  check "ready after startup" (index_of "make setup" i < index_of "echo ok > /run/vm-launcher/ready" i);
  check "instructions assembled" (contains "/etc/vm-launcher/instructions/claude/CLAUDE.md" i);
  check "sleeps last" (contains "exec sleep infinity" i)

(* --print never runs Boot.prepare_host_paths, which is what fills in
   config_host for the microVM: without this the agents' config dirs
   were silently not bound. *)
let test_host_configs () =
  let p = policy () in
  let p = { p with agent = { p.agent with config_host = None } } in
  let has_config p =
    List.exists
      (fun (b : Apptainer.bind) -> b.dst = p.Policy.agent.config_guest && b.ro)
      (Apptainer.binds p (opts ()))
  in
  check "unresolved: no config bind" (not (has_config p));
  let r = Apptainer.with_host_configs ~home:"/home/alice" p in
  check "resolved from home"
    (r.agent.config_host = Some ("/home/alice/" ^ p.agent.config_dir));
  check "config bound ro" (has_config r);
  let set = { p with agent = { p.agent with config_host = Some "/elsewhere" } } in
  check "explicit kept"
    ((Apptainer.with_host_configs ~home:"/home/alice" set).agent.config_host
     = Some "/elsewhere");
  check "no home: unchanged"
    ((Apptainer.with_host_configs ~home:"" p).agent.config_host = None)

let cases =
  [ "binds-order", test_binds_order;
    "binds-hidden-and-extra", test_binds_hidden_and_extra;
    "parse-bind", test_parse_bind;
    "job-fenced", test_job_fenced;
    "job-unfenced-gpu", test_job_unfenced_gpu;
    "job-airgap", test_job_airgap;
    "profile", test_profile;
    "gitconfig", test_gitconfig;
    "init", test_init;
    "host-configs", test_host_configs ]

let () =
  let failed = ref 0 in
  List.iter
    (fun (name, f) ->
      (try f (); Printf.printf "ok    %s\n" name with
       | Failure msg -> incr failed; Printf.printf "FAIL  %s: %s\n" name msg
       | e -> incr failed; Printf.printf "FAIL  %s: %s\n" name (Printexc.to_string e));
      flush stdout)
    cases;
  if !failed > 0 then (Printf.printf "\n%d test(s) failed\n" !failed; exit 1)

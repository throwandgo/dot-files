# Periodic automatic disk space harvesting (launchd + `disk-gc` CLI).
#
# Reclaims the main sources of silent disk growth on macOS dev machines without
# ever deleting uncommitted work, git branches, or Docker volumes:
#   - Clean, unlocked git worktrees idle past `worktrees.maxAgeDays`
#   - Old Nix & Home Manager generations + unreachable /nix/store paths
#   - Old GitHub Copilot CLI session-state directories
#   - Unused Docker/OrbStack containers, images, and build cache (never volumes)
#   - Unreferenced uv / pre-commit cache entries
{ config, lib, pkgs, ... }:

let
  cfg = config.services.diskGc;
  homeDir = config.home.homeDirectory;
  logDir = "${homeDir}/Library/Logs";
  logFile = "${logDir}/disk-gc.log";

  reposJson = builtins.toJSON cfg.worktrees.repos;
  excludePrefixesJson = builtins.toJSON cfg.worktrees.excludePrefixes;

  pruneWorktreesPy = pkgs.writeText "disk-gc-worktrees.py" ''
    import datetime
    import json
    import os
    import subprocess
    import sys
    import time

    dry_run = sys.argv[1] == "1"
    max_age_days = int(sys.argv[2])
    repos = json.loads(sys.argv[3])
    exclude_prefixes = [os.path.realpath(p) for p in json.loads(sys.argv[4])]
    cutoff = time.time() - max_age_days * 86400

    def run(cmd, cwd=None):
        try:
            r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=120)
            return r.returncode, r.stdout.strip(), r.stderr.strip()
        except Exception as exc:
            return -1, "", str(exc)

    def parse_worktrees(output):
        entries = []
        current = {}
        for line in output.splitlines():
            if not line.strip():
                if current:
                    entries.append(current)
                    current = {}
                continue
            parts = line.split(" ", 1)
            key = parts[0]
            val = parts[1] if len(parts) > 1 else ""
            current[key] = val
        if current:
            entries.append(current)
        return entries

    def last_activity_ts(wt_path):
        ts = [os.path.getmtime(wt_path)]
        rc, c_ts, _ = run(["git", "-C", wt_path, "log", "-1", "--format=%ct"])
        if rc == 0 and c_ts.isdigit():
            ts.append(int(c_ts))
        git_file = os.path.join(wt_path, ".git")
        if os.path.isfile(git_file):
            try:
                with open(git_file) as f:
                    line = f.read().strip()
                if line.startswith("gitdir:"):
                    gitdir = line.split("gitdir:", 1)[1].strip()
                    if not os.path.isabs(gitdir):
                        gitdir = os.path.normpath(os.path.join(wt_path, gitdir))
                    for name in ("HEAD", "index"):
                        p = os.path.join(gitdir, name)
                        if os.path.exists(p):
                            ts.append(os.path.getmtime(p))
            except OSError:
                pass
        return max(ts)

    removed = 0
    dirty_stale = []

    for repo in repos:
        if not os.path.isdir(os.path.join(repo, ".git")):
            continue
        repo_real = os.path.realpath(repo)
        rc, out, err = run(["git", "-C", repo, "worktree", "list", "--porcelain"])
        if rc != 0:
            print(f"[worktrees] failed to list {repo}: {err}", file=sys.stderr)
            continue

        for entry in parse_worktrees(out):
            wt_path = entry.get("worktree")
            if not wt_path or not os.path.isdir(wt_path):
                continue
            wt_real = os.path.realpath(wt_path)
            if wt_real == repo_real:
                continue
            if any(wt_real == prefix or wt_real.startswith(prefix + os.sep) for prefix in exclude_prefixes):
                continue
            if "locked" in entry:
                continue

            activity = last_activity_ts(wt_path)
            if activity >= cutoff:
                continue

            rc_s, status, _ = run(["git", "-C", wt_path, "status", "--porcelain"])
            if rc_s != 0:
                continue
            if status:
                age_d = int((time.time() - activity) / 86400)
                dirty_stale.append((wt_path, age_d, len(status.splitlines())))
                continue

            age_d = int((time.time() - activity) / 86400)
            if dry_run:
                print(f"[worktrees] would remove ({age_d}d idle, clean): {wt_path}")
                removed += 1
            else:
                rc_rm, _, err_rm = run(["git", "-C", repo, "worktree", "remove", wt_path])
                if rc_rm == 0:
                    print(f"[worktrees] removed ({age_d}d idle): {wt_path}")
                    removed += 1
                else:
                    print(f"[worktrees] skipped {wt_path}: {err_rm}", file=sys.stderr)

        if not dry_run:
            run(["git", "-C", repo, "worktree", "prune"])

    action = "would remove" if dry_run else "removed"
    print(f"[worktrees] {action} {removed} stale clean worktree(s)")
    if dirty_stale:
        print(f"[worktrees] kept {len(dirty_stale)} stale dirty worktree(s) (review manually):")
        for wt_path, age_d, cnt in dirty_stale:
            print(f"  - {wt_path} ({age_d}d idle, {cnt} dirty file(s))")
  '';

  pruneCopilotPy = pkgs.writeText "disk-gc-copilot.py" ''
    import os
    import shutil
    import sys
    import time

    dry_run = sys.argv[1] == "1"
    max_age_days = int(sys.argv[2])
    ss_dir = sys.argv[3]
    cutoff = time.time() - max_age_days * 86400

    if not os.path.isdir(ss_dir):
        sys.exit(0)

    def latest_mtime(path):
        ts = [os.path.getmtime(path)]
        for name in ("events.jsonl", "session.db", "workspace.yaml"):
            p = os.path.join(path, name)
            if os.path.exists(p):
                try:
                    ts.append(os.path.getmtime(p))
                except OSError:
                    pass
        return max(ts)

    removed = 0
    for name in sorted(os.listdir(ss_dir)):
        p = os.path.join(ss_dir, name)
        if not os.path.isdir(p):
            continue
        if latest_mtime(p) >= cutoff:
            continue
        if dry_run:
            removed += 1
        else:
            shutil.rmtree(p, ignore_errors=True)
            removed += 1

    action = "would remove" if dry_run else "removed"
    print(f"[copilot] {action} {removed} session(s) older than {max_age_days}d")
  '';

  diskGcScript = pkgs.writeShellScriptBin "disk-gc" ''
    set -uo pipefail

    export PATH="${lib.makeBinPath ([
      pkgs.coreutils
      pkgs.git
      pkgs.python3
    ] ++ lib.optionals cfg.docker.enable [ pkgs.orbstack ])}:/nix/var/nix/profiles/default/bin:${homeDir}/.nix-profile/bin:${homeDir}/.local/bin:/opt/homebrew/bin:/usr/bin:/bin"

    dry_run=0
    for arg in "$@"; do
      case "$arg" in
        -n|--dry-run) dry_run=1 ;;
        -h|--help)
          echo "Usage: disk-gc [--dry-run]"
          exit 0
          ;;
        *)
          echo "Unknown option: $arg" >&2
          exit 2
          ;;
      esac
    done

    # Keep the launchd log file bounded.
    if [[ -f "${logFile}" ]]; then
      lines="$(wc -l < "${logFile}" 2>/dev/null || echo 0)"
      if [[ "$lines" -gt 1000 ]]; then
        tail -n 500 "${logFile}" > "${logFile}.tmp" && mv "${logFile}.tmp" "${logFile}"
      fi
    fi

    echo "=== disk-gc $(date -u +%Y-%m-%dT%H:%M:%SZ) (dry_run=$dry_run) ==="
    df -H /System/Volumes/Data /nix 2>/dev/null || true

    ${lib.optionalString (cfg.worktrees.repos != [ ]) ''
      python3 "${pruneWorktreesPy}" "$dry_run" "${toString cfg.worktrees.maxAgeDays}" ${lib.escapeShellArg reposJson} ${lib.escapeShellArg excludePrefixesJson}
    ''}

    ${lib.optionalString cfg.copilot.enable ''
      python3 "${pruneCopilotPy}" "$dry_run" "${toString cfg.copilot.maxAgeDays}" "${homeDir}/.copilot/session-state"
    ''}

    ${lib.optionalString cfg.nix.enable ''
      if command -v nix-collect-garbage >/dev/null 2>&1; then
        if [[ "$dry_run" == "1" ]]; then
          echo "[nix] would expire profile generations and GC paths older than ${toString cfg.nix.maxAgeDays}d"
        else
          for profile in \
            "${homeDir}/.local/state/nix/profiles/home-manager" \
            "${homeDir}/.local/state/nix/profiles/profile"; do
            if [[ -L "$profile" ]]; then
              nix-env --profile "$profile" --delete-generations "${toString cfg.nix.maxAgeDays}d" >/dev/null 2>&1 \
                || echo "[nix] failed to expire $profile" >&2
            fi
          done
          nix-collect-garbage --delete-older-than "${toString cfg.nix.maxAgeDays}d" 2>&1 | tail -n 5 \
            || echo "[nix] nix-collect-garbage failed" >&2
        fi
      fi
    ''}

    ${lib.optionalString cfg.docker.enable ''
      if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        if [[ "$dry_run" == "1" ]]; then
          echo "[docker] would prune containers/images/build-cache unused for >${toString cfg.docker.maxAgeHours}h (volumes untouched)"
          docker system df 2>/dev/null || true
        else
          docker container prune -f --filter "until=${toString cfg.docker.maxAgeHours}h" 2>&1 | tail -n 2
          docker image prune -af --filter "until=${toString cfg.docker.maxAgeHours}h" 2>&1 | tail -n 2
          docker builder prune -af --filter "until=${toString cfg.docker.maxAgeHours}h" 2>&1 | tail -n 2
        fi
      else
        echo "[docker] skipped (daemon not running)"
      fi
    ''}

    ${lib.optionalString cfg.caches.enable ''
      if command -v uv >/dev/null 2>&1; then
        if [[ "$dry_run" == "1" ]]; then
          echo "[caches] would run: uv cache prune"
        else
          uv cache prune 2>&1 | tail -n 3 || true
        fi
      fi
      if command -v pre-commit >/dev/null 2>&1; then
        if [[ "$dry_run" == "1" ]]; then
          echo "[caches] would run: pre-commit gc"
        else
          pre-commit gc 2>&1 | tail -n 3 || true
        fi
      fi
    ''}

    echo "--- disk after ---"
    df -H /System/Volumes/Data /nix 2>/dev/null || true
  '';
in
{
  options.services.diskGc = {
    enable = lib.mkEnableOption "periodic automatic disk space harvesting";

    calendarInterval = lib.mkOption {
      type = lib.types.attrsOf lib.types.int;
      default = {
        Weekday = 0; # Sunday
        Hour = 3;
        Minute = 30;
      };
      description = "launchd StartCalendarInterval schedule (missed runs execute on next wake).";
    };

    worktrees = {
      repos = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Main git repo paths whose clean, unlocked worktrees are pruned when idle.";
      };
      maxAgeDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 14;
        description = "Minimum idle age in days before removing a clean worktree.";
      };
      excludePrefixes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        # nvim/lua/review/init.lua keeps one reusable worktree per repo here so Metals/Bloop stay warm.
        default = [ "${homeDir}/.cache/nvim/review" ];
        description = "Path prefixes whose worktrees are never pruned.";
      };
    };

    nix = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Expire old Nix/Home Manager generations and run nix-collect-garbage.";
      };
      maxAgeDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 14;
        description = "Delete Nix generations and store paths older than this many days.";
      };
    };

    copilot = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Prune old sessions under ~/.copilot/session-state.";
      };
      maxAgeDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 14;
        description = "Delete Copilot CLI session directories untouched for this many days.";
      };
    };

    docker = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Prune old unused Docker/OrbStack containers, images, and build cache (never volumes).";
      };
      maxAgeHours = lib.mkOption {
        type = lib.types.ints.positive;
        default = 336;
        description = "Minimum unused age in hours before pruning Docker resources (336h = 14d).";
      };
    };

    caches = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run safe tool-native cache GC (uv cache prune, pre-commit gc).";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ diskGcScript ];

    launchd.agents.disk-gc = {
      enable = true;
      config = {
        ProgramArguments = [ "${diskGcScript}/bin/disk-gc" ];
        StartCalendarInterval = [ cfg.calendarInterval ];
        ProcessType = "Background";
        LowPriorityIO = true;
        Nice = 15;
        StandardErrorPath = logFile;
        StandardOutPath = logFile;
      };
    };
  };
}

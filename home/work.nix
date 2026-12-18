{ config, pkgs, ... }:

let
  logDir = "${config.home.homeDirectory}/Library/Logs";
  infraDir = "${config.home.homeDirectory}/site/metropolis/infrastructure";

  ensureLocalDevDbs = pkgs.writeShellScript "ensure-local-dev-dbs" ''
    set -euo pipefail
    export PATH="${pkgs.orbstack}/bin:/usr/bin:/bin"

    # Skip quietly when OrbStack/Docker isn't running.
    if ! docker info >/dev/null 2>&1; then
      exit 0
    fi

    for service in postgres mysql; do
      if [[ "$(docker inspect -f '{{.State.Running}}' "$service" 2>/dev/null || true)" == "true" ]]; then
        continue
      fi

      composeFile="${infraDir}/''${service}/docker-compose.yaml"
      if [[ -f "$composeFile" ]]; then
        docker compose \
          --file="$composeFile" \
          --project-name="$service" \
          up -d --wait --no-recreate \
          || echo "failed to start $service" >&2
      fi
    done
  '';
in
{
  imports = [ ./base.nix ./zoekt.nix ];

  programs.zoekt = {
    enable = true;
    repos = [
      "${config.home.homeDirectory}/site"
      "${config.home.homeDirectory}/web"
    ];
  };

  services.diskGc = {
    docker.enable = true;
    worktrees.repos = [
      "${config.home.homeDirectory}/site"
      "${config.home.homeDirectory}/web"
    ];
  };

  home.packages = with pkgs; [
    awscli2 # aws cli
    chess-tui # terminal chess against Stockfish
    claude-code-transcripts # convert claude code sessions to html transcripts
    gitify # github notification app
    helmfile # declarative spec for deploying helm charts
    kubernetes-helm # helm cli
    orbstack # lightweight docker desktop replacement
    ssm-session-manager-plugin # aws ssm
    stockfish # chess engine
    tenv # terraform/opentofu/terragrunt/atmos version manager (tfenv's nixpkgs successor)
    uv # python package manager

    # The below GUI apps are not available yet via nixpkgs on darwin.
    # - AWS VPN
    # - ZeroTier VPN
  ];

  # helm plugins aren't picked up from home.packages -- helm loads them from
  # its plugins dir (HELM_PLUGINS, ~/Library/helm/plugins on macOS), so link
  # the plugin's store output there directly.
  home.file."Library/helm/plugins/helm-diff".source =
    "${pkgs.kubernetes-helmPlugins.helm-diff}/helm-diff";

  # Metals injects sbt-bloop via project/metals.sbt. Combined with a plugin that
  # leaks a non-provided sbt dependency (site legacy pins sbt-dependency-tree
  # 1.9.0), resolution puts sbt/librarymanagement 1.9.0 on the build-definition
  # classpath and build.sbt fails to compile ("Switch build server" in nvim).
  # Global plugins join every meta-build's resolution, so pinning sbt to the
  # running version evicts the stale copy without touching any repo.
  home.file.".sbt/1.0/plugins/pin-sbt.sbt".text = ''
    libraryDependencies += "org.scala-sbt" % "sbt" % sbtVersion.value
  '';

  programs.git = {
    settings.user = {
      name = "Austin Benavides";
      email = "7328768+throwandgo@users.noreply.github.com";
      signingkey = "5B7E0BFE597FC4AF";
    };
  };

  # Keep shared local dev DBs up whenever OrbStack is running so sbt bloopInstall
  # doesn't race on `docker compose up` across subprojects.
  launchd.agents.local-dev-dbs = {
    enable = true;
    config = {
      ProgramArguments = [ "${ensureLocalDevDbs}" ];
      RunAtLoad = true;
      StartInterval = 60;
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardErrorPath = "${logDir}/local-dev-dbs.log";
      StandardOutPath = "${logDir}/local-dev-dbs.log";
    };
  };
}

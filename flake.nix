{
  description = "Run the PolyClothes API, frontend, and ML service without containers";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    systems = {
      url = "github:nix-systems/default-linux";
      flake = false;
    };
  };

  outputs = inputs@{ flake-parts, systems, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = import systems;

      perSystem = { pkgs, lib, ... }:
        let
          backend = pkgs.buildGo126Module {
            pname = "polyclothes-backend";
            version = "0.1.0";
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [ ./go.mod ./go.sum ./cmd ./internal ];
            };
            vendorHash = "sha256-5E9wWsYlBEZ5rmWXCJBVP8PjUJ3HWoU7k+is4MmJ5PI=";
            subPackages = [ "cmd/api" "cmd/seed" ];
            env.CGO_ENABLED = 0;
          };

          testSource = pkgs.runCommand "polyclothes-go-test-source" { } ''
            mkdir -p "$out/tests"
            cp -r ${backend.src}/. "$out/"
            cp -r ${./tests/integration} "$out/tests/integration"
            ln -s ${backend.goModules} "$out/vendor"
          '';

          frontend = pkgs.buildNpmPackage {
            pname = "polyclothes-frontend-assets";
            version = "0.1.0";
            src = ./frontend;
            nodejs = pkgs.nodejs_24;
            npmDepsHash = "sha256-YAax2vD2YgkDC7rCHQg9aUa/v2bIS7TanEKgARYDy9o=";
            env.VITE_API_URL = "/api";
            installPhase = ''
              runHook preInstall
              mkdir -p "$out"
              cp -R dist/. "$out/"
              runHook postInstall
            '';
          };

          mlPython = pkgs.python3.withPackages (ps: with ps; [
            fastapi
            uvicorn
            python-multipart
            pillow
            numpy
            onnxruntime
            rembg
            onnx
            torch
            timm
          ]);

          mlSource = lib.fileset.toSource {
            root = ./ml/service;
            fileset = lib.fileset.unions [
              ./ml/service/app.py
              ./ml/service/model.py
              ./ml/service/net.py
              ./ml/service/predictor.py
            ];
          };

          caddyfile = pkgs.writeText "polyclothes.Caddyfile" ''
            {
              admin off
              auto_https off
            }

            http://:5173 {
              bind 127.0.0.1

              handle /api/* {
                reverse_proxy 127.0.0.1:8080
              }

              handle {
                root * ${frontend}
                try_files {path} /index.html
                file_server
              }
            }
          '';
        in
        {
          packages.server = pkgs.writeShellApplication {
            name = "polyclothes-server";
            runtimeInputs = with pkgs; [
              backend
              coreutils
              curl
              go-migrate
              openssl
              postgresql_18
              redis
              seaweedfs
              util-linux
            ];
            text = ''
              seed_data=false
              case "$*" in
                "") ;;
                --seed) seed_data=true ;;
                --help|-h) echo "Usage: nix run .#server -- [--seed]"; exit ;;
                *) echo "Usage: nix run .#server -- [--seed]" >&2; exit 2 ;;
              esac

              umask 077
              data="''${POLYCLOTHES_DATA_DIR:-''${XDG_DATA_HOME:-$HOME/.local/share}/polyclothes/nix}"
              mkdir -p "$data"
              data="$(realpath "$data")"
              mkdir -p "$data/redis" "$data/s3"
              exec 9>"$data/server.lock"
              if ! flock -n 9; then
                echo "The PolyClothes server is already using $data." >&2
                exit 1
              fi

              if [[ ! -s "$data/postgres-password" ]]; then
                openssl rand -hex 24 > "$data/postgres-password"
              fi
              if [[ ! -s "$data/s3-password" ]]; then
                openssl rand -hex 24 > "$data/s3-password"
              fi

              pids=()
              cleanup() {
                if (( ''${#pids[@]} > 0 )); then
                  kill "''${pids[@]}" 2>/dev/null || true
                  wait "''${pids[@]}" 2>/dev/null || true
                fi
              }
              trap cleanup EXIT
              trap 'exit 130' INT
              trap 'exit 143' TERM

              wait_for() {
                local service=$1 pid=$2
                shift 2
                for (( attempt = 0; attempt < 60; attempt++ )); do
                  if ! kill -0 "$pid" 2>/dev/null; then
                    break
                  fi
                  if "$@" >/dev/null 2>&1; then
                    return 0
                  fi
                  sleep 1
                done
                printf '%s did not become ready.\n' "$service" >&2
                return 1
              }

              if [[ ! -f "$data/postgres/PG_VERSION" ]]; then
                initdb -D "$data/postgres" -U app -A scram-sha-256 \
                  --encoding=UTF8 --no-locale --pwfile="$data/postgres-password"
              fi

              postgres -D "$data/postgres" -h 127.0.0.1 -p 15432 -k "" &
              pg_pid=$!
              pids+=("$pg_pid")
              export PGHOST=127.0.0.1 PGPORT=15432 PGUSER=app
              PGPASSWORD="$(<"$data/postgres-password")"
              export PGPASSWORD
              wait_for PostgreSQL "$pg_pid" pg_isready -d postgres
              if [[ "$(psql -XAt -v ON_ERROR_STOP=1 -d postgres -c "SELECT 1 FROM pg_database WHERE datname = 'vintage'")" != 1 ]]; then
                createdb vintage
              fi

              redis-server --bind 127.0.0.1 --port 16379 --dir "$data/redis" --appendonly yes &
              redis_pid=$!
              pids+=("$redis_pid")
              wait_for Redis "$redis_pid" redis-cli -p 16379 ping

              export MINIO_ENDPOINT=localhost:19000 MINIO_BUCKET=polyclothes MINIO_USE_SSL=false
              export MINIO_PUBLIC_URL=http://localhost:19000/polyclothes MINIO_ACCESS_KEY=polyclothes
              MINIO_SECRET_KEY="$(<"$data/s3-password")"
              export MINIO_SECRET_KEY
              AWS_ACCESS_KEY_ID="$MINIO_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$MINIO_SECRET_KEY" \
                S3_BUCKET="$MINIO_BUCKET" weed mini -dir="$data/s3" \
                  -ip=127.0.0.1 -ip.bind=127.0.0.1 -s3.port=19000 &
              s3_pid=$!
              pids+=("$s3_pid")
              wait_for SeaweedFS "$s3_pid" curl -s --max-time 2 http://127.0.0.1:19000/

              export DATABASE_URL="postgres://app:$PGPASSWORD@127.0.0.1:15432/vintage?sslmode=disable"
              export REDIS_ADDR=127.0.0.1:16379 HTTP_ADDR=127.0.0.1:8080
              migrate -path ${./migrations} -database "$DATABASE_URL" up
              if "$seed_data"; then
                seed
              fi

              api &
              api_pid=$!
              pids+=("$api_pid")
              wait_for API "$api_pid" curl -fsS --max-time 2 http://127.0.0.1:8080/api/health
              echo "PolyClothes API: http://localhost:8080/api"
              wait -n "''${pids[@]}"
            '';
          };

          packages.frontend = pkgs.writeShellApplication {
            name = "polyclothes-frontend";
            runtimeInputs = [ pkgs.caddy ];
            text = ''
              exec caddy run --config ${caddyfile} --adapter caddyfile
            '';
          };

          packages.ml = pkgs.writeScriptBin "polyclothes-ml" ''
            #!${mlPython.interpreter}
            import hashlib
            import os
            import sys
            from pathlib import Path
            from tempfile import TemporaryDirectory

            source = "${mlSource}"
            weights = Path("ml/service/weights")
            run_name = "E5b_masked_coral_aux"
            ema_checkpoint = weights / f"ckpt_{run_name}_ema.pt"
            default_checkpoint = weights / f"ckpt_{run_name}.pt"
            default_onnx = weights / f"model_{run_name}.onnx"

            def export_checkpoint(checkpoint):
                import torch

                sys.path.insert(0, source)
                from predictor import Predictor

                print(f"Exporting {checkpoint} to ONNX", flush=True)
                predictor = Predictor.from_checkpoint(checkpoint)
                config = predictor.cfg
                tensor = torch.zeros(1, 3, config.img_size, config.img_size)
                outputs = ["cond", "stains", "holes"]
                cache_home = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
                key = hashlib.sha256(os.fsencode(checkpoint.resolve())).hexdigest()
                cache = cache_home / "polyclothes" / "ml" / key
                cache.mkdir(parents=True, exist_ok=True)
                output = cache / "model.onnx"
                with TemporaryDirectory(dir=cache) as temp:
                    staging = Path(temp) / output.name
                    torch.onnx.export(
                        predictor.torch_model, tensor, str(staging),
                        input_names=["input"], output_names=outputs,
                        dynamic_axes={name: {0: "batch"} for name in ["input", *outputs]},
                        opset_version=17, dynamo=False, external_data=False,
                    )
                    staging.replace(output)
                os.environ.update(
                    MODEL_NUM_CLASSES=str(config.num_classes),
                    MODEL_LOSS=config.loss,
                    MODEL_IMG_SIZE=str(config.img_size),
                    MODEL_VERSION=os.environ.get("MODEL_VERSION") or config.model_version,
                )
                return output

            if sys.argv[1:2] in (["--help"], ["-h"]):
                print("Usage: nix run .#ml [-- UVICORN_ARGS...]")
                print(f"Default checkpoint: {ema_checkpoint} or {default_checkpoint}")
                print("Set MODEL_PATH to export another checkpoint or MODEL_ONNX to use existing ONNX weights.")
                sys.exit(0)

            onnx = os.environ.get("MODEL_ONNX", "").strip()
            checkpoint = os.environ.get("MODEL_PATH", "").strip()
            if not onnx and not checkpoint:
                checkpoints = (ema_checkpoint, default_checkpoint)
                checkpoint = next((str(path) for path in checkpoints if path.is_file()), "")
            if onnx or not checkpoint:
                path = Path(onnx) if onnx else default_onnx
                if not path.is_file() or not os.access(path, os.R_OK):
                    if onnx:
                        sys.exit(f"Cannot read ONNX weights at {path}.")
                    sys.exit(f"No model found. Place {ema_checkpoint.name} in {weights} or set MODEL_PATH or MODEL_ONNX.")
                if path.name == default_onnx.name:
                    os.environ.setdefault("MODEL_TEMPERATURE", "1.6")
            else:
                path = Path(checkpoint)
                if not path.is_file() or not os.access(path, os.R_OK):
                    sys.exit(f"Cannot read PyTorch checkpoint at {path}.")
                if path.name in (ema_checkpoint.name, default_checkpoint.name):
                    os.environ.setdefault("MODEL_TEMPERATURE", "1.6")
                path = export_checkpoint(path)

            os.environ["MODEL_ONNX"] = str(path.absolute())
            os.execv(sys.executable, [
                sys.executable, "-m", "uvicorn", "app:app", "--app-dir", source,
                "--host", "127.0.0.1", "--port", "8000", *sys.argv[1:],
            ])
          '';

          packages.test = pkgs.writeShellApplication {
            name = "polyclothes-test";
            runtimeInputs = with pkgs; [
              go_1_26
              stdenv.cc
            ];
            text = ''
              cd ${testSource}
              export CGO_ENABLED=1 GOTOOLCHAIN=local
              if (( $# == 0 )); then
                set -- -v -race -cover ./...
              fi
              exec go test -mod=vendor "$@"
            '';
          };

          devShells.default = pkgs.mkShell {
            packages = with pkgs; [
              go_1_26
              nodejs_24
              gnumake
              postgresql_18
              redis
              go-migrate
              seaweedfs
              curl
            ];
          };
        };
    };
}

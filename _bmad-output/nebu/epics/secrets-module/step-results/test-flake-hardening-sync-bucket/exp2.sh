#!/bin/sh
# usage: exp2.sh <tag> <mix test args>   (runs with the bucket probe; output $S/probe-<tag>.log{,.c,.b})
TAG="$1"; shift
S=/private/tmp/claude-501/-Users-philippbeyerlein-dev-01-gitlab-1200-philippb-open-chat--claude-worktrees-feature-secrets-module/12481b59-e011-43c2-a3e6-27899554299a/scratchpad
cd /Users/philippbeyerlein/dev/01_gitlab/1200_philippb/open-chat/.claude/worktrees/feature-secrets-module
rm -f $S/probe-$TAG.log $S/probe-$TAG.log.c $S/probe-$TAG.log.b
docker run --rm -v $PWD:/workspace -v $S:/probe -w /workspace --network=nebu_flake_default -e PROBE_OUT=/probe/probe-$TAG.log \
 -e NEBU_DB_URL=postgresql://nebu_app:nebu_app_dev_pw@postgres:5432/nebu \
 -e NEBU_DB_URL_MIGRATE=postgresql://nebu_migrate:nebu_migrate_dev_pw@postgres:5432/nebu \
 -e NEBU_TEST_MATRIX_URL=http://server:8008 -e NEBU_TEST_SERVER_URL=http://server:4000 -e NEBU_TEST_DEX_URL=http://dex:5556 \
 elixir:1.20.5-otp-29-alpine sh -c "cd server && mix local.hex --force >/dev/null && mix deps.get >/dev/null && elixir -r /probe/bucket_probe.exs -S mix test --include integration --formatter ExUnit.CLIFormatter --formatter BucketProbe.Formatter $*"

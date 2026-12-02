#!/usr/bin/env bash
# roles/la-compose/files/la-compose-apply.sh, the one apply both deploy paths call (#44),
# step by step against a shimmed `docker`, plus a guard that neither caller does the steps
# itself any more:
#   1. up: --no-recreate by default (production's contract), --force-recreate only when asked;
#      recreate passes --running / --only to recreate-drifted-services.sh and keeps its exit 3;
#   2. cleanup: compose state files go, `down` only with --force-recreate, "nothing to take
#      down" is not a failure; heal restarts only unhealthy la_*, rm la_nginx only on request;
#   3. gate: a running service the project lost stops the apply, unless allowed;
#   4. pull: never/build services are not pulled, mutable tags always, retried;
#      branding: no bake when every image is there, bake when one is missing or on --rebuild;
#   5. detect + restart: no baseline restarts nothing; a changed tree restarts its service,
#      found through compose; one started after the epoch is not restarted again; nginx -t
#      failing means no reload and no new .config-hashes; --no-restart still persists;
#   6. health: wait-for-health.sh with the knobs, under timeout(1);
#   7. the role's task files and scripts/bundle/host-apply.sh call the applier, and no longer
#      run compose up/pull/restart, the bake, the nginx reload or the health wait themselves.
# ~2 s, no Docker, no root.
set -u
cd "$(dirname "$0")/.."
APPLY=roles/la-compose/files/la-compose-apply.sh
pass=0 failed=0
ok() { printf '[PASS] %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf '[FAIL] %s\n' "$*" >&2; failed=$((failed + 1)); }

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tools" "$tmp/cd" "$tmp/state" "$tmp/data/app" "$tmp/data/web"

if [ ! -f "$APPLY" ]; then
  bad "$APPLY does not exist: the role and host-apply.sh still carry their own copies of the apply"
else
  cp "$APPLY" roles/la-compose/files/recreate-drifted-services.sh "$tmp/tools/"
  cat >"$tmp/tools/wait-for-health.sh" <<EOF
#!/bin/sh
echo "health \$* rounds=\$CONVERGE_ROUNDS ct=\$CONVERGE_TIMEOUT sw=\$CONVERGE_SETTLE_WAITS" >>"$tmp/calls"
EOF
  # docker: records every call; answers from files the cases set.
  cat >"$tmp/bin/docker" <<EOF
#!/bin/bash
echo "\$*" >>"$tmp/calls"
case "\$*" in
  "compose config --format json") cat "$tmp/config.json" ;;
  "compose config --services") cat "$tmp/services" || exit 1 ;;
  "compose ps --services --status=running") cat "$tmp/running" ;;
  "compose ps -q app") echo cid-app ;;
  "compose ps -q web") echo cid-web ;;
  "inspect -f {{.State.StartedAt}} cid-app") cat "$tmp/started-app" ;;
  "inspect -f {{.State.StartedAt}} cid-web") echo 2099-01-01T00:00:00Z ;;
  "ps -a --filter health=unhealthy --filter name=la_ --format {{.Names}}") cat "$tmp/unhealthy" 2>/dev/null ;;
  "ps --filter name=^la_nginx\$ --filter status=running -q") echo nginx-cid ;;
  "exec la_nginx nginx -t") exit "\$(cat "$tmp/nginx-rc" 2>/dev/null || echo 0)" ;;
  "image inspect "*) grep -qx "\$3" "$tmp/images" 2>/dev/null || exit 1 ;;
  "compose down --remove-orphans") [ -f "$tmp/down-err" ] && { cat "$tmp/down-err" >&2; exit 1; } ;;
  "compose pull"*) n=\$(cat "$tmp/pull-fails" 2>/dev/null || echo 0)
                   [ "\$n" -gt 0 ] && { echo \$((n - 1)) >"$tmp/pull-fails"; exit 1; } ;;
  # recreate-drifted-services.sh: nothing drifted
  "compose ps -a --format "*) ;;
  "compose config --hash "*) ;;
esac
exit 0
EOF
  chmod +x "$tmp/bin/docker" "$tmp/tools/"*
  export PATH="$tmp/bin:$PATH" RETRY_DELAY=0
  run() { # step flags...: output in $tmp/out, calls in $tmp/calls
    local s=$1; shift
    : >"$tmp/calls"
    bash "$tmp/tools/la-compose-apply.sh" "$s" --compose-dir "$tmp/cd" --state-dir "$tmp/state" "$@" >"$tmp/out" 2>&1
  }
  called() { grep -qx -- "$1" "$tmp/calls"; }

  # 1. up / recreate
  run up && called 'compose up -d --remove-orphans --no-recreate' && ! grep -q force-recreate "$tmp/calls" &&
    ok "up: --no-recreate by default" || bad "up default: $(cat "$tmp/calls" "$tmp/out")"
  run up --force-recreate && called 'compose up -d --remove-orphans --force-recreate' &&
    ok "up: --force-recreate only when asked" || bad "up --force-recreate: $(cat "$tmp/calls")"
  cp "$tmp/tools/recreate-drifted-services.sh" "$tmp/rd.real"
  printf '#!/bin/bash\necho "ARGS $*" >>"%s/rd-args"\necho "present collectory"\necho "recreated 0"\nexit "${RD_RC:-0}"\n' "$tmp" \
    >"$tmp/tools/recreate-drifted-services.sh"
  : >"$tmp/rd-args"
  run recreate && run recreate --running && run recreate --only collectory,alerts &&
    [ "$(sed 's/ *$//' "$tmp/rd-args")" = "ARGS
ARGS --running
ARGS --only collectory,alerts" ] && grep -qx 'present collectory' "$tmp/out" &&
    ok "recreate: --running and --only reach recreate-drifted-services.sh, its stdout intact" ||
    bad "recreate args: $(cat "$tmp/rd-args" "$tmp/out")"
  rc=0; RD_RC=3 run recreate --only collectory || rc=$?
  [ "$rc" = 3 ] && ok "recreate: a requested service left drifted keeps exit 3" || bad "recreate exit: $rc"
  cp "$tmp/rd.real" "$tmp/tools/recreate-drifted-services.sh"
  run recreate && grep -q 'recreated 0' "$tmp/out" && ok "recreate: the real script runs from next to the applier" ||
    bad "real recreate: $(cat "$tmp/out")"

  # 2. cleanup / heal
  touch "$tmp/cd/.docker-compose.old.yml" "$tmp/cd/docker-compose.yml"
  run cleanup && [ ! -f "$tmp/cd/.docker-compose.old.yml" ] && [ -f "$tmp/cd/docker-compose.yml" ] && ! called 'compose down --remove-orphans' &&
    ok "cleanup: compose state files go, no down by default" || bad "cleanup: $(cat "$tmp/calls")"
  run cleanup --force-recreate && called 'compose down --remove-orphans' && ok "cleanup: down with --force-recreate" ||
    bad "cleanup force: $(cat "$tmp/calls")"
  echo 'no configuration file provided: No such file or directory' >"$tmp/down-err"
  run cleanup --force-recreate && ok "cleanup: nothing to take down is not a failure" || bad "cleanup first deploy: $(cat "$tmp/out")"
  echo 'Error response from daemon: boom' >"$tmp/down-err"
  run cleanup --force-recreate && bad "cleanup: a real down failure passed" || ok "cleanup: a real down failure fails"
  rm -f "$tmp/down-err"
  printf 'la_alerts\nla_logger\n' >"$tmp/unhealthy"
  run heal && called 'restart la_alerts la_logger' && ! grep -q 'rm -f la_nginx' "$tmp/calls" &&
    ok "heal: unhealthy la_* restarted, la_nginx left alone" || bad "heal: $(cat "$tmp/calls")"
  : >"$tmp/unhealthy"
  run heal --desktop-workaround && ! grep -q '^restart' "$tmp/calls" && called 'rm -f la_nginx' &&
    ok "heal: rm la_nginx only with --desktop-workaround" || bad "heal desktop: $(cat "$tmp/calls")"

  # 3. gate
  printf 'app\nweb\n' >"$tmp/services"; printf 'app\nweb\nold\n' >"$tmp/running"
  run gate && bad "gate: a lost running service passed" ||
    { grep -q 'SAFETY GATE' "$tmp/out" && grep -q 'old' "$tmp/out" && ok "gate: a lost running service stops the apply" ||
      bad "gate message: $(cat "$tmp/out")"; }
  run gate --allow-service-removal && ok "gate: --allow-service-removal lets it through" || bad "gate allowed: $(cat "$tmp/out")"
  printf 'app\nweb\n' >"$tmp/running"
  run gate && ok "gate: nothing lost, nothing said" || bad "gate clean: $(cat "$tmp/out")"
  mv "$tmp/services" "$tmp/services.ok"
  run gate && bad "gate: a failing compose config passed" ||
    { grep -q 'SAFETY GATE' "$tmp/out" && bad "gate: a failing compose config read as every service lost" ||
      ok "gate: a failing compose config fails as itself"; }
  mv "$tmp/services.ok" "$tmp/services"

  # 4. pull / branding
  cat >"$tmp/config.json" <<'EOF'
{"services": {"app": {"image": "example/app:1.2.3"}, "web": {"image": "example/web:latest"},
              "branding": {"image": "branding-builder:abc", "pull_policy": "never"},
              "local": {"build": "."}}}
EOF
  echo 2 >"$tmp/pull-fails"
  run pull && [ "$(grep -c '^compose pull --quiet --policy missing app web$' "$tmp/calls")" = 3 ] &&
    called 'compose pull --quiet --policy always web' && ! grep -q 'pull.*branding' "$tmp/calls" &&
    ok "pull: pinned per policy, mutable always, never/build left out, transient failures retried" ||
    bad "pull: $(cat "$tmp/calls")"
  run pull --policy always && [ "$(grep -c '^compose pull' "$tmp/calls")" = 1 ] &&
    called 'compose pull --quiet --policy always app web' && ok "pull: --policy always is one pull" ||
    bad "pull always: $(cat "$tmp/calls")"
  echo 'branding-builder:abc' >"$tmp/images"
  run branding --targets branding --images branding-builder:abc && ! grep -q 'buildx bake' "$tmp/calls" &&
    ok "branding: no bake when its images are there" || bad "branding present: $(cat "$tmp/calls" "$tmp/out")"
  run branding --targets 'branding branding-hub1' --images 'branding-builder:abc branding-builder-hub1:def' &&
    called 'buildx bake -f docker-bake.hcl branding branding-hub1' && ok "branding: bake when one image is missing" ||
    bad "branding missing: $(cat "$tmp/calls")"
  run branding --targets branding --images branding-builder:abc --rebuild && called 'buildx bake -f docker-bake.hcl branding' &&
    ok "branding: --rebuild bakes anyway" || bad "branding rebuild: $(cat "$tmp/calls")"
  run branding --targets '' && ! grep -q buildx "$tmp/calls" && ok "branding: no targets, nothing to do" ||
    bad "branding empty: $(cat "$tmp/calls")"

  # 5. detect / restart
  mkdir -p "$tmp/data/app/config" "$tmp/data/web/config" "$tmp/data/i18n"
  echo v1 >"$tmp/data/app/config/a.properties"; echo v1 >"$tmp/data/web/config/w.properties"
  printf 'app %s\nweb %s %s\ngone %s\n' "$tmp/data/app/config" "$tmp/data/web/config" "$tmp/data/i18n" "$tmp/nope" >"$tmp/watch"
  echo 2020-01-01T00:00:00Z >"$tmp/started-app"
  run detect --watch "$tmp/watch" && run restart && [ -f "$tmp/cd/.config-hashes" ] &&
    ! grep -q '^compose restart' "$tmp/calls" && called 'exec la_nginx nginx -s reload' &&
    grep -q '^app [0-9a-f]\{64\}$' "$tmp/cd/.config-hashes" && ! grep -q '^gone' "$tmp/cd/.config-hashes" &&
    ok "detect+restart: no baseline restarts nothing, nginx reloaded, hashes persisted" ||
    bad "first detect: $(cat "$tmp/calls" "$tmp/out")"
  echo v2 >"$tmp/data/app/config/a.properties"; echo x >"$tmp/data/i18n/messages.properties"
  run detect --watch - <"$tmp/watch" && grep -q 'Config changed for: app, web' "$tmp/out" && run restart &&
    called 'compose restart app' && ! called 'compose restart web' && grep -qx 'web: SKIP recreated-by-compose-up' "$tmp/out" &&
    ok "detect+restart: changed trees (overlay dirs too) restart their service; one started after the epoch is left" ||
    bad "change: $(cat "$tmp/calls" "$tmp/out")"
  before=$(cat "$tmp/cd/.config-hashes")
  echo v3 >"$tmp/data/app/config/a.properties"; echo 1 >"$tmp/nginx-rc"
  run detect --watch "$tmp/watch"; rc=0; run restart || rc=$?
  [ "$rc" != 0 ] && ! called 'exec la_nginx nginx -s reload' && ! grep -q '^compose restart' "$tmp/calls" &&
    [ "$(cat "$tmp/cd/.config-hashes")" = "$before" ] &&
    ok "restart: nginx -t failing means no reload, no restart, the old baseline kept" || bad "nginx -t: $(cat "$tmp/calls")"
  rm -f "$tmp/nginx-rc"
  run detect --watch "$tmp/watch" --epoch 1000 && run restart --no-restart && ! grep -q '^compose restart' "$tmp/calls" &&
    [ "$(cat "$tmp/cd/.config-hashes")" != "$before" ] && ok "restart: --no-restart still persists the snapshot" ||
    bad "no-restart: $(cat "$tmp/calls")"
  rc=0; run restart || rc=$?
  [ "$rc" != 0 ] && ok "restart: without a detect in this run it refuses (no stale epoch)" || bad "restart without detect passed"
  echo v4 >"$tmp/data/app/config/a.properties"
  run detect --watch "$tmp/watch" --epoch 1000 && run restart && grep -qx 'app: SKIP recreated-by-compose-up' "$tmp/out" &&
    ok "detect: --epoch sets the moment the config was written" || bad "epoch: $(cat "$tmp/out")"

  # 6. health
  run health --budget 99 --timeout 720 --interval 5 --rounds 4 --converge-timeout 900 --settle-waits 3 --verbose &&
    called "health --compose-dir $tmp/cd --timeout 720 --check-interval 5 --verbose rounds=4 ct=900 sw=3" &&
    ok "health: wait-for-health.sh with the knobs" || bad "health: $(cat "$tmp/calls" "$tmp/out")"
  run health --timeout 720 --interval 5 && bad "health without a budget ran unbounded" || ok "health: refuses to run without a budget"
fi

# 7. the callers. Each pattern is something only the applier may do now.
for pat in 'compose up -d' 'compose pull' 'buildx bake' 'nginx -s reload' 'compose restart' 'wait-for-health.sh"* --compose-dir' \
           'recreate-drifted-services.sh"* \$' 'health=unhealthy'; do
  hits=$(grep -nE -- "$pat" scripts/bundle/host-apply.sh roles/la-compose/tasks/{build-images,main,pre-deploy-container-cleanup,config-restart-detect,config-restart-apply,validate-service-consistency,recreate-drifted,validate-post-deploy}.yml 2>/dev/null |
    grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true)
  [ -z "$hits" ] || bad "a caller still does it itself ($pat): $hits"
done
grep -q 'la-compose-apply.sh' scripts/bundle/host-apply.sh || bad "host-apply.sh does not call the applier"
for f in build-images main pre-deploy-container-cleanup config-restart-detect config-restart-apply validate-service-consistency recreate-drifted validate-post-deploy; do
  grep -q 'la_compose_apply' "roles/la-compose/tasks/$f.yml" || bad "tasks/$f.yml does not call the applier"
done
[ "$failed" -eq 0 ] && ok "the role and host-apply.sh both go through the applier"

echo "== $pass passed, $failed failed"
[ "$failed" -eq 0 ]

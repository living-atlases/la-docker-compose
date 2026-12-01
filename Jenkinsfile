// CI safety net: the destructive stages (Clean machines, Pre-Deploy Docker
// Cleanup) wipe /data and /var/lib/docker. They must only ever touch known
// DISPOSABLE test hosts — if someone points TARGET_HOSTS at a production
// machine with CLEAN_MACHINE left at its default (true), abort before any ssh.
// Production deploys additionally set la_env=production in their inventory,
// which makes the Ansible side refuse destructive flags (enforce-production-safety.yml).
def assertDisposableHosts(String hostsStr, String allowRegex) {
    hostsStr.trim().split(/\s+/).each { h ->
        if (!(h ==~ allowRegex)) {
            error("SAFETY: host '${h}' does not match CLEAN_HOSTS_ALLOW_REGEX (${allowRegex}) — " +
                  "refusing to run a destructive cleanup stage. Is TARGET_HOSTS pointing at production?")
        }
    }
}

// Gatus gates ('Verify Gatus Health', '... Data Checks', '... Total Green'), out of the
// pipeline block because the declarative body hit the JVM's 64 KB method limit (#435:
// "Method too large"). Asks each host in turn until one produces a verdict. A gate that
// never produced one is a broken gate, not report-only material: it always fails the
// build (#385-#389 and #403 were green on a gate that never ran). Only a verdict of
// FAILED (the gate ran and found something unhealthy) is subject to o.blocking.
def gatusGate(Map o) {
    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
    def verdict = ''
    for (h in hosts) {
        def targetHost = h
        echo "${o.label} via ${targetHost}..."
        // The marker, not the exit status, is the verdict. No pipe into tee: Jenkins runs
        // `sh` with /bin/sh, where PIPESTATUS does not exist and the exit code would be tee's.
        def rc = sh(returnStatus: true, script: """
            set -u
            rc=0
            bash "${env.WORKSPACE}/scripts/verify-deployment.sh" \
                --target ${targetHost} ${o.args} \
                > "${env.WORKSPACE}/${o.log}" 2>&1 || rc=\$?
            cat "${env.WORKSPACE}/${o.log}"
            exit \$rc
        """)
        def log = readFile("${env.WORKSPACE}/${o.log}")
        if (log.contains('GATE-PASSED:')) { verdict = 'PASSED'; break }
        if (log.contains('GATE-FAILED:')) { verdict = 'FAILED'; break }
        echo "${o.label} could not be evaluated via ${targetHost} (rc=${rc}); trying the next host."
    }
    if (verdict == '') {
        error("GATE-NOT-RUN: the ${o.label} never produced a verdict on any of [${hosts.join(', ')}] - see the log above. This is a broken gate, not a healthy deployment.")
    }
    if (verdict == 'FAILED') {
        if (o.blocking) {
            error(o.failed)
        } else {
            unstable(o.failed)
        }
    } else {
        echo o.ok
    }
}

// A CLEAN_MACHINE build pulls every image again (la_compose_pull_policy=always): the clean
// keeps images for speed, and a pinned tag is otherwise only pulled when missing, so a tag
// re-pushed on Docker Hub (a rebuild for a CA distrust, a base-image fix) never reached CI:
// #490 deployed an August biocache-service:3.8.1 that the 2026-10-23 rebuild had replaced.
// Costs the ~4 min of manifest checks per run that build-images.yml otherwise saves.
def cleanPullVars() {
    return params.CLEAN_MACHINE ? [la_compose_pull_policy: 'always'] : [:]
}

// ----- Render spike (opt-in via RENDER_SPIKE) -----
// Can Ansible render a portal without deploying it? Renders every docker_compose host into a
// throwaway container on the agent (scripts/bundle/render.sh + playbooks/bundle-render.yml),
// captures each deployed host's bundle, and compares the two by path and hash only
// (manifest.py, compare-manifests.py): the bundles hold secrets and never leave their machine.
// The render's inventory and extra vars: the same inventories and skip list the deploy uses,
// so the rendered .bundle-meta.json carries the deploy's knobs.
// Temporary spatial test overrides (build parameters SPATIAL_HUB_VERSION / SPATIAL_SERVICE_VERSION /
// SPATIAL_SERVICE_BS5): deploy a spatial-hub / spatial-service image tag that is not the inventory's
// (only the image tag: spatial_*_version must stay a real version, the roles compare it with version())
// (e.g. es-dev-<sha> pushed to Docker Hub) without touching the inventories. Empty = no override.
def spatialOverrideVars() {
    def v = [:]
    if (params.SPATIAL_HUB_VERSION?.trim()) { v.spatial_hub_image_tag = params.SPATIAL_HUB_VERSION.trim() }
    if (params.SPATIAL_SERVICE_VERSION?.trim()) { v.spatial_service_image_tag = params.SPATIAL_SERVICE_VERSION.trim() }
    if (params.SPATIAL_SERVICE_BS5) { v.spatial_service_bootstrap5 = true }
    return v
}

// Per-topology ansible overrides, declared in the placement's optional "extra_vars" and
// consumed HERE, exactly like its skip_services: apply-topology.py ignores both, because the
// .yo-rc a placement generates models neither. 'Resolve topology' flattens them into
// TOPOLOGY_EXTRA_VARS as key=value pairs, and leaves it EMPTY on the default topology, so the
// 3-host build is unchanged by construction. Only 1host-replicas uses it today, to turn on
// namematching_service_replicas and docker_nginx_replica_failover for that build alone
// (TASK-115); putting them in the placement keeps "which topology replicates" in one file.
def topologyExtraVars() {
    def v = [:]
    if (!env.TOPOLOGY_EXTRA_VARS?.trim()) { return v }
    for (pair in env.TOPOLOGY_EXTRA_VARS.tokenize(',')) {
        def i = pair.indexOf('=')
        if (i < 1) { continue }
        def k = pair.substring(0, i).trim()
        def raw = pair.substring(i + 1).trim()
        // ansible reads --extra-vars JSON typed: "2" is not 2 for `| int` comparisons in an
        // assert, and "false" is truthy in Jinja without `| bool`. Restore the JSON types.
        if (raw == 'true' || raw == 'false') { v[k] = (raw == 'true') }
        else if (raw ==~ /-?\d+/) { v[k] = raw.toInteger() }
        else { v[k] = raw }
    }
    return v
}

def renderArgs() {
    def inventoryArg = "-i ${env.INVENTORY_DIR}/lademo-inventory.ini"
    if (fileExists("${env.INVENTORY_DIR}/lademo-local-extras.ini")) {
        inventoryArg += " -i ${env.INVENTORY_DIR}/lademo-local-extras.ini"
    }
    if (fileExists("${env.INVENTORY_DIR}/lademo-local-passwords.ini")) {
        inventoryArg += " -i ${env.INVENTORY_DIR}/lademo-local-passwords.ini"
    }
    def hubInventoryArg = sh(returnStdout: true,
        script: "bash '${env.WORKSPACE}/scripts/hub-inventory-args.sh' '${env.INVENTORY_PARENT_DIR}' '${env.INVENTORY_DIR}'").trim()
    if (hubInventoryArg) { inventoryArg += " " + hubInventoryArg }
    def skipList = []
    if (params.SKIP_SERVICES?.trim()) { skipList += params.SKIP_SERVICES.tokenize(',') }
    if (env.TOPOLOGY_SKIP_SERVICES?.trim()) { skipList += env.TOPOLOGY_SKIP_SERVICES.tokenize(',') }
    skipList = skipList.collect { it.trim() }.findAll { it }.unique()
    def extraVars = groovy.json.JsonOutput.toJson([auto_deploy: false, skip_services: skipList] + spatialOverrideVars() + topologyExtraVars())
    return [inventoryArg: inventoryArg, extraVars: extraVars]
}

def runRender(String out, String more) {
    def a = renderArgs()
    sh """
        set -eu
        rm -rf "${out}"
        export PATH="${env.VENV_DIR}/bin:\$PATH"
        export ANSIBLE_ROLES_PATH="${env.WORKSPACE}/ala-install/ansible/roles:${env.WORKSPACE}/roles"
        export ANSIBLE_HOST_KEY_CHECKING=False ANSIBLE_STDOUT_CALLBACK=yaml
        export ANSIBLE_CALLBACKS_ENABLED=ansible.posix.profile_tasks,ansible.posix.timer
        bash scripts/bundle/render.sh --out "${out}" --image la-render-spike:ci \
            --inventory-args "${a.inventoryArg}" --extra-vars '${a.extraVars}' ${more}
    """
}

def renderSpike() {
    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
    def ssh = 'ssh -o BatchMode=yes -o StrictHostKeyChecking=no'
    def out = "${env.WORKSPACE}/bundle-render"
    runRender(out, '')
    for (h in hosts) {
        sh """
            set -eu
            ${ssh} ${h} 'mkdir -p /tmp/la-bundle-spike'
            scp -o BatchMode=yes -o StrictHostKeyChecking=no \
                "${env.WORKSPACE}/scripts/bundle/capture.sh" "${env.WORKSPACE}/scripts/bundle/manifest.py" ${h}:/tmp/la-bundle-spike/
            ${ssh} ${h} 'sudo bash /tmp/la-bundle-spike/capture.sh' | sed 's/host=\\([^ ]*\\)/host=\\1(deployed)/'
            ${ssh} ${h} 'sudo python3 /tmp/la-bundle-spike/manifest.py /var/cache/la-bundle/bundle.tgz' > "${out}/${h}.host.manifest"
            python3 scripts/bundle/compare-manifests.py "${out}/${h}.render.manifest" "${out}/${h}.host.manifest" --label ${h}
        """
    }
}

// ----- Apply spike (opt-in via APPLY_SPIKE) -----
// The applier on the stack Ansible just deployed: render + export every host's bundle on the
// agent, then scripts/bundle/apply-spike.sh: a converge apply, a no-change apply (nothing
// restarted, no running container replaced), a controlled config change on the first host (only its service
// restarts) and the revert. Then the total-green gate. The exported bundles hold secrets: they
// are deleted whatever happens, and never archived.
def applySpike() {
    assertDisposableHosts(env.TARGET_HOSTS, env.CLEAN_HOSTS_ALLOW_REGEX)
    def out = "${env.WORKSPACE}/bundle-apply"
    def spikeError = null
    try {
        runRender(out, '--export')
        sh "bash scripts/bundle/apply-spike.sh --out '${out}'"
    } catch (e) {
        // The gate below runs anyway: a broken expectation must not hide the stack's health (#446).
        spikeError = e
    } finally {
        sh "rm -rf '${out}/export'"
    }
    gatusGate(label: 'Gatus total-green gate (after the bundle apply)', args: '--blocking --all-endpoints --timeout 420',
        log: 'gatus-apply-gate.log', blocking: false,
        failed: 'GATE-FAILED: Gatus reports unhealthy endpoints after the bundle apply - see the log above.',
        ok: 'Gatus total green after the bundle apply.')
    if (spikeError) { throw spikeError }
}

// ----- Bundle spike (opt-in via BUNDLE_SPIKE) -----
// A MEASUREMENT, not a deploy path: what does a deploy cost once Ansible is out of the
// critical path? Captures a bundle on each host from the stack Ansible just deployed
// (never an older one: restoring a stale .env would silently revert the build), then
//   live: restore + pull --policy missing + up + health, all hosts in parallel
//         = the floor of a redeploy with nothing to change;
//   down: compose down on ALL hosts (volumes and /data kept), then
//   cold: the same as live on the stopped stack, all hosts in parallel
//         = the floor of a new portal, minus the init steps (db, solr, cas, apikeys,
//           geoserver) an empty volume still needs: those are Ansible-only until
//           they become init containers (phase 2); take their cost from profile_tasks.
// The bundle holds secrets: it stays on the host (root, 0600) and is never archived.
// Ends with the Deep checks gate, report-only, so the next build finds a green stack.
def bundleSpike() {
    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
    def ssh = 'ssh -o BatchMode=yes -o StrictHostKeyChecking=no'
    def remoteDir = '/tmp/la-bundle-spike'
    for (h in hosts) {
        sh """
            set -eu
            ${ssh} ${h} 'mkdir -p ${remoteDir}'
            scp -o BatchMode=yes -o StrictHostKeyChecking=no \
                "${env.WORKSPACE}/scripts/bundle/capture.sh" "${env.WORKSPACE}/scripts/bundle/apply.sh" \
                "${env.WORKSPACE}/scripts/wait-for-health.sh" ${h}:${remoteDir}/
        """
    }
    // No `ssh ... bash -s`: a compose command that reads stdin would eat the script.
    for (ph in [['capture', 'capture.sh'], ['live', 'apply.sh --phase live'],
                  ['down', 'apply.sh --phase down'], ['cold', 'apply.sh --phase cold']]) {
        def phase = ph[0]
        def cmd = ph[1]
        def t0 = sh(returnStdout: true, script: 'date +%s').trim()
        def branches = [:]
        for (h in hosts) {
            def targetHost = h
            branches[targetHost] = {
                catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
                    sh "${ssh} ${targetHost} 'sudo bash ${remoteDir}/${cmd}'"
                }
            }
        }
        parallel branches
        sh "echo \"BUNDLE-TIMING host=all phase=${phase} step=wall seconds=\$(( \$(date +%s) - ${t0} ))\""
    }

    // Deep checks, report-only: the stack must be left as green as it came.
    def verdict = ''
    for (h in hosts) {
        def targetHost = h
        sh(returnStatus: true, script: """
            set -u
            bash "${env.WORKSPACE}/scripts/verify-deployment.sh" \
                --target ${targetHost} --blocking --timeout 420 \
                > "${env.WORKSPACE}/gatus-bundle-gate.log" 2>&1 || true
            cat "${env.WORKSPACE}/gatus-bundle-gate.log"
        """)
        def log = readFile("${env.WORKSPACE}/gatus-bundle-gate.log")
        if (log.contains('GATE-PASSED:')) { verdict = 'PASSED'; break }
        if (log.contains('GATE-FAILED:')) { verdict = 'FAILED'; break }
    }
    if (verdict != 'PASSED') {
        unstable("Bundle spike: the Deep checks gate after the cold start is ${verdict ?: 'NOT-RUN'} - see the log above.")
    } else {
        echo "Bundle spike: Deep checks green after the cold start."
    }
}

// The body of the 'E2E Spatial (Playwright)' stage lives here: the pipeline {} block is
// compiled into one JVM method and was already at the 64 KB limit ("Method too large").
// Credentials: the same CAS admin ones Cypress reads from the inventory's local-passwords.ini
// (e-mail var + the plaintext password left in a comment), passed by name, never echoed.
def spatialPlaywrightE2e() {
    // Report-only (UNSTABLE) unless E2E_BLOCKING; artifacts are archived either way.
    def run = { spatialPlaywrightSh() }
    try {
        if (params.E2E_BLOCKING) { run() } else { catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') { run() } }
    } finally {
        junit allowEmptyResults: true, testResults: 'spatial-e2e/src/e2e/test-results/junit.xml'
        archiveArtifacts artifacts: 'spatial-e2e/src/e2e/test-results/**, spatial-e2e/src/e2e/playwright-report/**', allowEmptyArchive: true
    }
}

def spatialPlaywrightSh() {
    sh """
        set -eu
        set +x
        rm -rf spatial-e2e 2>/dev/null || docker run --rm -v "${env.WORKSPACE}:/w" alpine rm -rf /w/spatial-e2e
        mkdir -p spatial-e2e
        git clone -q --depth 1 --branch "${params.E2E_SPATIAL_REF}" https://github.com/living-atlases/spatial-hub.git spatial-e2e/src
        # The hub URL comes from the manifest the deployment writes on the first target host
        # (fetched here so the stage also runs on its own, against an already-running stack).
        TH="${env.TARGET_HOSTS.tokenize()[0]}"
        if [ "\$TH" = "localhost" ] || [ "\$TH" = "127.0.0.1" ]; then cat /data/docker-compose/e2e-targets.json > spatial-e2e/e2e-targets.json
        else ssh -o BatchMode=yes -o StrictHostKeyChecking=no "\$TH" "cat /data/docker-compose/e2e-targets.json" > spatial-e2e/e2e-targets.json; fi
        BASE_URL="\$(python3 -c 'import json,sys; t=json.load(open("spatial-e2e/e2e-targets.json")); print(t["services"]["spatial"].rstrip("/"))')"
        echo "Spatial hub under test: \$BASE_URL"
        PWFILE="${env.INVENTORY_DIR}/lademo-local-passwords.ini"
        if [ -f "\$PWFILE" ]; then
            export E2E_USER="\$(sed -nE 's/^[[:space:]]*cas_first_admin_email[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
            export E2E_PASSWORD="\$(sed -nE 's/.*random password:[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
        else
            echo "WARN: \$PWFILE not found; the login specs will fail"
        fi
        # Image tag = the @playwright/test version pinned in the spatial-hub lockfile.
        docker run --rm --ipc=host -v "${env.WORKSPACE}/spatial-e2e/src/e2e:/e2e" -w /e2e \\
            -e BASE_URL="\$BASE_URL" -e E2E_REMOTE=1 -e CI=1 -e E2E_USER -e E2E_PASSWORD -e PLAYWRIGHT_JUNIT_OUTPUT_NAME=/e2e/test-results/junit.xml \\
            mcr.microsoft.com/playwright:v1.64.0-noble \\
            sh -c 'rc=0; npm ci && npx playwright test --project=api --project=browser --reporter=list,junit || rc=\$?; chown -R \$(stat -c %u:%g /e2e) /e2e; exit \$rc'
    """
}

// Trivy scan stage body, outside pipeline{} like renderSpike(): the declarative block sits
// at the JVM 64 KB method limit (#479: "Method too large" when it was inline).
def trivyScan() {
    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
    sh 'rm -rf trivy-reports && mkdir -p trivy-reports'
    def jobs = [:]
    for (h in hosts) {
        def targetHost = h
        jobs[targetHost] = {
            sh("""
                set -eu
                d="trivy-reports/${targetHost}"
                mkdir -p "\$d"
                if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                    bash scripts/trivy-ci-collect.sh | tar -C "\$d" -xf -
                else
                    ssh ${targetHost} bash -s < scripts/trivy-ci-collect.sh | tar -C "\$d" -xf -
                fi
            """.stripIndent())
        }
    }
    // A host that cannot be reached is a finding for the summary below, not a FAILURE.
    // ~15 images per host and a cold DB cache on a CLEAN_MACHINE build; a hung scan
    // must not hold the build, and a timeout here is UNSTABLE like any other finding.
    catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
        timeout(time: 60, unit: 'MINUTES') { parallel jobs }
    }
    archiveArtifacts artifacts: 'trivy-reports/**', allowEmptyArchive: true
    catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
        sh 'bash scripts/trivy-ci-summary.sh trivy-reports'
    }
}

// Runs in the 'Trivy scan' stage after trivyScan(), under RUN_TRIVY: a stage and a parameter
// of its own would grow pipeline{}, which sits at the JVM 64 KB method limit (#479).
// Every running container on every host: system bundle, JVM cacerts and Node roots must not
// hold a root distrusted after a CA compromise (eMudhra, 2026-10-17). UNSTABLE, never FAILURE:
// third-party base images can lag behind the distro fix for days.
def caDistrustCheck() {
    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
    sh 'rm -rf ca-distrust && mkdir -p ca-distrust'
    for (h in hosts) {
        def targetHost = h
        // An unreachable host is UNSTABLE, like in trivyScan(); its missing report shows below.
        catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
            sh("""
                set -eu
                if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                    bash scripts/ca-distrust-ci-collect.sh > "ca-distrust/${targetHost}.tsv"
                else
                    ssh ${targetHost} bash -s < scripts/ca-distrust-ci-collect.sh > "ca-distrust/${targetHost}.tsv"
                fi
            """.stripIndent())
        }
    }
    archiveArtifacts artifacts: 'ca-distrust/**', allowEmptyArchive: true
    catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
        sh 'bash scripts/ca-distrust-ci-summary.sh ca-distrust'
    }
}

// 'Hot Redeploy Test' stage body, outside pipeline{}: the declarative block is at the JVM 64 KB
// method limit (#479/#480 "Method too large").
def hotRedeployTest() {
    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)

    // --- Phase A: seed canaries, snapshot containers, start nginx probe (per host) ---
    for (h in hosts) {
        def targetHost = h
        sh("""
            set -eu
            phase_a=\$(cat <<'EOF'
            set -eu
            echo "==> [redeploy-test] Phase A on \$(hostname)"
            # File canary in /data (outside compose-managed dirs)
            date -u +%s | sudo tee /data/.redeploy-canary >/dev/null
            # MySQL canary: own throwaway schema, no app tables touched.
            # Root password comes from the container env — never leaves the host.
            if sudo docker ps --format '{{.Names}}' | grep -qx la_mysql; then
                sudo docker exec la_mysql sh -c 'mysql -uroot -p"\$MYSQL_ROOT_PASSWORD" -e "
                  CREATE DATABASE IF NOT EXISTS redeploy_canary;
                  CREATE TABLE IF NOT EXISTS redeploy_canary.t (id INT PRIMARY KEY, ts BIGINT);
                  REPLACE INTO redeploy_canary.t VALUES (1, UNIX_TIMESTAMP());"'
                echo "mysql canary seeded"
            fi
            # Snapshot running la_* containers: name, immutable ID, and health state.
            # A container that is UNHEALTHY before the redeploy is allowed to be recreated
            # (the redeploy heals it: pre-deploy cleanup removes unhealthy la_* and compose
            # up recreates it fresh), so Phase C enforces a stable ID only for containers
            # that were NOT unhealthy here.
            sudo docker ps --filter "name=la_" --format '{{.Names}} {{.ID}}' | while read -r nm cid; do
                h=\$(sudo docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "\$nm" 2>/dev/null || echo none)
                echo "\$nm \$cid \$h"
            done | sort > /tmp/redeploy-before.txt
            wc -l /tmp/redeploy-before.txt
            # Availability probe against local nginx (1s cadence) while the redeploy runs.
            # We classify by curl exit code, NOT just success/fail, to separate the real
            # contract (did nginx stop ACCEPTING connections? => DOWN) from mere slowness
            # under the redeploy's CPU storm (image build + up of ~30 containers + restarts
            # => SLOW). A graceful reload never refuses a connection; a recreate does. So:
            #   rc 0                -> OK   (served, even a 502 counts as "nginx is up")
            #   rc 7/28/35/56       -> DOWN (connection refused/reset/SSL handshake failed:
            #                                nginx not listening = real downtime)
            #   rc 28 (timeout)     -> SLOW (host saturated but nginx still up; informational)
            # --max-time 5 gives a wide margin so a slow-but-served request is not miscounted.
            # Each sample is stamped 'HH:MM:SS CLASS rc' so Phase C can pinpoint WHEN the
            # refusals happen (during compose up? nginx reload? converge restarts?) and
            # cross-reference with the playbook timeline.
            sudo rm -f /tmp/redeploy-probe.stop /tmp/redeploy-probe.log
            if sudo docker ps --format '{{.Names}}' | grep -qx la_nginx; then
                nohup bash -c 'while [ ! -f /tmp/redeploy-probe.stop ]; do
                    curl -sk -o /dev/null --max-time 5 https://127.0.0.1/; rc=\$?
                    ts=\$(date -u +%H:%M:%S)
                    case "\$rc" in
                        0)  echo "\$ts OK 0" ;;
                        28) echo "\$ts SLOW 28" ;;
                        *)  echo "\$ts DOWN \$rc" ;;
                    esac
                    sleep 1
                done >> /tmp/redeploy-probe.log' >/dev/null 2>&1 &
                echo "nginx probe started"
            fi
EOF
            )
            if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                bash -c "\$phase_a"
            else
                echo "\$phase_a" | ssh -o BatchMode=yes ${targetHost} bash -s
            fi
        """.stripIndent())
    }

    // --- Phase B: re-run the playbooks, same invocation as 'Run Playbooks', NO cleaning ---
    def inventoryArg = "-i ${INVENTORY_DIR}/lademo-inventory.ini"
    if (fileExists("${INVENTORY_DIR}/lademo-local-extras.ini")) {
        inventoryArg += " -i ${INVENTORY_DIR}/lademo-local-extras.ini"
    }
    if (fileExists("${INVENTORY_DIR}/lademo-local-passwords.ini")) {
        inventoryArg += " -i ${INVENTORY_DIR}/lademo-local-passwords.ini"
    }
    // Data hubs: the portal inventory declares their groups empty and only
    // <pkg>-inventories/<pkg>-inventory.ini fills them, so without these la-compose
    // resolves no alias and drops the hub (build #397: green, hubs: []).
    def hubInventoryArg = sh(returnStdout: true,
        script: "bash '${WORKSPACE}/scripts/hub-inventory-args.sh' '${INVENTORY_PARENT_DIR}' '${INVENTORY_DIR}'").trim()
    if (hubInventoryArg) {
        inventoryArg += " " + hubInventoryArg
        echo "Data hub inventories: ${hubInventoryArg}"
    }
    // Same skip list (params + active topology): a different set would
    // legitimately add/remove services and invalidate the
    // container-stability assertion below.
    def skipArg = ''
    def skipList = []
    if (params.SKIP_SERVICES?.trim()) { skipList += params.SKIP_SERVICES.tokenize(',') }
    if (env.TOPOLOGY_SKIP_SERVICES?.trim()) { skipList += env.TOPOLOGY_SKIP_SERVICES.tokenize(',') }
    skipList = skipList.collect { it.trim() }.findAll { it }.unique()
    def extraMap = (skipList ? [skip_services: skipList] : [:]) + spatialOverrideVars() + topologyExtraVars()
    if (spatialOverrideVars()) { echo "Spatial overrides: ${spatialOverrideVars()}" }
    if (topologyExtraVars()) { echo "Topology overrides: ${topologyExtraVars()}" }
    if (extraMap) {
        skipArg = " --extra-vars '" + groovy.json.JsonOutput.toJson(extraMap) + "'"
    }
    sh """
        set -eu
        export PATH="${VENV_DIR}/bin:\$PATH"
        export ANSIBLE_ROLES_PATH="${WORKSPACE}/ala-install/ansible/roles:${WORKSPACE}/roles"
        export ANSIBLE_FORCE_COLOR=true
        export ANSIBLE_STDOUT_CALLBACK=yaml
        export ANSIBLE_HOST_KEY_CHECKING=False
        # Per-task timings in the log and a top-40 at the end;
        # scripts/profile-build-log.py reads the same log offline.
        export ANSIBLE_CALLBACKS_ENABLED=ansible.posix.profile_tasks,ansible.posix.timer
        export PROFILE_TASKS_TASK_OUTPUT_LIMIT=40
        echo "[redeploy-test] Re-running site.yml over the live stack (no clean)..."
        ansible-playbook playbooks/site.yml ${inventoryArg} --limit docker_compose --extra-vars "auto_deploy=true"${skipArg} -v
    """

    // --- Phase C: assert canaries intact, zero probe failures, stable containers ---
    for (h in hosts) {
        def targetHost = h
        sh("""
            set -eu
            phase_c=\$(cat <<'EOF'
            set -eu
            echo "==> [redeploy-test] Phase C on \$(hostname)"
            rc=0
            # Stop the probe and judge availability
            sudo touch /tmp/redeploy-probe.stop; sleep 2
            if [ -f /tmp/redeploy-probe.log ]; then
                total=\$(wc -l < /tmp/redeploy-probe.log)
                down=\$(grep -c DOWN /tmp/redeploy-probe.log || true)
                slow=\$(grep -c SLOW /tmp/redeploy-probe.log || true)
                echo "nginx probe: \$down down (refused/reset) / \$slow slow (>5s) / \$total samples"
                # Diagnostic: show WHEN the refusals happened (collapsed to contiguous
                # windows) so we can line them up against the playbook timeline.
                if [ "\$down" -gt 0 ]; then
                    echo "-- DOWN samples (ts CLASS rc) --"
                    grep DOWN /tmp/redeploy-probe.log
                    echo "-- probe head/tail --"
                    head -1 /tmp/redeploy-probe.log; tail -1 /tmp/redeploy-probe.log
                fi
                # Only connection refusal/reset counts as downtime — nginx stopped accepting
                # connections (a recreate/stop). SLOW = host saturated but nginx still serving.
                if [ "\$down" -gt 0 ]; then echo "FAIL: nginx refused connections during redeploy (\$down samples)"; rc=1; fi
            fi
            # File canary
            if sudo test -f /data/.redeploy-canary; then
                echo "PASS: file canary preserved"
            else
                echo "FAIL: file canary deleted (/data was touched!)"; rc=1
            fi
            # MySQL canary
            if sudo docker ps --format '{{.Names}}' | grep -qx la_mysql; then
                n=\$(sudo docker exec la_mysql sh -c 'mysql -N -uroot -p"\$MYSQL_ROOT_PASSWORD" -e "SELECT COUNT(*) FROM redeploy_canary.t;"' 2>/dev/null || echo 0)
                if [ "\$n" = "1" ]; then echo "PASS: mysql canary preserved"; else echo "FAIL: mysql canary lost (count=\$n)"; rc=1; fi
            fi
            # Every container that was running AND not-unhealthy BEFORE must still run
            # with the SAME ID. Containers that were unhealthy before are allowed to be
            # recreated (the redeploy heals them), so they are skipped here — this keeps
            # the contract test focused on healthy containers and decouples it from the
            # OIDC boot-ordering churn (collectory/logger/spatial-hub can boot unhealthy).
            sudo docker ps --filter "name=la_" --format '{{.Names}} {{.ID}}' | sort > /tmp/redeploy-after.txt
            while read -r name id health; do
                if [ "\$health" = "unhealthy" ]; then
                    echo "SKIP: \$name was unhealthy before redeploy (recreation allowed)"; continue
                fi
                if ! grep -q "^\$name \$id\$" /tmp/redeploy-after.txt; then
                    echo "FAIL: container \$name was recreated or stopped (was \$id)"; rc=1
                fi
            done < /tmp/redeploy-before.txt
            [ "\$rc" -eq 0 ] && echo "PASS: all pre-existing containers untouched"
            # Cleanup canaries and probe artifacts
            sudo rm -f /data/.redeploy-canary /tmp/redeploy-probe.stop /tmp/redeploy-probe.log /tmp/redeploy-before.txt /tmp/redeploy-after.txt
            if sudo docker ps --format '{{.Names}}' | grep -qx la_mysql; then
                sudo docker exec la_mysql sh -c 'mysql -uroot -p"\$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS redeploy_canary;"' || true
            fi
            exit \$rc
EOF
            )
            if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                bash -c "\$phase_c"
            else
                echo "\$phase_c" | ssh -o BatchMode=yes ${targetHost} bash -s
            fi
        """.stripIndent())
    }
    echo "✓ Hot redeploy test passed: no data loss, no nginx downtime, containers stable"
}

pipeline {
    agent any

    tools {
        nodejs 'node-22'
    }

    options {
        disableConcurrentBuilds()
        timestamps()
        ansiColor('xterm')
    }

    environment {
        // Effective TARGET_HOSTS is resolved in the 'Resolve topology' stage
        // (declarative environment{} vars cannot be reassigned from script, so the
        // default lives under a different name). A job-level TARGET_HOSTS env
        // override still wins.
        DEFAULT_TARGET_HOSTS = "gbif-es-docker-cluster-2023-1 gbif-es-docker-cluster-2023-2 gbif-es-docker-cluster-2023-3"
        // Only for the topologies that ask for more hosts: the default build never touches it.
        EXTRA_TARGET_HOSTS = "gbif-es-docker-cluster-2026-4"

        BASE_DIR = "${env.HOME}/ala-install-docker-tests"
        GENERATOR_DIR = "${BASE_DIR}/generator-living-atlas"
        
        INVENTORY_PARENT_DIR = "${BASE_DIR}/lademo"
        INVENTORY_DIR = "${INVENTORY_PARENT_DIR}/lademo-inventories"

        VENV_DIR = "${BASE_DIR}/.venv-ansible"

        GENERATOR_GIT_URL = "https://github.com/living-atlases/generator-living-atlas.git"

        // Hosts the destructive cleanup stages are allowed to touch (disposable CI machines).
        CLEAN_HOSTS_ALLOW_REGEX = 'gbif-es-docker-cluster-.*|la-mh-[0-9]+|docker-[0-9]+|localhost|127\\.0\\.0\\.1'
    }

    parameters {
        booleanParam(
            name: 'FORCE_REDEPLOY',
            defaultValue: true,
            description: 'Run inventories + redeploy even if no changes are detected'
        )
        booleanParam(
            name: 'CLEAN_MACHINE',
            defaultValue: true,
            description: 'Wipe /data (except lost+found) and purge Docker before running'
        )
        booleanParam(
            name: 'ONLY_CLEAN',
            defaultValue: false,
            description: 'Only clean machines and stop'
        )
        choice(
            name: 'TOPOLOGY',
            choices: ['default', '3host-alt', '2host', '1host', '1host-replicas', 'biocollect-4host'],
            description: 'Deployment topology. default = the la-toolkit-synced layout (current 3-host split, untouched). Any other value applies topologies/<name>.placement.json over the agent\'s .yo-rc (backed up and restored on the next default build), trims TARGET_HOSTS to the variant\'s host count, merges its skip_services and passes its optional extra_vars as --extra-vars (1host-replicas uses them to run namematching-service with 2 replicas). MANUAL BUILDS ONLY — SCM-triggered builds refuse non-default topologies. Remember to point the external front proxy per topologies/README.md (scripts/apply-topology.py proxy-map) before/after.'
        )
        string(
            name: 'GENERATOR_BRANCH',
            defaultValue: 'master',
            description: 'Branch of generator-living-atlas to use'
        )
        booleanParam(
            name: 'AUTO_DEPLOY',
            defaultValue: true,
            description: 'Automatically start containers after generating configuration'
        )
        string(
            name: 'SKIP_SERVICES',
            // Legacy-service support: doi-service, sds, sensitive-data-service ENABLED (all legacy).
            //  - doi-service: runs against a dedicated ES7 sidecar (doi-elasticsearch) and waits for
            //    it to be healthy (grails-elasticsearch transport client, gone in ES8; shared is ES8).
            //  - sds: legacy sds-webapp2 (livingatlases/sds-webapp2). sds_version must be a PUBLISHED
            //    tag (1.7.1/1.7.0/1.6.4); the old 1.6.2 pin has no image. Verified healthy (CI #325).
            //  - sensitive-data-service: LEGACY atlasoflivingaustralia/ala-sensitive-data-service
            //    (matches the namematching-20210811 index). Its sds data files are repaired at
            //    deploy time and species category/zone refs normalized; verified healthy.
            //  - sds-static-home stays skipped (nextgen static home, not part of this workstream).
            // Add a token back here (or via the build param) to skip a service if it turns CI red.
            defaultValue: 'sds-static-home',
            description: 'Comma-separated inventory groups to skip (temporary: immature/crash-looping services). Empty to deploy everything.'
        )
        string(
            name: 'SPATIAL_HUB_VERSION',
            defaultValue: '',
            description: 'Temporary test: spatial-hub image tag to deploy instead of the inventory one (e.g. es-dev-4cd95db). Empty = inventory.'
        )
        string(
            name: 'SPATIAL_SERVICE_VERSION',
            defaultValue: '',
            description: 'Temporary test: spatial-service image tag to deploy instead of the inventory one (e.g. es-dev-c67bc61). Empty = inventory.'
        )
        booleanParam(
            name: 'SPATIAL_SERVICE_BS5',
            defaultValue: false,
            description: 'Set spatial_service_bootstrap5=true (spatial-service 3.2+ admin pages use the Bootstrap 5 branding at <branding>/bs5).'
        )
        booleanParam(
            name: 'RUN_E2E_SPATIAL',
            defaultValue: true,
            description: 'Run the spatial-hub Playwright e2e (read-only smoke subset + real CAS login) against the deployed spatial hub. Report-only unless E2E_BLOCKING.'
        )
        string(
            name: 'E2E_SPATIAL_REF',
            defaultValue: 'test/e2e-playwright',
            description: 'Branch or tag of living-atlases/spatial-hub whose e2e/ directory is run by RUN_E2E_SPATIAL.'
        )
        booleanParam(
            name: 'RUN_TRIVY',
            defaultValue: true,
            description: 'Trivy scan of the running images on every host. UNSTABLE on CISA KEV or scanner failure, never FAILURE.'
        )
        booleanParam(
            name: 'RUN_E2E',
            defaultValue: true,
            description: 'Run post-deploy verification (Gatus health gate + Cypress smoke). Report-only.'
        )
        booleanParam(
            name: 'E2E_BLOCKING',
            defaultValue: false,
            description: 'If true, a verification failure fails the build. If false, it only marks the stage UNSTABLE.'
        )
        booleanParam(
            name: 'ENABLE_AUTH_TESTS',
            defaultValue: true,
            description: 'Include the CAS/OIDC login smoke test. Logs in as the CAS admin, with credentials read from the inventory local-passwords.ini (email var + the plaintext password left in a comment).'
        )
        booleanParam(
            name: 'TEST_REDEPLOY',
            defaultValue: false,
            description: 'Hot-redeploy integrity test: after the green deploy, seed canary data (file + MySQL row), snapshot container IDs, start an nginx availability probe, re-run the playbooks WITHOUT cleaning, and assert nothing was destroyed, no downtime, and unchanged services kept their containers. Adds one full playbook run to the build.'
        )
        booleanParam(
            name: 'RUN_AIRFLOW_INGEST',
            defaultValue: true,
            description: 'Run the Airflow ingestion e2e: ingest a tiny fixed DwCA through the real pipeline and assert records in Solr + biocache. Runs against the ALREADY-RUNNING stack (independent of redeploy) — set this true with FORCE_REDEPLOY=false to test ingestion without a full deploy. Report-only unless E2E_BLOCKING. The ingested data also seeds the Cypress biocache/species suites.'
        )
        booleanParam(
            name: 'INGEST_MEDIUM_DATASET',
            defaultValue: true,
            description: 'Ingest a real medium DwCA (~2k occurrences, fetched from the GBIF.es IPT) instead of the 8-record fixture. Eight records only prove a stage RAN; a few thousand real ones prove it PROCESSED something -- partitioning, heap, and the messiness of real field values. Falls back to the committed fixture automatically if the download fails, so a publisher outage never reds the build.'
        )
        booleanParam(
            name: 'RUN_BIE_IMPORT',
            defaultValue: true,
            description: 'Run the bie-index taxonomy import e2e: stage a tiny fixed checklist DwCA into import.taxonomy.dir, trigger the real import through /api/services/all, promote the offline index to live by crossing the Solr aliases, and assert a species search actually returns taxa. Nothing else in the chain ever populates the bie index, so without this the species suite is green over an empty index (living-atlases/la-toolkit#28). Report-only unless E2E_BLOCKING. Turning it off leaves a deployment with no species data, which is a supported state.'
        )
        booleanParam(
            name: 'RUN_LISTS_SEED',
            defaultValue: true,
            description: 'Run the Cypress species-list mutation spec (6-lists/manage.cy.ts): create one species list through the real Upload UI, unless a list with that name already exists. Nothing else in the chain ever populates a species list, so without this Gatus\'s "lists count" Data check stays red on a supported, data-less deployment. Independent of RUN_AIRFLOW_INGEST/RUN_BIE_IMPORT. Report-only unless E2E_BLOCKING.'
        )
        booleanParam(
            name: 'GATUS_ALL_BLOCKING',
            defaultValue: true,
            description: 'Total-green gate: after every seed stage, EVERY Gatus endpoint (all groups: vhosts, Hosts, DNS, TLS certs, Deep and Data checks) must be green. If true, one red endpoint fails the build; if false, it only marks it UNSTABLE. Runs under the same conditions as the Data checks gate.'
        )
        booleanParam(
            name: 'PROBE_HUB_COLD_START',
            defaultValue: false,
            description: 'EXPERIMENT (never fails the build): on a data-less stack, settle whether biocache-hub\'s cold-start 500 on /occurrences/search needs DATA or is just an initialisation defect a restart clears. Restarts biocache-hub once and prints a verdict. Only meaningful with RUN_AIRFLOW_INGEST=false on a CLEAN_MACHINE build — it refuses to run against an index that already holds records. See gh-8.'
        )
        booleanParam(
            name: 'BUNDLE_SPIKE',
            defaultValue: false,
            description: 'MEASUREMENT (never fails the build, at most UNSTABLE): on the stack already deployed, capture a bundle (rendered compose dir + config bind sources) and time applying it without Ansible: live (restore, pull, up, health = redeploy floor), then down + cold (= new-portal floor, without the init steps). Prints BUNDLE-TIMING lines. Without FORCE_REDEPLOY it neither cleans nor redeploys: it runs against the stack the previous build left.'
        )
        booleanParam(
            name: 'APPLY_SPIKE',
            defaultValue: false,
            description: 'Apply spike (never fails the build, at most UNSTABLE): render and export every host\'s bundle on the agent, then apply it WITHOUT Ansible (scripts/bundle/la-bundle-apply.sh) to the running stack: a no-change apply (no restart, no container replaced), a controlled config change on the first host (only its service restarts) and the revert, then the total-green gate. Prints BUNDLE-TIMING lines. Without FORCE_REDEPLOY it neither cleans nor redeploys.'
        )
        booleanParam(
            name: 'RENDER_SPIKE',
            defaultValue: false,
            description: 'MEASUREMENT (never fails the build, at most UNSTABLE): render every docker_compose host into a throwaway container on the agent (playbooks/bundle-render.yml, no deploy, the real hosts are only read), then compare, by path and hash only, each rendered bundle with the one captured from the deployed host. Prints BUNDLE-TIMING and BUNDLE-COMPARE lines. Without FORCE_REDEPLOY it neither cleans nor redeploys.'
        )
    }

    stages {
        // Resolve TOPOLOGY before anything destructive: trims TARGET_HOSTS to the
        // variant's host count (unused VMs are never cleaned nor deployed to) and
        // exposes the variant's skip_services for the deploy stages. Non-default
        // topologies are gated to MANUAL builds so a plain push can never redeploy
        // the cluster with an alternative layout.
        stage('Resolve topology') {
            steps {
                script {
                    def topo = params.TOPOLOGY ?: 'default'
                    env.TOPOLOGY_SKIP_SERVICES = ''
                    env.TOPOLOGY_EXTRA_VARS = ''
                    if (!env.TARGET_HOSTS?.trim()) {
                        env.TARGET_HOSTS = env.DEFAULT_TARGET_HOSTS
                    }
                    if (topo != 'default') {
                        if (currentBuild.getBuildCauses('hudson.triggers.SCMTrigger$SCMTriggerCause')) {
                            error("SAFETY: TOPOLOGY=${topo} is only allowed on manually triggered builds — an SCM-triggered build must deploy the default topology.")
                        }
                        def placementFile = "topologies/${topo}.placement.json"
                        if (!fileExists(placementFile)) {
                            error("TOPOLOGY=${topo}: ${placementFile} not found")
                        }
                        def allHosts = "${env.TARGET_HOSTS} ${env.EXTRA_TARGET_HOSTS}".trim().split(/\s+/)
                        def hostCount = sh(returnStdout: true,
                            script: "python3 -c \"import json; print(len(json.load(open('${placementFile}'))['hosts']))\"").trim().toInteger()
                        if (hostCount > allHosts.size()) {
                            error("TOPOLOGY=${topo} needs ${hostCount} hosts but TARGET_HOSTS only has ${allHosts.size()}")
                        }
                        // Sandbox-safe host slice (Groovy's Object[].take() is not
                        // whitelisted in the Jenkins script sandbox): index-loop instead.
                        def picked = []
                        for (int i = 0; i < hostCount; i++) { picked.add(allHosts[i]) }
                        env.TARGET_HOSTS = picked.join(' ')
                        env.TOPOLOGY_SKIP_SERVICES = sh(returnStdout: true,
                            script: "python3 -c \"import json; print(','.join(json.load(open('${placementFile}')).get('skip_services', [])))\"").trim()
                        // Optional per-topology ansible vars, flattened to key=value (see
                        // topologyExtraVars). A bool prints as True/False in python, and ansible
                        // would read that as a string, so lower it.
                        env.TOPOLOGY_EXTRA_VARS = sh(returnStdout: true,
                            script: "python3 -c \"import json; d = json.load(open('${placementFile}')).get('extra_vars', {}); print(','.join('%s=%s' % (k, str(v).lower() if isinstance(v, bool) else v) for k, v in d.items()))\"").trim()
                        currentBuild.description = "TOPOLOGY=${topo} (${hostCount} hosts)"
                        echo "TOPOLOGY=${topo}: TARGET_HOSTS=${env.TARGET_HOSTS} topology skip_services=${env.TOPOLOGY_SKIP_SERVICES} topology extra_vars=${env.TOPOLOGY_EXTRA_VARS}"
                        echo "REMINDER: the external front proxy must route the public vhosts per this variant (scripts/apply-topology.py proxy-map — see topologies/README.md)."
                    }
                }
            }
        }

        stage('Clean machines') {
            // Never wipe in ingest-only mode (RUN_AIRFLOW_INGEST without FORCE_REDEPLOY), even if
            // CLEAN_MACHINE is left at its default true — the intent there is to test the ingest
            // against the live stack, not to destroy it.
            // Same for a bundle-spike-only run (BUNDLE_SPIKE without FORCE_REDEPLOY): it measures
            // the stack the previous build left.
            when { expression { (params.CLEAN_MACHINE || params.ONLY_CLEAN) && !(params.RUN_AIRFLOW_INGEST && !params.FORCE_REDEPLOY) && !((params.BUNDLE_SPIKE || params.RENDER_SPIKE || params.APPLY_SPIKE) && !params.FORCE_REDEPLOY) } }
            steps {
                script {
                    assertDisposableHosts(env.TARGET_HOSTS, env.CLEAN_HOSTS_ALLOW_REGEX)
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    
                    // Pre-scan SSH keys for remote hosts
                    for (h in hosts) {
                        if (h != 'localhost' && h != '127.0.0.1') {
                            sh("""
                                set +e
                                ssh-keygen -f "\$HOME/.ssh/known_hosts" -R "${h}" >/dev/null 2>&1
                                ip=\$(ssh -G "${h}" | awk '/^hostname /{print \$2; exit}')
                                if [ -n "\$ip" ]; then
                                    ssh-keygen -f "\$HOME/.ssh/known_hosts" -R "\$ip" >/dev/null 2>&1
                                    ssh-keyscan -H "\$ip" >> "\$HOME/.ssh/known_hosts" 2>/dev/null
                                fi
                                ssh-keyscan -H "${h}" >> "\$HOME/.ssh/known_hosts" 2>/dev/null
                                set -e
                            """.stripIndent())
                        }
                    }

                    def jobs = [:]
                    for (h in hosts) {
                        def targetHost = h
                        jobs[targetHost] = {
                            sh("""
                                set -eu
                                def_clean_script=\$(cat <<'EOF'
                                set -eu
                                echo "==> Cleaning on \$(hostname)"
                                
                                # 1. Stop and clean Docker state (keep images for speed)
                                if command -v docker >/dev/null 2>&1; then
                                    echo "Cleaning Docker state (preserving images for cache)..."
                                    
                                    # Stop all running containers
                                    if [ -d /data/docker-compose ]; then
                                        echo "  - Stopping compose containers..."
                                        sudo find /data/docker-compose -maxdepth 2 -name "docker-compose.yml" -execdir docker compose down -v \\; || true
                                    fi
                                    
                                    # Remove phantom containers in terminal states (prevents accumulation)
                                    echo "  - Removing exited and created containers..."
                                    sudo docker ps -aq -f 'status=exited' | xargs -r sudo docker rm -f 2>/dev/null || true
                                    sudo docker ps -aq -f 'status=created' | xargs -r sudo docker rm -f 2>/dev/null || true

                                    # CLEAN_MACHINE must truly wipe the datastores: `docker compose down -v`
                                    # does NOT remove external:true volumes, so la_mysql-data / la_mongodb-data /
                                    # la_ala-i18n-data persisted across "clean" deploys (emmet stayed 0900 since
                                    # 2026-02, masking schema/init changes). Force-remove them here. Scoped to
                                    # these small auth/i18n datastores by name; solr/cassandra volumes (other
                                    # names / hosts) are intentionally NOT wiped to avoid expensive re-index.
                                    echo "  - Force-removing external datastore volumes (mysql/mongo/i18n)..."
                                    sudo docker rm -f la_mysql la_mongodb la_ala-i18n 2>/dev/null || true
                                    sudo docker volume rm -f la_mysql-data la_mongodb-data la_ala-i18n-data 2>/dev/null || true

                                    # Clean BuildKit cache and dangling resources
                                    echo "  - Pruning BuildKit cache..."
                                    sudo docker builder prune -af 2>/dev/null || true
                                    
                                    echo "  - Pruning dangling images, volumes, and networks..."
                                    sudo docker system prune -f --volumes 2>/dev/null || true
                                    
                                    # Restart Docker to ensure clean state
                                    echo "  - Restarting Docker daemon..."
                                    sudo systemctl restart docker containerd 2>/dev/null || true
                                    sleep 2
                                fi

                                # 2. Kill unattended-upgrades (safe: CI nodes are being wiped anyway)
                                echo "  - Stopping unattended-upgrades if running..."
                                sudo systemctl stop unattended-upgrades 2>/dev/null || true
                                sudo pkill -9 -x unattended-upgrades 2>/dev/null || true
                                # Wait for dpkg lock-frontend to be released (max 2 min)
                                # flock rc=0 means lock acquired (free), rc=1 means locked
                                i=0
                                while ! sudo flock --nonblock /var/lib/dpkg/lock-frontend true 2>/dev/null; do
                                    i=\$((i+1))
                                    echo "  - dpkg lock held, waiting... (\${i}/24)"
                                    if [ "\$i" -ge 24 ]; then echo "ERROR: dpkg lock busy for too long"; exit 1; fi
                                    sleep 5
                                done
                                echo "  - dpkg lock free, continuing"

                                # 3. Wipe /data (preserving lost+found and var-lib-containerd for volume caching)
                                if [ -d /data ]; then
                                    echo "Cleaning /data directory..."
                                    sudo find /data -mindepth 1 -maxdepth 1 -not -name lost+found -not -name var-lib-containerd -print -exec rm -rf -- {} + || true
                                fi

                                 # 4. Clean docker config but keep images and daemon settings for idempotence
                                 echo "Cleaning Docker config directories..."
                                 sudo rm -rf /etc/docker/certs.d /etc/docker/*.json /etc/systemd/system/docker.service.d || true
                                 sudo rm -f /var/run/docker.sock || true
                                 
                                 # 5. Recreate Docker socket for API connectivity
                                 echo "  - Recreating Docker socket..."
                                 sudo systemctl restart docker.socket 2>/dev/null || true
                                 sleep 1
                                 
                                 # Note: NOT removing /etc/docker/daemon.json or Docker packages
                                 # This preserves Docker installation for faster playbook runs
EOF
                                )

                                if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                                    bash -c "\$def_clean_script"
                                else
                                    echo "\$def_clean_script" | ssh ${targetHost} bash -s
                                fi
                            """.stripIndent())
                        }
                    }
                    parallel jobs
                }
            }
        }

        stage('Unit tests') {
            when { expression { !params.ONLY_CLEAN } }
            steps {
                sh '''
                    set -eu
                    # Several tests here read the ala-install roles. Jenkins' checkout does not
                    # touch the submodule, and a build that fails before 'Prepare environment'
                    # never syncs it, so without this they test a stale ala-install and every
                    # later build fails the same way (#507).
                    git submodule update --init --remote ala-install
                    VENV_MOL="${WORKSPACE}/.venv-molecule"
                    if [ ! -d "$VENV_MOL" ]; then
                        python3 -m venv "$VENV_MOL"
                    fi
                    "$VENV_MOL/bin/pip" install --quiet --upgrade pip
                    # Same ansible/ansible-core as the deploy venv ('Prepare environment'),
                    # from the same constraints file: #432 passed every test on 2.20 and
                    # failed the deploy on 2.17. molecule & co. are pinned there too (26.6+
                    # refuse ansible-core 2.17).
                    "$VENV_MOL/bin/pip" install --quiet -c ansible-constraints.txt \
                        molecule ansible-compat ansible ansible-core
                    "$VENV_MOL/bin/pip" check
                    bash scripts/test-ansible-version-pin.sh --skip-readme "$VENV_MOL"
                    export PATH="$VENV_MOL/bin:$PATH"
                    VENV_MOLECULE="$VENV_MOL" PATH="$VENV_MOL/bin:$PATH" "$VENV_MOL/bin/molecule" test -s unit

                    # Data hub facts. A hub may be SPREAD across compose hosts (records
                    # on one, species and regions on another), and presence is decided
                    # per front-end from the resolved aliases -- get that wrong and a
                    # hub's species are silently never deployed. No inventory, no roles
                    # path, seconds.
                    VENV_MOLECULE="$VENV_MOL" PATH="$VENV_MOL/bin:$PATH" "$VENV_MOL/bin/molecule" test -s multihub

                    # Behavioural half of the health-gate regression (the molecule unit
                    # scenario only asserts the budget arithmetic): one throwaway alpine
                    # container, ~90s, no inventory and no deployed stack.
                    bash scripts/test-wait-for-health-converge.sh

                    # A compose include with no task generating it breaks every compose
                    # command on that host at parse time, which surfaces ~40min into the
                    # deploy as a failed `pull` and takes the host out of the play (#348).
                    # Pure text, runs in ~1s.
                    bash scripts/test-compose-includes.sh

                    # Sibling failure class: the include EXISTS but its guard leaves it out
                    # on a host whose services depend on it. A cas-only host (auth without
                    # collectory or bie-hub) got 'cas depends on undefined service
                    # "wait-for-branding"' and no compose command worked there any more.
                    bash scripts/test-compose-branding-gate.sh

                    # The migration fetch runs as the ssh user except the PostgreSQL block,
                    # which runs as postgres: pg_dump died with "Permission denied" on the
                    # 0700 dump directory and the set came back with the MySQL half only.
                    bash scripts/test-migration-fetch-pg-dir.sh

                    # The CI calls ansible-playbook itself (not ansiblew), so it has to hand
                    # over the data-hub inventories: the portal inventory declares each
                    # hub's groups empty, and with only that one la-compose finds no alias
                    # and drops the hub -- #397 was green with `hubs: []` and no containers.
                    # Pure shell, ~1s.
                    bash scripts/test-hub-inventory-args.sh
                    bash scripts/test-nginx-vhost-loop-var.sh
                    # logger_authorize_ip_list reaches logger's remote_address on a compose
                    # deploy: a stubbed docker around the real migration, ~20s.
                    bash scripts/test-logger-authorize-ips.sh
                    # userdetails_authorize_ip_list reaches emmet's authorised_system on a
                    # compose deploy: without it userdetails 401s every host added to the
                    # stack and the callers stay silent. Stubbed docker, ~20s.
                    bash scripts/test-userdetails-authorize-ips.sh

                    # An ala-bootstrap5 app pointed at the Bootstrap 3 branding renders with
                    # no CSS and nothing fails, so this is the only thing that would catch it.
                    # Static, ~5s.
                    bash scripts/test-branding-bs5-url.sh
                    # The /trove check measures the National Library of Australia's API,
                    # not this stack: it only exists for a portal that configured Trove.
                    # Renders the real gatus template, ~10s.
                    bash scripts/test-gatus-trove-exclude.sh
                    # Bundle spike: capture/apply against a shimmed docker, ~2s.
                    bash scripts/test-bundle-spike.sh
                    # Bundle applier: host-apply/la-bundle-apply against shims, ~3s.
                    bash scripts/test-bundle-apply.sh
                    # la-toolkit fast deploy entry point, ~2s.
                    bash scripts/test-fast-deploy.sh
                    # Branding leaves one image per build: only the unused tags of this
                    # render's own repositories go. Fake docker, ~10s.
                    bash scripts/test-branding-image-cleanup.sh
                    # Data hubs under a path (hub.l-a.site/records) must serve and probe there.
                    bash scripts/test-hub-context-path.sh
                    # The hub healthchecks, executed against a fake curl, go red on a 500 page.
                    bash scripts/test-hub-healthcheck-exec.sh
                    # docker_autoheal: order, grace, hourly cap, probes, deploy marker, and a
                    # replica with no container_name found by its compose label. Fake docker, ~5s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-la-autoheal.sh
                    # namematching_service_replicas: 1 renders as before, 2 drops container_name and
                    # the host port, and replicas without the nginx drop-in do not deploy. ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-namematching-replicas.sh
                    # A placement's optional extra_vars reach ansible with their JSON types
                    # (an Integer replica count, a Boolean drop-in flag), and every other
                    # topology contributes none. Runs the real Jenkinsfile helper. ~5s.
                    bash scripts/test-topology-extra-vars.sh
                    # A data hub shaped like la-toolkit writes one (the portal's placement
                    # cloned in, four front-ends on one path-split vhost) applies on every
                    # variant: the fixture hubs are minimal, so the topology matrix cannot
                    # see this and a build only found out 35 minutes in. ~5s.
                    bash scripts/test-topology-hub-collapse.sh
                    # docker_config_files from a real .ini: per-host placement, mode, idempotency,
                    # i18n overlay and nginx conf.d dests. ~15s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-config-files.sh
                    # The i18n overlay: fragments unchanged without one, each service mounts and
                    # hashes only its <app> dirs, the role and the bundle applier agree. ~20s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-i18n-overlay.sh
                    # postfix.yml quotes its environment: a [host]:port relay or a password with ': '
                    # or '#' broke every compose command of the host (gbif.es -3). ~2s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-postfix-env-quoting.sh
                    # The post-up relay check against a real boky/postfix that dropped its relay
                    # (gbif.es -3): one restart fixes it, a wrong relay fails. Skips without Docker. ~1 min.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-postfix-relay-check.sh
                    # The default boky/postfix tag: Debian with nc for the healthcheck, libbrotli1 fixed
                    # (CVE-2026-111497), healthy after a restart and a recreate. Skips without Docker. ~1 min.
                    bash scripts/test-postfix-image.sh
                    # The deploy marker goes away on a failed deploy too, or autoheal/GC/trivy stand
                    # down for 6 h on the host that failed. ~5s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-deploy-marker-cleanup.sh
                    # Gatus page checks ask like a browser (Accept-Language), or a Grails app that 500s
                    # only for browsers stays green (TASK-94, #495). Ansible render, ~5s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-gatus-extra-checks.sh
                    # Legacy sds: its name index mounted, a healthcheck that sees the uninitialised
                    # finder, the index task under Ansible with a local tarball (TASK-95). ~15s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-sds-webapp-nameindex.sh
                    # One corrupt name index download must be retried, not drop the host from the
                    # play (#505). The real get_url task against a local server, ~5s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-nameindex-download-retry.sh
                    # The post-ingest hub restart must cover data hubs too, not only the portal.
                    bash scripts/test-refresh-biocache-fields.sh
                    # The e2e ingest must put its dataset in every data hub, or the hubs show no records.
                    bash scripts/test-e2e-hub-seed.sh
                    # The species group files must be passed under the names ala-install reads today.
                    bash scripts/test-species-groups-files.sh
                    # The restart-on-config-change must find a container whose name is not la_<service>.
                    bash scripts/test-config-restart-container-name.sh
                    bash scripts/test-geoserver-fallback-layers.sh
                    bash scripts/test-geoserver-url-check.sh
                    # geonetwork < 3.12.12 ships log4j 2.7 + JndiLookup (Log4Shell): default and pin guard.
                    ANSIBLE_PLAYBOOK="$VENV_MOL/bin/ansible-playbook" bash scripts/test-geonetwork-image-tag.sh
                    # GeoNetwork stays off the public vhost unless geonetwork_public is true.
                    ANSIBLE_PLAYBOOK="$VENV_MOL/bin/ansible-playbook" bash scripts/test-geonetwork-public.sh

                    # Solr 8 < 8.11.1 ships Log4Shell and logs every user query: a vulnerable 8.x pin must
                    # render as the patched 8.x image. Real template + role defaults, ~15s.
                    ANSIBLE_PLAYBOOK="$VENV_MOL/bin/ansible-playbook" bash scripts/test-solr-image-tag.sh

                    # Published ports name their bind address (a bare port binds 0.0.0.0 past ufw) and no
                    # Dropwizard admin port is published. Static, ~1s.
                    bash scripts/test-published-ports-private.sh
                    # spatial-hub compares lists.version with ints: a quoted one empties the list picker.
                    bash scripts/test-spatial-hub-lists-version.sh
                    # The pre-deploy ALA-host guard classifies what it must: planted ALA service
                    # and test hosts are findings, declared fallbacks and docs links are not. ~1s.
                    PYTHON="$VENV_MOL/bin/python3" bash scripts/test-config-baseline-ala-hosts.sh

                    # `JAVA_OPTS: ${<SERVICE>_JAVA_OPTS}` REPLACES the image's own ENV
                    # rather than adding to it, so a -D missing from .env is simply not
                    # passed. Since la-docker-images#3 that includes spring.config, and a
                    # service would start with none of its /data/<artifact>/config
                    # overrides. Renders the template, ~1s.
                    bash scripts/test-java-opts-env.sh

                    # Java4Shell (CVE-2026-114938): every JVM 17+ service carries
                    # JAVA_TOOL_OPTIONS=-XX:-UseBASE64Intrinsics, and no JDK 8 one does (it aborts).
                    # Renders the templates, ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-java4shell-flag.sh
                    bash scripts/test-nginx-h2-cve.sh
                    # certs-init leaves the l-a.site private key 0600 (also over an old 0644 one),
                    # and cert-validator and a real nginx still read it and serve TLS. ~15s.
                    ANSIBLE_PLAYBOOK="$VENV_MOL/bin/ansible-playbook" bash scripts/test-certs-init-privkey.sh
                    # bie_index_argument_blocking, rendered through nginx_vhost into a real
                    # nginx and probed: small pages pass, anything else is a 403. ~5s.
                    bash scripts/test-bie-index-arg-bounds.sh
                    # geoserver_nginx_cve_block, the maps and the /geoserver block_if rendered into
                    # a real nginx: portal WMS/WFS passes, the CVE-2026-129243 chain is a 403. ~5s.
                    bash scripts/test-geoserver-cve-block.sh

                    # The per-host -Xmx budget: the template's arithmetic, and the tasks that
                    # render and parse it run through ansible-playbook -- on this venv's
                    # ansible-core, the deploy's, which is how #432 should have been caught
                    # (the lookup returns a dict on 2.17, a string on 2.20). ~10s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-heap-budget.sh

                    # A hub's branding volume nests in nginx's read-only ../srv bind on a
                    # host without the portal's branding: its mountpoint must exist first,
                    # or la_nginx does not start (gbif-es node 1, 2026-10-29). ~5s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-nginx-srv-mountpoints.sh

                    # No portal service renders after the hub loop, where it would read
                    # the names only a hub defines (the portal's regions with a hub's dh
                    # filter, gbif-es node 1, 2026-10-29). ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-hub-scope-order.sh

                    # A hub's bie-hub serverURL is its bie_base_url, without the context
                    # path a second time: /especies/especies/callback broke its login
                    # (gbif-es colecciones-marinas, 2026-10-29). ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-bie-hub-server-url.sh

                    # A deploy limited to staging must not write checks into production's
                    # gatus: delegate_to ignores --limit (gbif-es, 2026-11-02). ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-gatus-stage.sh

                    # skip_services in every form a caller sends it: the toolkit's extra var
                    # string "sds-static-home" dropped 'sds' too (substring match, the set_fact
                    # normalize never beat the extra var). ansible-playbook on localhost, ~10s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-skip-services.sh

                    # Ingest-only data artifacts (shapefiles: 29 min from S3 in #426/#427, all hosts
                    # idle; SDS layers: 30 min from ALA) are fetched from upstream in the background
                    # into a host cache outside /data, and unpacked before `up`. Local HTTP server, ~40s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-artifact-fetch.sh

                    # The nightly image GC skips while a deploy is in progress: it fired during
                    # `compose up` in #428 and deleted a just-pulled image. Shimmed docker, ~5s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-containerd-gc-deploy-guard.sh

                    # The weekly Trivy scan reports privately and mails once per new KEV (and
                    # retries a mail it could not send). Shimmed docker/curl, ~10s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-trivy-scan.sh

                    # auditd on keep_logs/halt (CIS images) fills / and powers the host off:
                    # the role warns, and edits auditd.conf only when opted in. Temp conf, ~15s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-auditd-guard.sh

                    # No running container may trust a root distrusted after a CA compromise
                    # (eMudhra). Shimmed docker, ~2s.
                    bash scripts/test-ca-distrust.sh

                    # Every vocabulary the la-pipelines interpret stage reads is provided:
                    # one missing file empties the index (#488). Static, ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-pipelines-vocabularies.sh

                    # Pinned image tags are pulled only when missing, mutable ones every time
                    # (4.4 min of manifest checks per run in #430/#431). Shimmed docker, ~10s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-compose-pull-policy.sh

                    # la_db-backup deletes old dumps on the image it really runs: 5.0.2 ignores
                    # DEFAULT_CLEANUP_TIME, and dumps grew unnoticed. Real image, ~1 min.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-db-backup-retention.sh

                    # la_db-backup copies every mongo database, not just `admin`: CAS lives in
                    # four of them and its audit trail had no copy. The dump is a mongosh script,
                    # so it also has to split per database to be restorable. Real image + real
                    # mongo, round trip included, ~2 min.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-db-backup-mongo-all.sh

                    # The files behind the minted DOIs live on the host, not in the container's
                    # writable layer: only `config` and `logs` were bound, so a recreate dropped
                    # them and no backup ever saw them. Static, ~1s.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-doi-file-store.sh

                    # The cached ingest dataset belongs to one URL: a changed dataset must not
                    # reuse the archive of the old one (TASK-122). Offline, ~1s.
                    bash scripts/test-fetch-medium-dwca.sh

                    # The healthcheck binary probe caches passes by image ID (2.4-3.9 min of
                    # container starts per run in #430/#431). Shimmed docker, ~2s.
                    bash scripts/test-healthcheck-probe-cache.sh

                    # The Gatus health gate (Layer 1) was hollow for the whole of #385-#389:
                    # it resolved its target from a manifest that only exists on the deployed
                    # host, died at argument resolution on the agent, and catchError swallowed
                    # it. Two independent hollows, so two halves here: shimmed ssh/curl prove
                    # the gate reaches Gatus and always prints a verdict marker, and the
                    # committed inventories prove the manifest carries a gatus URL to resolve
                    # (it carried none on any host, gatus's own included). ~10s, no cluster.
                    VENV_MOLECULE="$VENV_MOL" bash scripts/test-verify-deployment.sh
                '''
                // NOTE: the per-host-artifact guard (Lucene nameindex must not be run_once)
                // runs in 'Prepare environment', AFTER the ala-install submodule is synced —
                // running it here validated the PREVIOUS build's stale ala-install checkout
                // and false-failed when the pin had already moved to a fixed commit (#317).
            }
        }

        // The one check that runs REAL containers. The bench stands up its OWN compose
        // project (toy nginx plus backends), reproduces the pattern the portal emits
        // (resolver 127.0.0.11 plus a proxy_pass with a variable, zero upstream blocks, the
        // location's proxy_read_timeout 10m and the drop-in at http level) and measures what
        // a replica that is ALIVE and answering 503 does to the traffic, with and without
        // conf.d/replica-failover.conf -- the failure mode docker never takes out of DNS,
        // because the container does not stop. It also runs la-autoheal as installed against
        // two real replicas with no container_name, to prove the compose label finds them and
        // that it leaves another project on the same host alone.
        //
        // It touches no portal and needs no deployed host: the agent's own docker is enough,
        // the same one the E2E stage uses. --check asserts thresholds instead of only
        // printing numbers, so this stage can go red (TASK-112 #7). The project name and
        // port come from the build, or two builds on one agent would collide. ~2 min.
        stage('Replica failover bench') {
            when { expression { !params.ONLY_CLEAN } }
            steps {
                sh '''
                    set -eu
                    B="${BUILD_NUMBER:-0}"
                    LA_BENCH_PROJECT="labench${B}" \
                        bash scripts/experiments/measure-replica-failover.sh \
                        --check "$(( 18000 + (B % 900) ))"
                '''
            }
        }

        // Level-1 topology validation: every topologies/*.placement.json variant is
        // checked against its COMMITTED fixture inventory (resolved-hostvars only:
        // scope leaks, orphan services, duplicated vhosts, placement invariants).
        // No real hosts, no docker, no node — seconds per variant, runs on every build.
        stage('Topology matrix') {
            when { expression { !params.ONLY_CLEAN } }
            steps {
                sh '''
                    set -eu
                    VENV_MOLECULE="${WORKSPACE}/.venv-molecule" bash scripts/test-topologies.sh

                    # A data hub joins the portal's canonical service groups through
                    # [<group>:children], so it can silently enable the portal's copy of
                    # a service on the hub's host -- an extra container, an extra vhost,
                    # a re-pointed variable, none of it visible in a deploy log. Require
                    # the portal's facts to be identical with and without its hubs.
                    VENV_MOLECULE="${WORKSPACE}/.venv-molecule" bash scripts/test-hub-baseline.sh
                '''
            }
        }

        stage('Prepare environment') {
            when { expression { !params.ONLY_CLEAN } }
            steps {
                sh """
                    set -eu
                    
                    echo "Creating base directories..."
                    mkdir -p "${BASE_DIR}" "${GENERATOR_DIR}" "${INVENTORY_PARENT_DIR}" "${INVENTORY_DIR}"
                    
                    echo "Initializing ala-install submodule..."
                    git submodule update --init --remote ala-install
                    echo "ala-install submodule SHA: \$(git -C ala-install rev-parse HEAD)"

                    # Per-host-artifact guard, NOW that ala-install is synced to the deployed
                    # commit: the Lucene nameindex is per-host and must not be run_once (with it,
                    # the index lands on host-1 only and hosts -2/-3 crash-loop on
                    # FileNotFoundException). Milliseconds; guards the one bug class the
                    # single-host topology fixtures structurally cannot reach.
                    echo "Checking per-host artifacts (ala-install synced)..."
                    bash scripts/check-per-host-artifacts.sh
                    # Same reason for being HERE and not in Unit tests: it renders a template
                    # that lives in the ala-install submodule, so it must run after the sync.
                    # Renders la-pipelines-local.yaml the way ANSIBLE renders it (trim_blocks
                    # is on) and asserts valid YAML. A {%- %} whitespace change once looked
                    # fine under a stock Jinja2 environment and produced glued lines under
                    # Ansible's -- `sampling:  inputPath: ...` on one line -- which made
                    # la-pipelines reject its config and every stage fail at startup (#365).
                    echo "Checking the rendered la-pipelines config (ala-install synced)..."
                    bash scripts/test-pipelines-config-render.sh
                    # Same again: it evaluates the loop of the ala-install nginx_vhost role, which
                    # dies with "'dict object' has no attribute 'files'" on a vhost whose paths
                    # are all skipped (the stub paths of a hostname shared across hosts), before
                    # the task's `when` is looked at (#398, all 3 hosts). In Unit tests it ran
                    # against the previous build's role and false-failed #399. ~2s.
                    echo "Checking the nginx_vhost stale-fragment loop (ala-install synced)..."
                    bash scripts/test-nginx-vhost-stale-fragments.sh
                    # Evaluates the ala-install bie-hub role's languageCodesUrl/blacklist
                    # expressions directly: without an override they must keep the previous
                    # host-path behaviour (portal/VM unaffected), and a hub's override must
                    # land on the container mount, not its own host dir (#402, all 3 hosts).
                    echo "Checking bie-hub's container-path overrides (ala-install synced)..."
                    bash scripts/test-bie-hub-container-paths.sh
                    # The ala-install SDS role fetches the XML configs (sds_url) and the layers
                    # archive (sds_layers_url) with separate fallbacks: sharing one rescue, the
                    # CI SDS's 500 on sensitive-species-data.xml also swapped the layers for
                    # ALA's archive, 30 min of the #427 redeploy. Local HTTP server, ~15s.
                    echo "Checking the SDS download fallbacks (ala-install synced)..."
                    VENV_MOLECULE="${WORKSPACE}/.venv-molecule" bash scripts/test-sds-layers-fallback.sh
                    # Disable sparse checkout in case it was left active from a prior build
                    git -C ala-install config core.sparseCheckout false 2>/dev/null || true
                    git -C ala-install read-tree -mu HEAD 2>/dev/null || true
                    echo "ala-install SQL files present: \$(ls ala-install/ansible/roles/logger-service/files/db/*.sql 2>/dev/null | wc -l || echo 0)"

                    # pipelines-airflow submodule: pinned SHA (NO --remote) — only needed
                    # when use_airflow=true (NO-AWS overlay). Soft-fail so it never blocks
                    # the stack build when Airflow is disabled.
                    echo "Initializing pipelines-airflow submodule (pinned SHA)..."
                    git submodule update --init pipelines-airflow || true
                    echo "pipelines-airflow submodule SHA: \$(git -C pipelines-airflow rev-parse HEAD 2>/dev/null || echo MISSING)"

                    echo "Setting up Python virtual environment for Ansible..."
                    if [ ! -d "${VENV_DIR}" ]; then
                        python3 -m venv "${VENV_DIR}"
                    fi
                    
                    # Upgrade pip
                    "${VENV_DIR}/bin/pip" install --upgrade pip
                    
                    # Install Ansible: the version ala-install upstream supports, the same the
                    # tests ran on (ansible-constraints.txt). Unpinned, a recreated venv would
                    # pull the latest ansible-core, which the roles are not tested against.
                    "${VENV_DIR}/bin/pip" install -c ansible-constraints.txt ansible ansible-core
                    "${VENV_DIR}/bin/pip" check

                    # Verify Ansible installation
                    echo "Verifying Ansible installation..."
                    test -x "${VENV_DIR}/bin/ansible-playbook" || { echo "ERROR: ansible-playbook not found in venv"; exit 1; }
                    "${VENV_DIR}/bin/ansible-playbook" --version
                    # The pin matches the (just synced) ala-install README, and the tests'
                    # venv and this one both carry it.
                    bash scripts/test-ansible-version-pin.sh "${WORKSPACE}/.venv-molecule" "${VENV_DIR}"

                    echo "Ansible venv ready at: ${VENV_DIR}"
                """
            }
        }

        stage('Update dependencies') {
            when { expression { !params.ONLY_CLEAN } }
            steps {
                sh """
                    set -eu
                    if [ ! -d "${GENERATOR_DIR}/.git" ]; then
                        rm -rf "${GENERATOR_DIR}"
                        git clone "${env.GENERATOR_GIT_URL}" "${GENERATOR_DIR}"
                    else
                        # Aggressively clean node_modules BEFORE git operations
                        if [ -d "${GENERATOR_DIR}/node_modules" ]; then
                            echo "Pre-cleaning node_modules in generator-living-atlas..."
                            chmod -R u+w "${GENERATOR_DIR}/node_modules" 2>/dev/null || true
                            rm -rf "${GENERATOR_DIR}/node_modules"
                        fi
                    fi
                    cd "${GENERATOR_DIR}"
                    git fetch --prune origin
                    git checkout -B "${params.GENERATOR_BRANCH}" "origin/${params.GENERATOR_BRANCH}"
                    git reset --hard "origin/${params.GENERATOR_BRANCH}"
                    git clean -fdx
                """
            }
        }

        stage('Decide redeploy') {
            when { expression { !params.ONLY_CLEAN } }
            steps {
                script {
                    def isManual = currentBuild.rawBuild.getCause(hudson.model.Cause$UserIdCause) != null
                    def isCron = currentBuild.rawBuild.getCause(hudson.triggers.TimerTrigger$TimerTriggerCause) != null

                    // Ingest-only run: RUN_AIRFLOW_INGEST without FORCE_REDEPLOY means "test the
                    // ingest against the ALREADY-RUNNING stack" — never redeploy. This MUST win over
                    // the isManual heuristic below: a build triggered via the API/MCP authenticates
                    // as a user (UserIdCause) so isManual=true, which would otherwise flip
                    // DO_REDEPLOY=true and run the destructive Pre-Deploy Docker Cleanup (nuclear
                    // /var/lib/docker wipe) before the ingest ever runs. Guard it explicitly.
                    if (params.RUN_AIRFLOW_INGEST && !params.FORCE_REDEPLOY) {
                        env.DO_REDEPLOY = 'false'
                        echo 'Ingest-only run (RUN_AIRFLOW_INGEST, no FORCE_REDEPLOY): skipping redeploy + docker cleanup.'
                    } else if ((params.BUNDLE_SPIKE || params.RENDER_SPIKE || params.APPLY_SPIKE) && !params.FORCE_REDEPLOY) {
                        // Same guard, same reason: measure the running stack, never wipe it first.
                        env.DO_REDEPLOY = 'false'
                        echo 'Spike-only run (BUNDLE_SPIKE/RENDER_SPIKE/APPLY_SPIKE, no FORCE_REDEPLOY): skipping redeploy + docker cleanup.'
                    } else if (params.FORCE_REDEPLOY || (isManual && !isCron)) {
                        env.DO_REDEPLOY = 'true'
                        echo 'Force or Manual redeploy detected.'
                    } else {
                        def results = sh(
                            script: """
                                set -eu
                                GEN_SHA=\$(cd "${GENERATOR_DIR}" && git rev-parse HEAD)
                                SELF_SHA=\$(git rev-parse HEAD)
                                
                                GEN_FILE="${BASE_DIR}/.last_sha_gen"
                                SELF_FILE="${BASE_DIR}/.last_sha_self"
                                
                                CHANGED="false"
                                if [ ! -f "\$GEN_FILE" ] || [ "\$(cat "\$GEN_FILE")" != "\$GEN_SHA" ]; then echo "\$GEN_SHA" > "\$GEN_FILE"; CHANGED="true"; fi
                                if [ ! -f "\$SELF_FILE" ] || [ "\$(cat "\$SELF_FILE")" != "\$SELF_SHA" ]; then echo "\$SELF_SHA" > "\$SELF_FILE"; CHANGED="true"; fi
                                
                                echo "\$CHANGED|\$GEN_SHA|\$SELF_SHA"
                            """,
                            returnStdout: true
                        ).trim().split('\\|')

                        env.DO_REDEPLOY = (results[0] == 'true') ? 'true' : 'false'
                        echo "GEN_SHA:  ${results[1]}"
                        echo "SELF_SHA: ${results[2]}"
                    }
                    echo "Redeploy needed: ${env.DO_REDEPLOY}"
                }
            }
        }

        stage('Install generator deps') {
            when { expression { env.DO_REDEPLOY == 'true' && !params.ONLY_CLEAN } }
            steps {
                sh """
                    set -eu
                    
                    # Detect Node.js installation path (like reference Jenkinsfile)
                    NODE_HOME="\$(cd "\$(dirname "\$(which node)")/.." && pwd)"
                    NPM="node \$NODE_HOME/lib/node_modules/npm/bin/npm-cli.js"
                    
                    echo "Node version:"
                    node -v
                    echo "NPM version:"
                    \$NPM -v
                    
                    cd "${GENERATOR_DIR}"
                    
                    # Use npm ci if package-lock.json exists, otherwise npm install with --ignore-scripts
                    # The --ignore-scripts prevents husky from running post-install hooks which can fail
                    # if the old husky version is incompatible with newer Node versions
                    if [ -f package-lock.json ]; then
                        echo "Found package-lock.json, using npm ci for reproducibility..."
                        \$NPM ci --no-audit --no-fund --ignore-scripts
                    else
                        echo "No package-lock.json found, using npm install..."
                        \$NPM install --no-audit --no-fund --ignore-scripts
                    fi
                    
                    # Verify yeoman-generator is available (should be in package.json as devDependency)
                    test -d node_modules/yeoman-generator || { echo "ERROR: yeoman-generator not installed"; exit 1; }
                    echo "✓ yeoman-generator installed successfully"
                    
                    echo "Generator package version:"
                    node -e "console.log(require('./package.json').version)"
                """
            }
        }

        stage('Regenerate inventories') {
            when { expression { env.DO_REDEPLOY == 'true' && !params.ONLY_CLEAN } }
            steps {
                sh """
                    set -eu
                    
                    # Detect Node.js installation path
                    NODE_HOME="\$(cd "\$(dirname "\$(which node)")/.." && pwd)"
                    NPM="node \$NODE_HOME/lib/node_modules/npm/bin/npm-cli.js"
                    
                    cd "${INVENTORY_PARENT_DIR}"
                    
                    echo "Initializing npm environment in inventory directory..."
                    if [ ! -f package.json ]; then
                        \$NPM init -y >/dev/null 2>&1
                    fi
                    
                    # Clean up node_modules to ensure fresh installation
                    echo "Cleaning node_modules and package-lock.json..."
                    rm -rf node_modules package-lock.json
                    
                    echo "Installing generator and runner via npm..."
                    \$NPM install --no-audit --no-fund yo yeoman-environment yeoman-generator generator-living-atlas@latest
                    # yo runs the generator found here, so without this GENERATOR_BRANCH only
                    # picks the checkout whose SHA and deps are looked at, and a build asking
                    # for a branch silently generates with the npm release.
                    if [ "${params.GENERATOR_BRANCH}" != "master" ]; then
                        echo "Using generator-living-atlas from branch ${params.GENERATOR_BRANCH}"
                        \$NPM install --no-audit --no-fund --no-save "${GENERATOR_DIR}"
                    fi

                    # Verify installations
                    echo "Verifying installations..."
                    \$NPM ls yo --depth=0
                    \$NPM ls generator-living-atlas --depth=0
                    \$NPM ls yeoman-generator --depth=0
                    
                    echo "Generator version:"
                    node -e "console.log('generator-living-atlas:', require('generator-living-atlas/package.json').version)"
                    node -e "console.log('generator-living-atlas path:', require.resolve('generator-living-atlas/package.json'))"
                    
                    # Remove stale branding workspace so the republished (vite)
                    # generator writes a pristine tree. --force overwrites files
                    # the generator writes but never deletes ones it no longer
                    # writes, so a brunch→vite switch would otherwise leave a
                    # stale brunch-config.js / yarn.lock behind.
                    echo "Cleaning stale branding workspace before replay..."
                    rm -rf "${INVENTORY_PARENT_DIR}/lademo-branding"

                    # --- Topology overlay -------------------------------------------------
                    # The agent's .yo-rc.json is the la-toolkit-synced source of truth. For a
                    # non-default TOPOLOGY we back it up ONCE (.la-toolkit-base) and derive the
                    # variant .yo-rc from that pristine base, so repeated alternative builds
                    # never compound. The next default build restores the base and deletes the
                    # backup (NOTE: re-sync from la-toolkit only while no backup file exists,
                    # i.e. while the cluster is on the default topology).
                    YORC="${INVENTORY_PARENT_DIR}/.yo-rc.json"
                    YORC_BASE="${INVENTORY_PARENT_DIR}/.yo-rc.json.la-toolkit-base"
                    if [ "${params.TOPOLOGY}" != "default" ]; then
                        if [ ! -f "\$YORC_BASE" ]; then
                            cp "\$YORC" "\$YORC_BASE"
                            echo "Backed up la-toolkit .yo-rc to \$YORC_BASE"
                        fi
                        echo "Applying topology overlay: ${params.TOPOLOGY}"
                        # The extra hosts are not in the .yo-rc: their IP comes from ~/.ssh/config.
                        EXTRA_HOST_ARGS=""
                        for h in ${env.EXTRA_TARGET_HOSTS}; do
                            EXTRA_HOST_ARGS="\$EXTRA_HOST_ARGS --extra-host \$h:\$(ssh -G "\$h" | awk '/^hostname /{print \$2}')"
                        done
                        python3 "${WORKSPACE}/scripts/apply-topology.py" apply \
                            --base "\$YORC_BASE" \
                            --placement "${WORKSPACE}/topologies/${params.TOPOLOGY}.placement.json" \
                            --out "\$YORC" \$EXTRA_HOST_ARGS
                        echo "Front-proxy routing this variant needs (apply in ansible-extras):"
                        python3 "${WORKSPACE}/scripts/apply-topology.py" proxy-map \
                            --base "\$YORC_BASE" \
                            --placement "${WORKSPACE}/topologies/${params.TOPOLOGY}.placement.json" \$EXTRA_HOST_ARGS
                    elif [ -f "\$YORC_BASE" ]; then
                        echo "TOPOLOGY=default: restoring la-toolkit .yo-rc from backup"
                        mv "\$YORC_BASE" "\$YORC"
                    fi
                    # ----------------------------------------------------------------------

                    echo "Running generator..."
                    node ./node_modules/yo/lib/cli.js living-atlas --replay-dont-ask --force
                    
                    echo "Verifying generated inventory..."
                    test -f "${INVENTORY_DIR}/lademo-inventory.ini" || { echo "ERROR: inventory not generated"; exit 1; }
                    ls -lh "${INVENTORY_DIR}/lademo-inventory.ini"
                    echo "✓ Inventory generated successfully"

                    # Refresh base-branding to its latest before it is packaged into the
                    # branding-builder image. The replay above provisions lademo-branding
                    # (a clone of living-atlases/base-branding); pull origin so CI builds
                    # with the CURRENT branding source (vite config, footer/head/banner).
                    #
                    # CRITICAL: the replay does NOT initialise base-branding's git submodules,
                    # so commonui-bs3-2019 is left as an EMPTY gitlink directory. That ALA
                    # submodule ships its build/ COMMITTED (js/css/fonts: bootstrap, jquery,
                    # ala-styles, application.js, font-awesome, autocomplete) at the pinned
                    # commit, and our pipeline only CONSUMES it (vite static-copy) — it never
                    # rebuilds commonui. An empty submodule => the bundle ships without those
                    # assets => apps requesting /brand-2023/css/ala-styles.css etc. get 404
                    # (ORB-blocked CSS/JS -> unstyled site). So we MUST check out the pinned
                    # submodule. Use --init (the recorded pin), NOT --remote (which would
                    # advance to a tip that may have dropped the committed build/).
                    # Non-blocking: a refresh hiccup must never fail the deploy, and it
                    # skips cleanly when the replayed tree is not a git checkout.
                    if [ -d "${INVENTORY_PARENT_DIR}/lademo-branding/.git" ]; then
                      # base-branding's canonical branch is `main` (github.com/living-atlases/base-branding).
                      # The replay's fresh clone checks out the repo DEFAULT branch — still `master`, which
                      # LACKS app/spatial/ (the Spatial Portal skin). On master the branding-builder ships
                      # without dist/spatial, so spatial-hub falls back to the stock ALA portal layout
                      # (skin.layout auto-detect finds no gsp -> portal). Force lademo-branding onto
                      # origin/main so CI builds the CURRENT branding (works even from a single-branch clone).
                      echo "Refreshing base-branding to origin/main..."
                      git -C "${INVENTORY_PARENT_DIR}/lademo-branding" fetch --prune origin main || echo "WARN: fetch origin/main failed (continuing with replayed tree)"
                      git -C "${INVENTORY_PARENT_DIR}/lademo-branding" checkout -B main FETCH_HEAD || echo "WARN: checkout main failed (continuing with replayed tree)"
                      echo "Initialising commonui-bs3-2019 submodule (ships committed build/ assets)..."
                      git -C "${INVENTORY_PARENT_DIR}/lademo-branding" submodule update --init commonui-bs3-2019 || echo "WARN: commonui submodule init failed (branding may miss commonui assets)"
                      if ls "${INVENTORY_PARENT_DIR}/lademo-branding/commonui-bs3-2019/build/css/ala-styles.css" >/dev/null 2>&1; then
                        echo "✓ commonui build/ present (ala-styles.css found)"
                      else
                        echo "WARN: commonui build/ missing after submodule init — branding bundle will lack commonui assets (ala-styles, jquery, bootstrap)"
                      fi
                    else
                      echo "INFO: ${INVENTORY_PARENT_DIR}/lademo-branding has no .git; skipping base-branding pull"
                    fi
                """
            }
        }

        stage('Config URL baseline') {
            // Runs right after the inventories exist and BEFORE anything is deployed: this
            // check renders the service configs offline and diffs the URLs they resolve to
            // against config-baseline.json. No hosts are contacted and nothing is deployed,
            // so it costs seconds and can fail fast, before a redeploy has happened.
            //
            // The whole point of the baseline is to be a ratchet, and a ratchet that only
            // fires when somebody remembers to run a script by hand is not one -- which is
            // exactly what it was until this stage existed.
            //
            // Blocking. It reported without blocking for its first runs, as an unproven guard
            // should; it came out green in #382 (11/11 rendered, 374 URL keys unchanged), so
            // the wrapper is gone and undeclared drift now fails the build. Intended changes
            // refresh the baseline in the same commit -- the failure message says how.
            when { expression { !params.ONLY_CLEAN } }
            steps {
                sh """
                    set -eu
                    cd "\${WORKSPACE}"
                    # ansible lives in the pipeline's venv, not on the default PATH. The
                    # first run of this stage died claiming it could not parse the
                    # inventory, when ansible-inventory simply was not there.
                    export PATH="${VENV_DIR}/bin:\$PATH"
                    BASE_TMP="\$(mktemp -d)"
                    trap 'rm -rf "\$BASE_TMP"' EXIT
                    scripts/render-properties-offline.sh \
                        \$(printf -- '--inventory %s ' "${INVENTORY_DIR}"/*.ini) \
                        --no-all-fallback \
                        --output "\$BASE_TMP"
                    # A variant that switches services on renders more than the default
                    # layout, so it keeps its own frozen URLs next to its placement.
                    BASELINE=config-baseline.json
                    VARIANT_BASELINE="topologies/${params.TOPOLOGY}.config-baseline.json"
                    if [ -f "\$VARIANT_BASELINE" ]; then BASELINE="\$VARIANT_BASELINE"; fi
                    scripts/config-baseline.py check --from "\$BASE_TMP" --baseline "\$BASELINE"
                    # The baseline only sees CHANGE: a URL already wrong when it was frozen
                    # passes it forever, which is how spatial-hub's lists.urlUi kept pointing
                    # at lists.ala.org.au. This rejects any undeclared ALA service/test host.
                    scripts/config-baseline.py ala-hosts --from "\$BASE_TMP"
                """
            }
        }

        stage('Pre-Deploy Docker Cleanup') {
            when { 
                expression { 
                    env.DO_REDEPLOY == 'true' && 
                    !params.ONLY_CLEAN && 
                    params.AUTO_DEPLOY
                }
            }
            steps {
                script {
                    assertDisposableHosts(env.TARGET_HOSTS, env.CLEAN_HOSTS_ALLOW_REGEX)
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    
                    def jobs = [:]
                    for (h in hosts) {
                        def targetHost = h
                        jobs[targetHost] = {
                            sh("""
                                set -eu
                                cleanup_script=\$(cat <<'EOF'
                                set -eu
                                echo "==> Pre-deploy Docker cleanup on \$(hostname)"
                                
                                 echo "==> NUCLEAR Docker cleanup (simulating clean machine)"
                                 
                                 if command -v docker >/dev/null 2>&1; then
                                     # 1. Stop Docker daemon AND socket to prevent auto-restart
                                     echo "  - Stopping Docker daemon and socket..."
                                     sudo systemctl stop docker.socket 2>/dev/null || true
                                     sudo systemctl stop docker
                                     sleep 2
                                     
                                     # 2. NUCLEAR: Remove ALL Docker state (simulates fresh install)
                                     # This removes containers, images, networks, build cache
                                     # BUT preserves external volumes at /data/ (mysql, solr, etc)
                                     echo "  - NUCLEAR: Removing /var/lib/docker/* (preserving external volumes in /data/)"
                                     sudo rm -rf /var/lib/docker/*
                                     echo "    ✓ Docker state completely removed"
                                     
                                     # 3. Start Docker fresh (will reinitialize from scratch)
                                     echo "  - Starting Docker daemon from clean state..."
                                     sudo systemctl start docker
                                     sleep 5
                                     
                                     # 4. Verify Docker is healthy with more retries (it takes longer after nuclear cleanup)
                                     echo "  - Verifying Docker is ready..."
                                     retry_count=0
                                     max_retries=40
                                     while [ \$retry_count -lt \$max_retries ]; do
                                         if sudo docker info >/dev/null 2>&1; then
                                             echo "    ✓ Docker is responding and healthy"
                                             break
                                         fi
                                         retry_count=\$((retry_count + 1))
                                         if [ \$retry_count -lt \$max_retries ]; then
                                             echo "    Retry \$retry_count/\$max_retries, waiting for Docker..."
                                             sleep 3
                                         fi
                                     done
                                     
                                     if [ \$retry_count -eq \$max_retries ]; then
                                         echo "ERROR: Docker not responding after nuclear cleanup (waited ~120s)"
                                         echo "  - one last restart attempt before giving up..."
                                         sudo systemctl restart docker 2>/dev/null || sudo systemctl start docker 2>/dev/null || true
                                         sleep 10
                                         if sudo docker info >/dev/null 2>&1; then
                                             echo "    ✓ Docker recovered after final restart"
                                         else
                                             echo "  - dumping docker daemon state for diagnosis:"
                                             sudo systemctl status docker --no-pager 2>&1 | tail -n 20 || true
                                             sudo journalctl -u docker --no-pager -n 40 2>&1 || true
                                             exit 1
                                         fi
                                     fi
                                     
                                     # 5. Confirm clean state
                                     echo "  - Confirming clean Docker state..."
                                     container_count=\$(sudo docker ps -a -q | wc -l)
                                     image_count=\$(sudo docker images -q | wc -l)
                                     echo "    Containers: \$container_count, Images: \$image_count (clean state)"
                                     
                                     echo "  ✓ NUCLEAR cleanup complete - Docker reinitialized from scratch"
                                 else
                                     echo "  ⚠ Docker not installed, skipping cleanup"
                                 fi
EOF
                                )
                                
                                if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                                    bash -c "\$cleanup_script"
                                else
                                    echo "\$cleanup_script" | ssh ${targetHost} bash -s
                                fi
                            """.stripIndent())
                        }
                    }
                    parallel jobs
                }
            }
        }

        stage('Run Playbooks') {
            when { expression { env.DO_REDEPLOY == 'true' && !params.ONLY_CLEAN } }
            steps {
                script {
                    def playbook = params.AUTO_DEPLOY ? 'playbooks/site.yml' : 'playbooks/config-gen.yml'
                    
                    echo "Running playbook: ${playbook}"
                    echo "Auto-deploy: ${params.AUTO_DEPLOY}"
                    echo "Target hosts: ${env.TARGET_HOSTS}"
                    
                    // Build inventory arguments
                    def inventoryArg = "-i ${INVENTORY_DIR}/lademo-inventory.ini"
                    if (fileExists("${INVENTORY_DIR}/lademo-local-extras.ini")) {
                        inventoryArg += " -i ${INVENTORY_DIR}/lademo-local-extras.ini"
                        echo "Found lademo-local-extras.ini"
                    }
                    if (fileExists("${INVENTORY_DIR}/lademo-local-passwords.ini")) {
                        inventoryArg += " -i ${INVENTORY_DIR}/lademo-local-passwords.ini"
                        echo "Found lademo-local-passwords.ini"
                    }
                    // Data hubs: the portal inventory declares their groups empty and only
                    // <pkg>-inventories/<pkg>-inventory.ini fills them, so without these la-compose
                    // resolves no alias and drops the hub (build #397: green, hubs: []).
                    def hubInventoryArg = sh(returnStdout: true,
                        script: "bash '${WORKSPACE}/scripts/hub-inventory-args.sh' '${INVENTORY_PARENT_DIR}' '${INVENTORY_DIR}'").trim()
                    if (hubInventoryArg) {
                        inventoryArg += " " + hubInventoryArg
                        echo "Data hub inventories: ${hubInventoryArg}"
                    }

                    // Temporary flag: skip immature services (e.g. SDS) without touching inventories.
                    // Merged with the active topology's skip_services (reduced variants trim
                    // heavy services they have no room for).
                    def skipArg = ''
                    def skipList = []
                    if (params.SKIP_SERVICES?.trim()) { skipList += params.SKIP_SERVICES.tokenize(',') }
                    if (env.TOPOLOGY_SKIP_SERVICES?.trim()) { skipList += env.TOPOLOGY_SKIP_SERVICES.tokenize(',') }
                    skipList = skipList.collect { it.trim() }.findAll { it }.unique()
                    def extraMap = (skipList ? [skip_services: skipList] : [:]) + spatialOverrideVars() + cleanPullVars() + topologyExtraVars()
                    if (spatialOverrideVars()) { echo "Spatial overrides: ${spatialOverrideVars()}" }
                    if (topologyExtraVars()) { echo "Topology overrides: ${topologyExtraVars()}" }
                    if (extraMap) {
                        skipArg = " --extra-vars '" + groovy.json.JsonOutput.toJson(extraMap) + "'"
                    }
                    if (skipList) { echo "Skipping services: ${skipList}" }

                    sh """
                        set -eu

                        export PATH="${VENV_DIR}/bin:\$PATH"
                        export ANSIBLE_ROLES_PATH="${WORKSPACE}/ala-install/ansible/roles:${WORKSPACE}/roles"
                        export ANSIBLE_FORCE_COLOR=true
                        export ANSIBLE_STDOUT_CALLBACK=yaml
                        export ANSIBLE_HOST_KEY_CHECKING=False
                        # Per-task timings in the log and a top-40 at the end;
                        # scripts/profile-build-log.py reads the same log offline.
                        export ANSIBLE_CALLBACKS_ENABLED=ansible.posix.profile_tasks,ansible.posix.timer
                        export PROFILE_TASKS_TASK_OUTPUT_LIMIT=40
                        
                        echo "Ansible version:"
                        ansible-playbook --version
                        
                        echo "Running playbook against docker_compose group (all hosts)..."
                        ansible-playbook ${playbook} ${inventoryArg} --limit docker_compose --extra-vars "auto_deploy=${params.AUTO_DEPLOY}"${skipArg} -v
                    """
                }
            }
        }

        stage('Validate Deployment') {
            when { expression { env.DO_REDEPLOY == 'true' && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    
                    for (h in hosts) {
                        def targetHost = h
                        echo "Validating docker-compose on ${targetHost}..."
                        
                        sh """
                            set -eu
                            
                            # Check if docker-compose.yml was generated and is valid
                            if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                                echo "Checking docker-compose.yml on localhost..."
                                test -f /data/docker-compose/docker-compose.yml || { echo "ERROR: docker-compose.yml not found on localhost"; exit 1; }
                                docker compose -f /data/docker-compose/docker-compose.yml config >/dev/null || { echo "ERROR: docker-compose.yml invalid on localhost"; exit 1; }
                                echo "✓ docker-compose.yml valid on localhost"
                            else
                                echo "Checking docker-compose.yml on ${targetHost}..."
                                ssh ${targetHost} "test -f /data/docker-compose/docker-compose.yml" || { echo "ERROR: docker-compose.yml not found on ${targetHost}"; exit 1; }
                                ssh ${targetHost} "docker compose -f /data/docker-compose/docker-compose.yml config >/dev/null" || { echo "ERROR: docker-compose.yml invalid on ${targetHost}"; exit 1; }
                                echo "✓ docker-compose.yml valid on ${targetHost}"
                            fi
                        """
                    }
                    echo "✓ All docker-compose.yml files validated successfully"
                }
            }
        }

        stage('Species groups baseline') {
            // groups.json maps display groups ("Fishes", "Monocots") onto taxon names that
            // SpeciesGroupsUtil resolves against the deployed name index, so a file written
            // for one backbone misclassifies on another. Ours is COL: ALA's `Osteichthyes`
            // resolves there to an unranked clade whose lft/rgt range contains Aves and
            // Mammalia, so every bird and mammal also came back tagged "Fishes" -- through
            // 300-odd green builds, because nothing in the pipeline ever looked at
            // species_group. The e2e spec catches the symptom once records are indexed;
            // this catches the cause as soon as namematching answers, on an empty index too.
            //
            // Report-only for now, like the other post-deploy checks: E2E_BLOCKING decides
            // whether a red one fails the build or just marks the stage UNSTABLE.
            when { expression { env.DO_REDEPLOY == 'true' && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    def targetHost = hosts[0]
                    def allHosts = hosts.join(' ')
                    def run = {
                        // The namematching URL is not guessable: take it from the manifest
                        // config-gen already emits from the inventory, same as Cypress does.
                        // The manifest is identical on every host, but the group files only
                        // exist on the one that RUNS namematching-service -- which is not
                        // hosts[0] in a multi-host layout, and was not in #383. So look for
                        // them across the hosts instead of guessing.
                        sh """
                            set -eu
                            if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                                cp /data/docker-compose/e2e-targets.json "${WORKSPACE}/e2e-targets.json"
                            else
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} "cat /data/docker-compose/e2e-targets.json" > "${WORKSPACE}/e2e-targets.json"
                            fi
                            GROUPS_SRC=""
                            for h in ${allHosts}; do
                                if [ "\$h" = "localhost" ] || [ "\$h" = "127.0.0.1" ]; then
                                    if [ -f /data/ala-namematching-service/config/groups.json ]; then
                                        cp /data/ala-namematching-service/config/groups.json "${WORKSPACE}/deployed-groups.json"
                                        GROUPS_SRC="\$h"; break
                                    fi
                                elif ssh -o BatchMode=yes -o StrictHostKeyChecking=no "\$h" \
                                        "cat /data/ala-namematching-service/config/groups.json" \
                                        > "${WORKSPACE}/deployed-groups.json" 2>/dev/null \
                                     && [ -s "${WORKSPACE}/deployed-groups.json" ]; then
                                    GROUPS_SRC="\$h"; break
                                fi
                            done
                            if [ -z "\$GROUPS_SRC" ]; then
                                echo "No host carries /data/ala-namematching-service/config/groups.json -- namematching-service is not deployed in this topology."
                                exit 0
                            fi
                            echo "species groups file taken from \$GROUPS_SRC"
                            cd "${WORKSPACE}"
                            # Validate the file the deployment ACTUALLY installed, not the
                            # variant we believe was selected: a wrong species_groups_variant
                            # is exactly the mistake worth catching. --reference keeps the
                            # group names pinned to the role's own file, because the
                            # occurrence facet publishes them as species_group.<Name> i18n
                            # codes and a rename breaks every translation keyed on them.
                            E2E_TARGETS="${WORKSPACE}/e2e-targets.json" \
                                scripts/validate-species-groups.sh \
                                    --groups "${WORKSPACE}/deployed-groups.json" \
                                    --reference ala-install/ansible/roles/namematching-service/files/groups.json
                        """
                    }
                    if (params.E2E_BLOCKING) {
                        run()
                    } else {
                        catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') { run() }
                    }
                }
            }
        }

        // ----- Post-deploy verification (opt-in via RUN_E2E, report-only by default) -----
        // Report-only: on failure the stage is marked UNSTABLE (visible) without failing the
        // build, unless E2E_BLOCKING is set. Keeps the fragile multi-host CI green while the
        // checks bed in. Needs `jq` on the agent for the Gatus gate.
        //
        // ONE Gatus instance monitors the whole cluster, so its verdicts are the same answer
        // whichever host is asked. Asking all of them, as this stage used to, bought nothing
        // and could redden the gate on a host whose nginx simply cannot reach the gatus vhost
        // (see the alias/server_names scoping bug). So: first host that yields a verdict wins;
        // a host that cannot reach Gatus at all hands over to the next one.
        stage('Verify Gatus Health') {
            when { expression { params.RUN_E2E && env.DO_REDEPLOY == 'true' && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    // --blocking so the script reports honestly; whether THAT fails the build is
                    // decided by E2E_BLOCKING, not by hiding the result.
                    gatusGate(label: 'Gatus health gate', args: '--blocking --timeout 300', log: 'gatus-gate.log',
                        blocking: params.E2E_BLOCKING,
                        failed: "GATE-FAILED: Gatus reports unhealthy 'Deep checks' endpoints - see the log above.",
                        ok: "Gatus 'Deep checks' verified.")
                }
            }
        }

        // ----- biocache-hub cold-start probe (opt-in via PROBE_HUB_COLD_START) -----
        // Deliberately placed AFTER the health gate and BEFORE any ingest: a data-less
        // stack is the only state in which the question can be asked, and the ingest
        // stage below destroys it. Pure experiment - always exits 0, never fails a build,
        // and refuses to run once the index holds records. See gh-8 and the script header.
        stage('Probe hub cold start') {
            when { expression { params.PROBE_HUB_COLD_START && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    if (params.RUN_AIRFLOW_INGEST) {
                        echo "WARNING: RUN_AIRFLOW_INGEST is true. The probe runs before the ingest so the index should still be empty, but a stack carrying data from an earlier build will make it skip. For a clean answer, run with RUN_AIRFLOW_INGEST=false and CLEAN_MACHINE=true."
                    }
                    for (h in env.TARGET_HOSTS.trim().split(/\s+/)) {
                        def targetHost = h
                        // Safe on every host: it no-ops where there is no biocache-hub.
                        sh """
                            set -eu
                            scp -o BatchMode=yes -o StrictHostKeyChecking=no "${WORKSPACE}/scripts/probe-hub-cold-start.sh" ${targetHost}:/tmp/
                            ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} "bash /tmp/probe-hub-cold-start.sh"
                        """
                    }
                }
            }
        }

        // ----- Hot-redeploy integrity test (opt-in via TEST_REDEPLOY) -----
        // Proves the production redeploy contract on the freshly deployed stack:
        // re-running the playbooks WITHOUT cleaning must (1) destroy no data,
        // (2) keep nginx serving throughout (graceful reload, no recreate), and
        // (3) leave every previously-running container alone (no config changes
        // => no restarts). Blocking by design: if this fails, redeploy-over-live
        // is broken and must not reach production.
        stage('Hot Redeploy Test') {
            when { expression { params.TEST_REDEPLOY && env.DO_REDEPLOY == 'true' && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps { script { hotRedeployTest() } }
        }

        // ----- Airflow ingestion e2e (opt-in via RUN_AIRFLOW_INGEST) -----
        // Runs against the ALREADY-RUNNING stack — NOT gated on DO_REDEPLOY — so a
        // real ingestion can be tested without a full redeploy. Ingests a tiny fixed
        // DwCA through the pipeline and asserts records in Solr + biocache; that data
        // also seeds the Cypress biocache/species suites below (empty index = useless).
        // Report-only (UNSTABLE on failure) unless E2E_BLOCKING.
        stage('Airflow Ingest E2E') {
            when { expression { params.RUN_AIRFLOW_INGEST && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    // Always --blocking: --report-only makes the script exit 0 even when the
                    // ingest failed, so the catchError below never fired and a dead pipeline
                    // read as a green build for months (#338 shipped green with add_steps
                    // failing in 0.3s). Letting it exit non-zero lets catchError do its job:
                    // stage UNSTABLE with the build still SUCCESS when E2E_BLOCKING is false,
                    // and a real build failure when it is true. Same policy either way — the
                    // difference is now visible instead of swallowed.
                    def mode = '--blocking'
                    def run = {
                        def ran = false
                        for (h in hosts) {
                            def targetHost = h
                            // Only the host actually running la_airflow does the ingest; skip the rest.
                            def hasAirflow = sh(returnStatus: true, script: """
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} \
                                  "docker inspect -f '{{.State.Running}}' la_airflow 2>/dev/null | grep -q true"
                            """) == 0
                            if (!hasAirflow) { echo "No la_airflow on ${targetHost}; skipping."; continue }
                            ran = true
                            echo "Airflow ingest e2e on ${targetHost}..."
                            // e2e-airflow-lib.sh carries the shared plumbing the harness
                            // sources; without it the script dies before doing anything.
                            def medium = params.INGEST_MEDIUM_DATASET
                            sh """
                                set -eu
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} "mkdir -p /tmp/ingest-e2e"
                                scp -o BatchMode=yes -o StrictHostKeyChecking=no \
                                    "${WORKSPACE}/scripts/e2e-airflow-ingest.sh" \
                                    "${WORKSPACE}/scripts/e2e-airflow-lib.sh" \
                                    "${WORKSPACE}/scripts/fetch-medium-dwca.sh" ${targetHost}:/tmp/ingest-e2e/
                                scp -o BatchMode=yes -o StrictHostKeyChecking=no -r "${WORKSPACE}/e2e/fixtures/dr-test" ${targetHost}:/tmp/ingest-e2e/
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} '
                                    set -eu
                                    ZIP=""
                                    if [ "${medium}" = "true" ]; then
                                      # Never let a publisher outage red the build: fall back to the
                                      # committed fixture, loudly, rather than failing the ingest.
                                      # stdout is the path; stderr stays on the console as diagnostics.
                                      ZIP=\$(bash /tmp/ingest-e2e/fetch-medium-dwca.sh) || ZIP=""
                                      case "\$ZIP" in /*) : ;; *) echo "medium dataset unavailable, falling back to the 8-record fixture"; ZIP="" ;; esac
                                    fi
                                    if [ -n "\$ZIP" ]; then
                                      DR_UID=dr-medium DR_NAME="LA E2E Medium Dataset" DWCA_ZIP="\$ZIP" \
                                        EXPECTED_MIN=500 FIXTURE_DIR=/tmp/ingest-e2e/dr-test TIMEOUT=1800 \
                                        bash /tmp/ingest-e2e/e2e-airflow-ingest.sh ${mode}
                                    else
                                      FIXTURE_DIR=/tmp/ingest-e2e/dr-test TIMEOUT=1800 \
                                        bash /tmp/ingest-e2e/e2e-airflow-ingest.sh ${mode}
                                    fi
                                '
                            """
                        }
                        if (!ran) { echo "la_airflow not found on any target host — nothing ingested." }
                    }
                    if (params.E2E_BLOCKING) {
                        run()
                    } else {
                        catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') { run() }
                    }
                }
            }
        }

        stage('Refresh biocache field list') {
            // MUST run after the ingest and before the smoke tests. biocache-service caches
            // its index field list at boot from /admin/luke, which reports nothing for an
            // index with no documents — so every deploy that ingests AFTER the stack is up
            // leaves /index/fields answering `[]` with HTTP 200. biocache-hub then 500s on
            // /occurrences/search, because its base i18n properties are fetched over HTTP
            // from biocache-service, not read from the i18n volume. Both containers stay
            // healthy throughout, which is how #356 shipped green with the portal unable to
            // search. The script is a no-op when the fields are already served.
            when { expression { params.RUN_AIRFLOW_INGEST && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    // Same policy as the ingest stage: honest exit code, and E2E_BLOCKING
                    // decides whether that fails the build or just marks the stage UNSTABLE.
                    def run = {
                        for (h in hosts) {
                            def targetHost = h
                            // Safe on every host: the script only touches the containers that
                            // live there, and the hub half waits on the public records-ws URL,
                            // so it converges even when hub and service are on different hosts.
                            sh """
                                set -eu
                                scp -o BatchMode=yes -o StrictHostKeyChecking=no "${WORKSPACE}/scripts/refresh-biocache-fields.sh" ${targetHost}:/tmp/
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} \
                                  "bash /tmp/refresh-biocache-fields.sh"
                            """
                        }
                    }
                    if (params.E2E_BLOCKING) {
                        run()
                    } else {
                        catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') { run() }
                    }
                }
            }
        }

        stage('BIE Taxonomy Import E2E') {
            // Populates the bie index, which nothing else in the deploy chain does. ALA
            // triggers this by hand from bie-index's /admin/import, so a generated stack was
            // left with an index that had never held a single taxon -- and every probe stayed
            // green over it, because /search on an empty index answers 200 with
            // totalRecords: 0. See living-atlases/la-toolkit#28, sections 3 and C.
            //
            // Independent of RUN_AIRFLOW_INGEST: occurrences and taxonomy are separate
            // imports into separate indexes, and either can be run without the other.
            when { expression { params.RUN_BIE_IMPORT && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    // Same policy as the ingest stage: the script's exit code always reflects
                    // reality, and E2E_BLOCKING decides whether that fails the build.
                    def run = {
                        def ran = false
                        for (h in hosts) {
                            def targetHost = h
                            // Only the host running la_bie-index imports; the rest have nothing to do.
                            def hasBie = sh(returnStatus: true, script: """
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} \
                                  "docker inspect -f '{{.State.Running}}' la_bie-index 2>/dev/null | grep -q true"
                            """) == 0
                            if (!hasBie) { echo "No la_bie-index on ${targetHost}; skipping."; continue }
                            ran = true
                            echo "bie taxonomy import e2e on ${targetHost}..."
                            // The manifest is read from the host here rather than assumed to
                            // be in the workspace. The smoke stage below fetches it the same way,
                            // but it runs AFTER this one, so this stage only ever worked on a
                            // workspace where an earlier build had left the file behind: on a
                            // clean one (Jenkins picking ...-tests@2, say) it aborted with
                            // "e2e-targets.json not found", the bie index stayed empty, and the
                            // only sign was the species-ws taxon count data check failing the
                            // gate three hours later, as in build 537.
                            sh """
                                set -eu
                                mkdir -p "${WORKSPACE}/e2e"
                                if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                                    cp /data/docker-compose/e2e-targets.json "${WORKSPACE}/e2e/e2e-targets.json"
                                else
                                    ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} "cat /data/docker-compose/e2e-targets.json" > "${WORKSPACE}/e2e/e2e-targets.json"
                                fi
                            """
                            // Credentials come from the inventory's local-passwords.ini, the same
                            // source the Cypress login smoke uses: the OIDC client of bie-index plus
                            // the CAS admin account (whose plaintext password the generator leaves in
                            // a "random password: ..." comment). set +x so none of it reaches the log.
                            // The endpoints come from e2e-targets.json rather than being hardcoded,
                            // for the same reason the Cypress suite reads it: subdomain and path
                            // deployments differ and the inventory is the only authority.
                            sh """
                                set -eu
                                set +x
                                PWFILE="${INVENTORY_DIR}/lademo-local-passwords.ini"
                                TARGETS="${WORKSPACE}/e2e/e2e-targets.json"
                                [ -f "\$PWFILE" ]  || { echo "WARN: \$PWFILE not found; cannot authenticate the import"; exit 1; }
                                [ -f "\$TARGETS" ] || { echo "WARN: \$TARGETS not found; cannot resolve species-ws / auth URLs"; exit 1; }
                                BIE_CLIENT_ID="\$(sed -nE 's/^[[:space:]]*bie_index_client_id[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                                BIE_CLIENT_SECRET="\$(sed -nE 's/^[[:space:]]*bie_index_client_secret[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                                BIE_ADMIN_USER="\$(sed -nE 's/^[[:space:]]*cas_first_admin_email[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                                BIE_ADMIN_PASS="\$(sed -nE 's/.*random password:[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                                SPECIES_WS="\$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["services"].get("speciesWs",""))' "\$TARGETS")"
                                CAS_BASE="\$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("auth",""))' "\$TARGETS")"
                                [ -n "\$SPECIES_WS" ] || { echo "WARN: speciesWs absent from the manifest; bie-index is not exposed here"; exit 1; }
                                [ -n "\$CAS_BASE" ]   || { echo "WARN: auth absent from the manifest; cannot reach the token endpoint"; exit 1; }
                                scp -o BatchMode=yes -o StrictHostKeyChecking=no "${WORKSPACE}/scripts/e2e-bie-import.sh" ${targetHost}:/tmp/
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} "mkdir -p /tmp/bie-e2e"
                                scp -o BatchMode=yes -o StrictHostKeyChecking=no -r "${WORKSPACE}/e2e/fixtures/bie-taxonomy" ${targetHost}:/tmp/bie-e2e/
                                # Credentials travel in a 0600 file, never on the ssh command line:
                                # argv is visible in `ps` on both ends however carefully it is quoted,
                                # and a generator-random password can carry shell metacharacters.
                                # The file is plain KEY=VALUE and is READ, not sourced, so nothing in
                                # a value is ever evaluated. Removed on both ends whatever happens.
                                ENVF=\$(mktemp)
                                trap 'rm -f "\$ENVF"' EXIT
                                chmod 600 "\$ENVF"
                                cat > "\$ENVF" <<ENVEOF
BIE_CLIENT_ID=\$BIE_CLIENT_ID
BIE_CLIENT_SECRET=\$BIE_CLIENT_SECRET
BIE_ADMIN_USER=\$BIE_ADMIN_USER
BIE_ADMIN_PASS=\$BIE_ADMIN_PASS
BIE_PUBLIC_URL=\$SPECIES_WS
CAS_TOKEN_URL=\$CAS_BASE/oidc/oidcAccessToken
FIXTURE_DIR=/tmp/bie-e2e/bie-taxonomy
ENVEOF
                                scp -o BatchMode=yes -o StrictHostKeyChecking=no "\$ENVF" ${targetHost}:/tmp/bie-e2e/env
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} '
                                    set -eu
                                    trap "rm -f /tmp/bie-e2e/env" EXIT
                                    # case, not `[ -n ] &&`: under set -e a false test as the
                                    # last statement of the loop body aborts the whole script.
                                    while IFS="=" read -r k v; do
                                      case "\$k" in ?*) export "\$k=\$v" ;; esac
                                    done < /tmp/bie-e2e/env
                                    bash /tmp/e2e-bie-import.sh --blocking
                                '
                            """
                            // Only now may the Cypress species count assertion apply. Set from the
                            // stage rather than from the parameter: RUN_BIE_IMPORT=true says we tried,
                            // this says it worked.
                            env.BIE_HAS_DATA = 'true'
                        }
                        if (!ran) { echo "la_bie-index not found on any target host - no taxonomy imported." }
                    }
                    if (params.E2E_BLOCKING) {
                        run()
                    } else {
                        catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') { run() }
                    }
                }
            }
        }

        stage('E2E Smoke Tests') {
            // Run after a redeploy, after an Airflow ingest, after a bie taxonomy import, or
            // when a list seed was requested — each of those seeds data this suite (or the
            // mutation spec it now also runs) consumes, even when DO_REDEPLOY is false
            // (an ingest/import/seed-only run against an already-running stack).
            when { expression { params.RUN_E2E && (env.DO_REDEPLOY == 'true' || params.RUN_AIRFLOW_INGEST || params.RUN_BIE_IMPORT || params.RUN_LISTS_SEED) && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    def hosts = env.TARGET_HOSTS.trim().split(/\s+/)
                    def targetHost = hosts[0]
                    // Cypress consumes the inventory-generated manifest — build the docker cmd once.
                    def body = {
                        // Marks the start of THIS run: post publishes only results newer than it,
                        // so a run that never reaches Cypress publishes nothing instead of the
                        // previous run's root-owned results (#422/#423 showed a stale 53/53).
                        sh 'touch e2e/.run-started'
                        // Fetch the manifest from a target host into the workspace for the container.
                        sh """
                            set -eu
                            if [ "${targetHost}" = "localhost" ] || [ "${targetHost}" = "127.0.0.1" ]; then
                                cp /data/docker-compose/e2e-targets.json "${WORKSPACE}/e2e/e2e-targets.json"
                            else
                                ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${targetHost} "cat /data/docker-compose/e2e-targets.json" > "${WORKSPACE}/e2e/e2e-targets.json"
                            fi
                        """
                        // For the login smoke (ENABLE_AUTH_TESTS), read the CAS admin credentials from
                        // the inventory's local-passwords.ini — the email var plus the plaintext password
                        // the generator leaves in a comment ("random password: ..."). Passed by name and
                        // never echoed (set +x); no Jenkins secret needed.
                        sh """
                            set -eu
                            set +x
                            PWFILE="${INVENTORY_DIR}/lademo-local-passwords.ini"
                            # The offline-download smoke (2-biocache/download.cy.ts) only needs a
                            # REGISTERED address, not a login, so export it regardless of
                            # ENABLE_AUTH_TESTS — otherwise that spec self-skips on every
                            # auth-tests-off build and we lose the download coverage entirely.
                            if [ -f "\$PWFILE" ]; then
                                export CYPRESS_DOWNLOAD_EMAIL="\$(sed -nE 's/^[[:space:]]*cas_first_admin_email[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                            fi
                            # The lists mutation spec (6-lists/manage.cy.ts) logs in via cy.loginTo("lists")
                            # regardless of ENABLE_AUTH_TESTS, so it needs the same credentials whenever
                            # RUN_LISTS_SEED is on.
                            if [ "${params.ENABLE_AUTH_TESTS}" = "true" ] || [ "${params.RUN_LISTS_SEED}" = "true" ]; then
                                if [ -f "\$PWFILE" ]; then
                                    export CYPRESS_LADEMO_USERNAME="\$(sed -nE 's/^[[:space:]]*cas_first_admin_email[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                                    export CYPRESS_LADEMO_PASSWORD="\$(sed -nE 's/.*random password:[[:space:]]*([^[:space:]]+).*/\\1/p' "\$PWFILE" | head -1)"
                                    [ -n "\$CYPRESS_LADEMO_PASSWORD" ] || echo "WARN: admin password not found in comments of \$PWFILE; login test will fail"
                                else
                                    echo "WARN: \$PWFILE not found; login test will fail"
                                fi
                            fi
                            # Clean prior JUnit results INSIDE the container (runs as root) so the root-owned
                            # results-*.xml written by earlier cypress runs are actually removed — the jenkins
                            # user can't rm them, so otherwise junit republishes the last good run's stale
                            # results and freezes the same failures at an ever-growing age. Then run fresh, so
                            # junit reflects THIS build (or empty -> honest -> UNSTABLE, not stale-green).
                            # The agent's Docker has corrupted a layer before ("missing parent ...
                            # bucket: not found", #423): the image then never extracts and Cypress
                            # never runs. Drop the local copy and pull it again once before giving up.
                            CYPRESS_IMAGE=cypress/browsers:latest
                            if ! docker pull -q "\$CYPRESS_IMAGE" >/dev/null 2>&1; then
                                echo "WARN: pulling \$CYPRESS_IMAGE failed; removing the local copy and retrying"
                                docker rmi -f "\$CYPRESS_IMAGE" >/dev/null 2>&1 || true
                                docker pull -q "\$CYPRESS_IMAGE"
                            fi
                            docker run --rm -v "${WORKSPACE}/e2e:/e2e" -w /e2e -e CYPRESS_TARGET_ENV=lademo -e CYPRESS_TARGETS_FILE=/e2e/e2e-targets.json -e CYPRESS_LADEMO_USERNAME -e CYPRESS_LADEMO_PASSWORD -e CYPRESS_DOWNLOAD_EMAIL -e CYPRESS_ENABLE_AUTH_TESTS=${params.ENABLE_AUTH_TESTS} -e CYPRESS_ENABLE_MUTATION_TESTS=${params.RUN_LISTS_SEED} -e CYPRESS_BIE_HAS_DATA=\${BIE_HAS_DATA:-false} cypress/browsers:latest sh -c 'rm -rf /e2e/results; npm ci && npx cypress run'
                        """
                    }
                    if (params.E2E_BLOCKING) {
                        body()
                    } else {
                        catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') { body() }
                    }
                }
            }
            post {
                always {
                    // Archive the hubs' own logs alongside the results. The records hub 500s on
                    // /occurrences/search right after a deploy and serves 200 later, so by the time
                    // anyone reads a red build the evidence is gone — the spec can report the error
                    // page, but only the container log carries the stacktrace behind it. Written to
                    // files rather than the console so green builds stay quiet, and never fatal:
                    // the hub may legitimately not exist on a given host.
                    script {
                        // Guarded: this is diagnostics in a post block, so it must never be
                        // the reason a build goes red.
                        def hosts = env.TARGET_HOSTS?.trim() ? env.TARGET_HOSTS.trim().split(/\s+/) : []
                        sh 'mkdir -p e2e/logs'
                        for (h in hosts) {
                            sh """
                                set +e
                                for svc in la_biocache-hub la_bie-hub; do
                                    if [ "${h}" = "localhost" ] || [ "${h}" = "127.0.0.1" ]; then
                                        docker logs --tail 200 "\$svc" > "e2e/logs/${h}-\$svc.log" 2>&1
                                    else
                                        ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${h} "docker logs --tail 200 \$svc" > "e2e/logs/${h}-\$svc.log" 2>&1
                                    fi
                                    [ -s "e2e/logs/${h}-\$svc.log" ] || rm -f "e2e/logs/${h}-\$svc.log"
                                done
                                # The dashboard's logback pins LOG_DIR, so docker logs holds only its
                                # boot lines (#547): take the app's own file and its last healthchecks.
                                dash='docker inspect la_dashboard >/dev/null 2>&1 || exit 0; docker exec la_dashboard tail -n 400 /var/log/tomcat9/dashboard.log; echo "--- State.Health"; docker inspect --format "{{json .State.Health}}" la_dashboard'
                                if [ "${h}" = "localhost" ] || [ "${h}" = "127.0.0.1" ]; then
                                    sh -c "\$dash" > "e2e/logs/${h}-la_dashboard.log" 2>&1
                                else
                                    ssh -o BatchMode=yes -o StrictHostKeyChecking=no ${h} "\$dash" > "e2e/logs/${h}-la_dashboard.log" 2>&1
                                fi
                                [ -s "e2e/logs/${h}-la_dashboard.log" ] || rm -f "e2e/logs/${h}-la_dashboard.log"
                                exit 0
                            """
                        }
                    }
                    // Only this run's results (see .run-started): e2e/results is root-owned and
                    // outlives a run that failed before Cypress wrote anything.
                    sh '''
                        rm -rf e2e/results-fresh && mkdir -p e2e/results-fresh
                        if [ -f e2e/.run-started ] && [ -d e2e/results ]; then
                            find e2e/results -name '*.xml' -newer e2e/.run-started -exec cp {} e2e/results-fresh/ \\;
                        fi
                        echo "E2E: publishing $(ls e2e/results-fresh | wc -l) result file(s) written by this run"
                    '''
                    junit allowEmptyResults: true, testResults: 'e2e/results-fresh/*.xml'
                    archiveArtifacts artifacts: 'e2e/cypress/screenshots/**, e2e/cypress/videos/**, e2e/logs/**', allowEmptyArchive: true
                }
            }
        }

        // ----- spatial-hub Playwright e2e against the deployed hub (real CAS login) -----
        // Body in spatialPlaywrightE2e() (see the top of this file). E2E_REMOTE=1 restricts the
        // specs to the read-only smoke subset; they are cloned from spatial-hub at E2E_SPATIAL_REF.
        stage('E2E Spatial (Playwright)') {
            when { expression { params.RUN_E2E && params.RUN_E2E_SPATIAL && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps { script { spatialPlaywrightE2e() } }
        }

        // ----- Verify Gatus "Data checks" too, once every seed stage has actually run -----
        // Deliberately placed AFTER 'E2E Smoke Tests': the lists mutation spec runs inside
        // that stage (Cypress), and the ingest/bie-import stages run before it -- by the time
        // this stage runs, everything that can seed "Data checks" data already has.
        // 'Verify Gatus Health' (above, pre-ingest) stays scoped to "Deep checks" only and is
        // untouched: gating "Data checks" here too would reintroduce the exact bug that
        // scoping fixed, for any build that skips one of the three seed params below.
        stage('Verify Gatus Data Checks') {
            when { expression { params.RUN_AIRFLOW_INGEST && params.RUN_BIE_IMPORT && params.RUN_LISTS_SEED && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    gatusGate(label: 'Gatus data-checks gate', args: '--blocking --gate-data-checks --timeout 300',
                        log: 'gatus-data-gate.log', blocking: params.E2E_BLOCKING,
                        failed: "GATE-FAILED: Gatus reports unhealthy 'Data checks' endpoints after seeding - see the log above.",
                        ok: "Gatus 'Deep checks' + 'Data checks' verified.")
                }
            }
        }

        // ----- Total green: EVERY Gatus endpoint, not just the gated groups -----
        // The group-scoped gates above only look at "Deep checks" and "Data checks" (~14 of
        // ~137 endpoints on the 3-host topology). A red vhost check -- hub.l-a.site/ answering
        // 404 on 2026-09-27 -- is invisible to both, so a build could go SUCCESS with Gatus
        // red. This stage is the baseline bar for any deploy-path change: one red endpoint
        // anywhere, and the build is not green. Same conditions as the Data checks gate,
        // since "every endpoint" includes the Data checks and they need the seed stages.
        stage('Verify Gatus Total Green') {
            when { expression { params.RUN_AIRFLOW_INGEST && params.RUN_BIE_IMPORT && params.RUN_LISTS_SEED && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps {
                script {
                    gatusGate(label: 'Gatus total-green gate', args: '--blocking --all-endpoints --timeout 420',
                        log: 'gatus-all-gate.log', blocking: params.GATUS_ALL_BLOCKING,
                        failed: 'GATE-FAILED: Gatus reports unhealthy endpoints (all groups) - see the log above.',
                        ok: 'Gatus total green: every endpoint verified.')
                }
            }
        }

        // ----- Trivy CVE scan (RUN_TRIVY, report-only) -----
        // Runs the SAME /usr/local/bin/trivy-scan.sh the docker-housekeeping role installs for
        // the weekly timer (via scripts/trivy-ci-collect.sh), so CI and portals share one
        // implementation. Last on purpose: a scan downloads ~1 GB of DBs on a cold cache and
        // reads every image, and the health gates above already live on a load-bearing
        // converge budget. UNSTABLE when a running image carries a CISA KEV CVE, the scanner
        // fails, or a mail it says it sent never reached mailhog -- never FAILURE, whatever
        // E2E_BLOCKING says. Reports go to the build's artifacts only, never to Gatus.
        // Then caDistrustCheck(): no image may trust a root distrusted after a CA compromise.
        stage('Trivy scan') {
            when { expression { params.RUN_TRIVY && env.DO_REDEPLOY == 'true' && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            steps { script { trivyScan(); caDistrustCheck() } }
        }

        // See renderSpike() above the pipeline.
        stage('Render spike') {
            when { expression { params.RENDER_SPIKE && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            options { timeout(time: 90, unit: 'MINUTES') }
            steps {
                script {
                    catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
                        renderSpike()
                    }
                }
            }
        }

        // See applySpike() above the pipeline. Before the bundle spike, which takes the stack down.
        stage('Apply spike') {
            when { expression { params.APPLY_SPIKE && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            options { timeout(time: 120, unit: 'MINUTES') }
            steps {
                script {
                    catchError(buildResult: 'UNSTABLE', stageResult: 'UNSTABLE') {
                        applySpike()
                    }
                }
            }
        }

        // See bundleSpike() above the pipeline.
        stage('Bundle spike') {
            when { expression { params.BUNDLE_SPIKE && params.AUTO_DEPLOY && !params.ONLY_CLEAN } }
            options { timeout(time: 150, unit: 'MINUTES') }
            steps {
                script {
                    bundleSpike()
                }
            }
        }
    }

    post {
        always {
            echo "Pipeline finished."
        }
        success {
            echo "Deployment successful!"
        }
        failure {
            echo "Deployment failed. Check logs."
        }
    }
}


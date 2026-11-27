#!/bin/bash
#
# test-java-opts-env.sh
#
# `<SERVICE>_JAVA_OPTS` must carry every -D the image would otherwise supply itself.
#
# A service sets `JAVA_OPTS: ${<SERVICE>_JAVA_OPTS}`, and that REPLACES the image's own
# ENV JAVA_OPTS rather than adding to it. So whatever this file forgets is simply not
# passed to the JVM.
#
# That was harmless until la-docker-images#3. The Java image templates expanded
# JAVA_OPTS at Dockerfile generation time, so every flag ended up frozen into the image
# CMD:
#
#     [/bin/sh -c java -Xmx2g -Xms2g -Xss512k -Djava.awt.headless=true
#      -Dspring.config.additional-location=/data/userdetails/config/
#      -Dspring.config.name=application,application-local-config -jar .../app.war]
#
# The spring.config settings survived whatever this file emitted -- and so did the
# memory, which is why `<service>_max_memory` did nothing. With the fixed images the
# CMD is `java ${JAVA_OPTS} -jar ...`: the memory settings finally work, and anything
# missing here disappears.
#
# Dropping spring.config would start a service without its /data/<artifact>/config
# overrides, which fails late and looks like a config bug rather than a packaging one.
# Verified against a rebuilt userdetails image before this test was written.
#
# Several services also re-add these in a `command:` override, written when that was
# the only way to honour JAVA_OPTS at all. Those are redundant once this is right, but
# harmless: a later -D on the command line wins, so a service that appends its own
# spring.config.name (alerts) still gets it.
#
# Cheap on purpose: renders the template, no Docker, no inventory, no deployed stack.
#
# SCOPE, so nobody asks it for more than it gives:
#
#   - The http.agent assertion proves the template emits `<key>/<version>`, NOT that
#     the version resolves on a real inventory. The template looks up
#     `<key>_version`, and CASES supplies exactly that, so it cannot fail here.
#     Live deployments disagree: docker_services_desc keys and inventory version
#     variables are named independently, so `ala_hub` looks up `ala_hub_version`
#     while the inventory declares `biocache_hub_version`, and the rendered .env
#     carries `-Dhttp.agent=ala_hub/develop`. Same for userdetails, species_lists,
#     spatial, images, doi, namematchingService and sensitiveDataService; regions,
#     logger, ecodata, sds and spatial_service do resolve. It only reaches an
#     outgoing User-Agent, which is why nobody noticed -- but do not read a green
#     run here as "the versions are right".
#   - Five services, not 23. They are picked to cover the shapes this breaks in (see
#     the CASES table below), not for coverage. A regression in a service shaped
#     unlike any of them would slip through; adding one is a row.
#
#   - It proves the template PROPAGATES what it is handed, not that the values are
#     right. The -Xmx/-Xms arrive already assembled through service_java_opts_dict;
#     `<service>_max_memory` is resolved in Ansible, in generate-compose.yml ("Build
#     JAVA_OPTS strings for each service"). NOT in java-opts-builder.j2, which despite
#     its name is referenced by nothing and has been dead since b1a7855.
#
#   - It cannot see the sharpest failure of all. Membership of service_java_opts_dict
#     is decided by that same Ansible loop, which selects on `log_config_filename`
#     being defined. A Java service that declares none never enters the dict, so no
#     <PREFIX>_JAVA_OPTS line is emitted, `JAVA_OPTS: ${<PREFIX>_JAVA_OPTS}` in its
#     compose file expands to EMPTY, and with the fixed images that is a JVM with no
#     memory settings and no spring.config at all. Feeding the dict by hand here
#     bypasses that gate by construction, so guard it where it lives, not from here.
#     Checked at the time of writing: all 18 services that consume a
#     <PREFIX>_JAVA_OPTS have an emitter, and the ones without log_config_filename
#     are infrastructure (cassandra, solr, zookeeper, gatus...) that consumes none.
#     The trap is set for the next Java service added without one.
#
# Usage: bash scripts/test-java-opts-env.sh
#
# Exits 0 if every rendered service line is complete, 1 otherwise.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ansible-core brings Jinja2, so the molecule venv the unit stage builds will do.
PYTHON=""
for candidate in \
    "${VENV_MOLECULE:-/nonexistent}/bin/python" \
    "${WORKSPACE:-$REPO_ROOT}/.venv-molecule/bin/python" \
    "$REPO_ROOT/.venv-molecule/bin/python" \
    python3
do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import jinja2' 2>/dev/null; then
        PYTHON="$candidate"
        break
    fi
done

if [ -z "$PYTHON" ]; then
    echo "❌ no python with jinja2 available (tried VENV_MOLECULE, .venv-molecule, python3)"
    exit 1
fi

"$PYTHON" - "$REPO_ROOT" <<'PYTHON'
import sys
from pathlib import Path

from jinja2 import ChainableUndefined, Environment, FileSystemLoader

repo_root = Path(sys.argv[1])
templates = repo_root / "roles" / "la-compose" / "templates"

env = Environment(loader=FileSystemLoader(str(templates)), undefined=ChainableUndefined)

# `bool` is an Ansible filter, not a Jinja2 one, and the template uses it to gate the
# airflow block. Nothing else in this file needs Ansible's filter set.
env.filters["bool"] = lambda value: str(value).strip().lower() in ("true", "yes", "on", "1")

# One row per SHAPE the template has to get right, so covering a new one is a line
# here rather than a new block below. Two hardcoded services used to leave the
# hyphenated-key and extra_params paths unexercised.
#
#   userdetails  the plain case: prefix is the upper-cased key, artifact == key,
#                and it declares a logging config
#   ala_hub      prefix remapped (BIOCACHE_HUB) AND artifact differs from the key
#                (ala-hub), so /data/ala_hub/ would be wrong. It does declare a
#                logging config -- the real inventory gives it logback.xml. It also
#                declares jvm_flags (Java 17 --add-opens), which must reach the line
#                verbatim; without them every non-empty search page 500s
#   ala_bie      the other remap (BIE_HUB), guarding the map rather than one entry
#   data-quality hyphenated key: the prefix must become DATA_QUALITY, and the
#                <key>_version lookup must survive the same substitution
#   alerts       declares NO logging config, so -Dlogging.config must not appear,
#                and carries extra_params, which must be emitted as -Dkey=value
#   spatial_service
#                declares extra_config_name (appended to -Dspring.config.name, which is
#                what lets a role-generated per-service config be read at all) and
#                stack_size (-Xss). Both come from the desc, not the inventory
#   logger       an inventory <key>_stack_size must WIN over the desc's stack_size,
#                which is the only way an operator can retune it
#   collectory   an inventory <key>_extra_java_opts is appended LAST, verbatim (a later
#                -D wins in Java). It is the operator's only per-service route to the
#                JVM: java_security_opts is reset by ala-install's common set_fact, so an
#                inventory value for it never arrives
CASES = {
    "userdetails": {
        "desc": {"artifacts": "userdetails", "log_config_filename": "logback.xml"},
        "prefix": "USERDETAILS", "artifact": "userdetails",
        "java_opts": "-Djava.awt.headless=true -Xmx512m -Xms256m -Dlog4j2.formatMsgNoLookups=true",
        "memory": "-Xmx512m", "log_config": "logback.xml", "version": "3.2.1",
    },
    "ala_hub": {
        "desc": {"artifacts": "ala-hub", "log_config_filename": "logback.xml",
                 "jvm_flags": ["--add-opens=java.base/java.lang=ALL-UNNAMED",
                               "--add-opens=java.base/java.lang.reflect=ALL-UNNAMED"]},
        "prefix": "BIOCACHE_HUB", "artifact": "ala-hub",
        "java_opts": "-Djava.awt.headless=true -Xmx4g -Xms2g -Dlog4j2.formatMsgNoLookups=true",
        "memory": "-Xmx4g", "log_config": "logback.xml", "version": "8.3.0",
    },
    "ala_bie": {
        "desc": {"artifacts": "ala-bie", "log_config_filename": "logback.xml"},
        "prefix": "BIE_HUB", "artifact": "ala-bie",
        "java_opts": "-Djava.awt.headless=true -Xmx2g -Xms1g",
        "memory": "-Xmx2g", "log_config": "logback.xml", "version": "3.0.1",
    },
    "data-quality": {
        "desc": {"artifacts": "data-quality", "log_config_filename": "logback.xml"},
        "prefix": "DATA_QUALITY", "artifact": "data-quality",
        "java_opts": "-Djava.awt.headless=true -Xmx1g -Xms512m",
        "memory": "-Xmx1g", "log_config": "logback.xml", "version": "1.2.3",
    },
    "alerts": {
        "desc": {"artifacts": "alerts"},
        "prefix": "ALERTS", "artifact": "alerts",
        "java_opts": "-Djava.awt.headless=true -Xmx1g -Xms512m",
        "memory": "-Xmx1g", "log_config": None, "version": "5.2.0",
        "extra_params": [{"key": "spring.profiles.active", "value": "prod"}],
    },
    "spatial_service": {
        "desc": {"artifacts": "spatial-service", "log_config_filename": "spatial-logback.xml",
                 "extra_config_name": "spatial-service-config", "stack_size": "512k"},
        "prefix": "SPATIAL_SERVICE", "artifact": "spatial-service",
        "java_opts": "-Djava.awt.headless=true -Xmx2g -Xms1g",
        "memory": "-Xmx2g", "log_config": "spatial-logback.xml", "version": "3.1.0",
        "extra_config": "spatial-service-config", "stack": "512k",
        "extra_params": [{"key": "server.servlet.context-path", "value": "/ws"}],
    },
    "logger": {
        "desc": {"artifacts": "logger-service", "log_config_filename": "logback.xml",
                 "extra_config_name": "logger-config", "stack_size": "512k"},
        "prefix": "LOGGER", "artifact": "logger-service",
        "java_opts": "-Djava.awt.headless=true -Xmx1g -Xms1g",
        "memory": "-Xmx1g", "log_config": "logback.xml", "version": "4.6.1",
        "extra_config": "logger-config", "stack": "1m", "stack_size_var": "1m",
    },
    "collectory": {
        "desc": {"artifacts": "collectory", "log_config_filename": "logback.xml"},
        "prefix": "COLLECTORY", "artifact": "collectory",
        "java_opts": "-Djava.awt.headless=true -Xmx3g -Xms1g",
        "memory": "-Xmx3g", "log_config": "logback.xml", "version": "6.3.0",
        "extra_java_opts": "-Dgrails.plugin.sentry.dsn=https://key@sentry.example.org/3",
    },
}

rendered = env.get_template("docker-compose.env.j2").render(
    service_java_opts_dict={k: c["java_opts"] for k, c in CASES.items()},
    docker_services_desc={k: c["desc"] for k, c in CASES.items()},
    service_extra_params={k: c.get("extra_params", []) for k, c in CASES.items()},
    vars={
        **{f"{k.replace('-', '_')}_version": c["version"] for k, c in CASES.items()},
        **{f"{k.replace('-', '_')}_stack_size": c["stack_size_var"]
           for k, c in CASES.items() if c.get("stack_size_var")},
        **{f"{k.replace('-', '_')}_extra_java_opts": c["extra_java_opts"]
           for k, c in CASES.items() if c.get("extra_java_opts")},
    },
)

lines = {
    line.split("=", 1)[0]: line.split("=", 1)[1]
    for line in rendered.splitlines()
    if "_JAVA_OPTS=" in line and not line.startswith("#")
}

failures = []


def require(prefix, fragment, why):
    value = lines.get(prefix)
    if value is None:
        failures.append(f"{prefix} was not emitted at all")
    elif fragment not in value:
        failures.append(f"{prefix} is missing {fragment} ({why})\n      got: {value}")


def reject(prefix, fragment, why):
    value = lines.get(prefix, "")
    if fragment in value:
        failures.append(f"{prefix} carries {fragment} but {why}\n      got: {value}")


for key, case in CASES.items():
    prefix, artifact = case["prefix"] + "_JAVA_OPTS", case["artifact"]

    # Every service in the dict must produce a line. The template dropping one silently
    # is the same outcome as Ansible never adding it: JAVA_OPTS expands to empty.
    if prefix not in lines:
        failures.append(f"{prefix} was not emitted at all (service {key})")
        continue

    # Without these a service starts with none of its /data/<artifact>/config
    # overrides. The image puts them in ENV JAVA_OPTS, which the service replaces.
    require(prefix, f"-Dspring.config.additional-location=/data/{artifact}/config/",
            "config overrides would not be read")
    require(prefix, ",application-local-config",
            "application-local-config would not be read")

    # The per-service name the role generates. Without it Spring reads the two stock
    # names and silently ignores <name>.properties -- the bug the `command:` overrides
    # existed to work around.
    if case.get("extra_config"):
        # application-local-config goes LAST so the operator's overrides beat the generated file
        require(prefix,
                f"-Dspring.config.name=application,{case['extra_config']},application-local-config",
                "the role-generated per-service config would not be read, or would override application-local-config")
    else:
        require(prefix, "-Dspring.config.name=application,application-local-config",
                "it declares no extra_config_name")

    # Only where the desc asks for it; everyone else keeps the JVM default. An
    # inventory <key>_stack_size wins over the desc.
    if case.get("stack"):
        require(prefix, f"-Xss{case['stack']}", "stack size must reach the JVM")
    else:
        reject(prefix, "-Xss", "it declares no stack_size")

    # Raw JVM options from the desc, verbatim; nobody else gets any.
    flags = case["desc"].get("jvm_flags", [])
    for flag in flags:
        require(prefix, f" {flag}", "a jvm_flags entry must reach the JVM")
    if not flags:
        reject(prefix, "--add-opens", "it declares no jvm_flags")

    # Propagated from Ansible, not computed here -- see SCOPE in the header.
    require(prefix, case["memory"], "the assembled JAVA_OPTS was not passed through")

    # The data dir is the artifact, not the docker_services_desc key: ala_hub -> ala-hub.
    if artifact != key:
        reject(prefix, f"/data/{key}/", f"the artifact is {artifact}, not the key {key}")

    require(prefix, f"-Dhttp.agent={key}/{case['version']}", "user agent identifies the service")

    # Only when the service declares one, matching what build.py does.
    if case["log_config"]:
        require(prefix, f"-Dlogging.config=/data/{artifact}/config/{case['log_config']}",
                "logging config path")
    else:
        reject(prefix, "-Dlogging.config", "it declares no log_config_filename")

    for param in case.get("extra_params", []):
        require(prefix, f"-D{param['key']}={param['value']}", "extra_params must reach the JVM")

    # Appended last, so it can override anything before it; nobody else gets it.
    if case.get("extra_java_opts"):
        if not lines[prefix].endswith(" " + case["extra_java_opts"]):
            failures.append(f"{prefix} must END with the inventory {key}_extra_java_opts\n      got: {lines[prefix]}")
    else:
        reject(prefix, "sentry", "it declares no extra_java_opts")

# A prefix collision would silently overwrite one service's options with another's.
if len(lines) != len(CASES):
    failures.append(f"expected {len(CASES)} *_JAVA_OPTS lines, got {len(lines)}: {sorted(lines)}")

# A data hub with its own heap (generate-compose.yml, "Hub heaps") gets the portal's
# line with only -Xmx/-Xms swapped, under <SERVICE>_<PKG>_JAVA_OPTS. A hub without one
# gets no line and its fragment falls back to the portal's variable.
hub_rendered = env.get_template("docker-compose.env.j2").render(
    service_java_opts_dict={"ala_hub": CASES["ala_hub"]["java_opts"]},
    docker_services_desc={"ala_hub": CASES["ala_hub"]["desc"]},
    service_extra_params={},
    vars={"ala_hub_version": "8.3.0"},
    hub_java_heaps=[{"service": "ala_hub", "pkg": "col-marinas", "env": "COL_MARINAS",
                     "max": "1536m", "min": "256m"},
                    {"service": "regions", "pkg": "col-marinas", "env": "COL_MARINAS",
                     "max": "512m", "min": "256m"}],
)
hub_lines = {
    line.split("=", 1)[0]: line.split("=", 1)[1]
    for line in hub_rendered.splitlines() if "_JAVA_OPTS=" in line
}
portal, hub = hub_lines.get("BIOCACHE_HUB_JAVA_OPTS", ""), hub_lines.get("BIOCACHE_HUB_COL_MARINAS_JAVA_OPTS")
if hub is None:
    failures.append(f"hub heap: BIOCACHE_HUB_COL_MARINAS_JAVA_OPTS not emitted: {sorted(hub_lines)}")
elif hub != portal.replace("-Xmx4g", "-Xmx1536m").replace("-Xms2g", "-Xms256m"):
    failures.append(f"hub heap: only -Xmx/-Xms may differ from the portal's line\n      portal: {portal}\n      hub:    {hub}")
if "-Xmx4g -Xms2g" not in portal:
    failures.append(f"hub heap: the portal's own line changed: {portal}")
if any(k.startswith("REGIONS") for k in hub_lines):
    failures.append("hub heap: a heap for a service the host has no JAVA_OPTS for (regions) produced a line")

# Out-of-memory handling (defaults/main.yml, jvm_exit_on_oom). By default every line exits
# on OOM and none dumps the heap; the flags lead the tail, so a per-service
# <service>_extra_java_opts (last) can turn them back off.
for key, case in CASES.items():
    prefix = case["prefix"] + "_JAVA_OPTS"
    require(prefix, " -XX:+ExitOnOutOfMemoryError", "a JVM that survives an OOM serves nothing and never restarts")
    reject(prefix, "HeapDumpOnOutOfMemoryError", "heap dumps are opt-in (jvm_heap_dump_on_oom)")
    value = lines.get(prefix, "")
    if case.get("extra_java_opts") and value.find("ExitOnOutOfMemoryError") > value.find(case["extra_java_opts"]):
        failures.append(f"{prefix}: ExitOnOutOfMemoryError must come before {key}_extra_java_opts so it can be overridden")


def render_one(key, extra_vars):
    case = CASES[key]
    out = env.get_template("docker-compose.env.j2").render(
        service_java_opts_dict={key: case["java_opts"]},
        docker_services_desc={key: case["desc"]},
        service_extra_params={},
        vars={f"{key.replace('-', '_')}_version": case["version"], **extra_vars},
    )
    return next((l.split("=", 1)[1] for l in out.splitlines() if l.startswith(case["prefix"] + "_JAVA_OPTS=")), "")


off = render_one("userdetails", {"jvm_exit_on_oom": False})
if "ExitOnOutOfMemoryError" in off:
    failures.append(f"oom: jvm_exit_on_oom=false still emits the flag\n      got: {off}")

dump = render_one("ala_hub", {"jvm_heap_dump_on_oom": True})
for flag in ("-XX:+ExitOnOutOfMemoryError", "-XX:+HeapDumpOnOutOfMemoryError", "-XX:HeapDumpPath=/data/ala-hub "):
    if flag not in dump + " ":
        failures.append(f"oom: jvm_heap_dump_on_oom=true is missing {flag.strip()} (default path is /data/<artifact>)\n      got: {dump}")

dump_path = render_one("userdetails", {"jvm_heap_dump_on_oom": "true", "jvm_heap_dump_path": "/tmp/dumps"})
if "-XX:HeapDumpPath=/tmp/dumps" not in dump_path:
    failures.append(f"oom: jvm_heap_dump_path is not honoured\n      got: {dump_path}")

if failures:
    print("❌ JAVA_OPTS env generation is incomplete:\n")
    for failure in failures:
        print(f"   - {failure}")
    sys.exit(1)

print(f"✅ JAVA_OPTS env generation complete for {len(lines)} service(s).")
PYTHON

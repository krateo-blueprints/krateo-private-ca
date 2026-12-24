#!/usr/bin/env python3
"""CI gate: the optional Secret copy of the CA certificate (`bundle.secret`) must stay safe and optional.

WHY. trust-manager names every target after its Bundle. This chart's CA Secret (name `ca.name`) holds
the CA's PRIVATE KEY, and `ca.name` and `bundle.name` are both `krateo-private-ca` by default. A Secret
target whose Bundle carried that name would write into the key's own Secret, and a Secret target in
the release namespace would write next to it. So the option renders a Bundle of its own, with its own
name and only a Secret target, reads only `tls.crt`, and refuses the unsafe combinations.

WHAT IT CHECKS (each by rendering the real chart with helm; needs helm and pyyaml).
  1. Default values: no Bundle at all, as before (the ConfigMap Bundle needs `bundle.namespaces`).
  2. Enabled: a second Bundle named `bundle.secret.name`, only a Secret target (key `bundle.secret.key`),
     the same namespaces, source `tls.crt` of the CA Secret; the first Bundle is byte-for-byte what
     it is with the option off.
  3. No Bundle in any render, whatever the values, names `tls.key`.
  4. Refusals, each naming its key: enabled without a name; a name equal to `ca.name`, `bundle.name`
     or `<ca.name>-bootstrap` (also with non-default names); no namespaces; the release namespace in
     the list.
  5. The schema: `bundle.secret` is closed, every string in it has `maxLength`, and the schema uses no
     if/then/else/oneOf/anyOf/allOf/not anywhere.
  6. With --baseline DIR (a chart directory of the previous release, e.g. from `git archive`): the
     default render is byte-identical to that chart's, for three value sets.

SELF-TEST. Before judging the chart, the detector for rule 3 runs on a mutant (a Bundle reading
`tls.key`) and on a control (one reading `tls.crt`). If the mutant passes or the control fails, the
gate itself is broken and says so.

Usage: hack/check-bundle-secret.py [--baseline DIR]   (from the repo root; needs helm and pyyaml)
"""
import argparse
import copy
import json
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

CHART = Path("helm/krateo-private-ca")
NS = "cert-manager"
FORBIDDEN_SCHEMA_KEYWORDS = {"if", "then", "else", "oneOf", "anyOf", "allOf", "not"}


def names_tls_key(bundle):
    """True when a Bundle document mentions `tls.key` anywhere (source or target)."""
    return "tls.key" in json.dumps(bundle)


def self_test():
    errors = []
    mutant = {"kind": "Bundle", "spec": {"sources": [{"secret": {"name": "x", "key": "tls.key"}}]}}
    control = {"kind": "Bundle", "spec": {"sources": [{"secret": {"name": "x", "key": "tls.crt"}}]}}
    if not names_tls_key(mutant):
        errors.append("self-test: a Bundle reading tls.key was NOT flagged")
    if names_tls_key(control):
        errors.append("self-test: a Bundle reading tls.crt WAS flagged")
    return errors


def stage(chart_dir, work):
    """A copy of the chart with the release placeholder version replaced, so helm accepts it."""
    dst = Path(work) / chart_dir.name
    shutil.copytree(chart_dir, dst)
    chart_yaml = dst / "Chart.yaml"
    chart_yaml.write_text(chart_yaml.read_text().replace("CHART_VERSION", "0.0.0-check"))
    return dst


def render(chart, sets=(), namespace=NS):
    cmd = ["helm", "template", "r", str(chart), "-n", namespace]
    for s in sets:
        cmd += ["--set", s]
    return subprocess.run(cmd, capture_output=True, text=True)


def docs(text):
    return [d for d in yaml.safe_load_all(text) if d]


def bundles(text):
    return [d for d in docs(text) if d.get("kind") == "Bundle"]


def schema_walk(node, path, errors):
    if isinstance(node, dict):
        for key in node:
            if key in FORBIDDEN_SCHEMA_KEYWORDS and path and path[-1] != "properties":
                errors.append(f"schema: keyword {key!r} at {'.'.join(path) or '<root>'} (not allowed)")
        for key, child in node.items():
            schema_walk(child, path + [key], errors)
    elif isinstance(node, list):
        for i, child in enumerate(node):
            schema_walk(child, path + [str(i)], errors)


def check_schema(errors):
    schema = json.loads((CHART / "values.schema.json").read_text())
    schema_walk(schema, [], errors)
    sec = schema["properties"]["bundle"]["properties"].get("secret")
    if not sec:
        errors.append("schema: bundle.secret is missing")
        return
    if sec.get("additionalProperties") is not False:
        errors.append("schema: bundle.secret is not closed (additionalProperties: false)")
    for key, child in sec["properties"].items():
        if child.get("type") == "string" and "maxLength" not in child:
            errors.append(f"schema: bundle.secret.{key} is a string without maxLength")
        if child.get("type") == "array" and child.get("items", {}).get("type") == "string" \
                and "maxLength" not in child["items"]:
            errors.append(f"schema: bundle.secret.{key}[] items are strings without maxLength")
    values = yaml.safe_load((CHART / "values.yaml").read_text())
    declared = set(values["bundle"]["secret"])
    if declared != set(sec["properties"]):
        errors.append(f"schema: bundle.secret keys differ from values.yaml: {sorted(declared ^ set(sec['properties']))}")
    if values["bundle"]["secret"].get("enabled") is not False:
        errors.append("values.yaml: bundle.secret.enabled must default to false")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--baseline")
    args = ap.parse_args()

    errors = self_test()
    if errors:
        print("\n".join(errors))
        return 1
    check_schema(errors)

    with tempfile.TemporaryDirectory() as work:
        chart = stage(CHART, work)
        good = ["bundle.secret.enabled=true", "bundle.secret.name=krateo-ca-cert", "bundle.secret.namespaces={app,tools}"]

        def must_fail(label, sets, expect, namespace=NS):
            r = render(chart, sets, namespace)
            if r.returncode == 0:
                errors.append(f"refusal: {label} was NOT refused")
            elif expect not in r.stderr:
                errors.append(f"refusal: {label} was refused, but the message does not name {expect!r}: {r.stderr.strip()[:200]}")

        # 1. default
        d = render(chart)
        if d.returncode:
            errors.append("default render failed: " + d.stderr.strip()[:300])
            default_bundles = []
        else:
            default_bundles = bundles(d.stdout)
            if default_bundles:
                errors.append("default render: expected no Bundle at all (bundle.namespaces is empty and bundle.secret is off)")
        # the ConfigMap Bundle only renders with namespaces; use it for the byte comparison
        with_cm = ["bundle.namespaces={app}"]
        off = render(chart, with_cm)
        on = render(chart, with_cm + good)
        if off.returncode or on.returncode:
            errors.append("render with the option off/on failed: " + (off.stderr + on.stderr).strip()[:300])
        else:
            by_kind = lambda bs, k: [b for b in bs if k in b["spec"]["target"]]
            off_b, on_b = bundles(off.stdout), bundles(on.stdout)
            if len(off_b) != 1 or len(by_kind(off_b, "configMap")) != 1 or len(on_b) != 2 \
                    or len(by_kind(on_b, "configMap")) != 1 or len(by_kind(on_b, "secret")) != 1:
                errors.append(f"expected 1 ConfigMap Bundle off, and 1 ConfigMap + 1 Secret Bundle on, got {len(off_b)} and {len(on_b)}")
            else:
                if by_kind(on_b, "configMap")[0] != off_b[0]:
                    errors.append("the ConfigMap Bundle changed when bundle.secret was enabled")
                sec = by_kind(on_b, "secret")[0]
                tgt = sec["spec"]["target"]
                if sec["metadata"]["name"] != "krateo-ca-cert":
                    errors.append("the Secret Bundle is not named bundle.secret.name")
                if set(tgt) != {"secret", "namespaceSelector"} or tgt["secret"] != {"key": "ca.crt"}:
                    errors.append(f"the Secret Bundle target is not only a Secret with the key: {tgt}")
                if tgt["namespaceSelector"]["matchExpressions"][0]["values"] != ["app", "tools"]:
                    errors.append("the Secret Bundle namespaces are not the listed ones")
                if sec["spec"]["sources"] != [{"secret": {"name": "krateo-private-ca", "key": "tls.crt"}}]:
                    errors.append(f"the Secret Bundle source is not only tls.crt of the CA Secret: {sec['spec']['sources']}")
            # the rest of the render is untouched by the option
            rest = lambda t: [x for x in docs(t) if x.get("kind") != "Bundle"]
            if rest(off.stdout) != rest(on.stdout):
                errors.append("a non-Bundle object changed when bundle.secret was enabled")

        # 3. tls.key in no Bundle, across a spread of renders
        spread = [[], with_cm, with_cm + good, good + ["bundle.enabled=false"],
                  good + ["ca.name=other-ca", "bundle.name=other-bundle", "bundle.secret.key=my.crt"]]
        for sets in spread:
            r = render(chart, sets)
            if r.returncode:
                errors.append(f"render {sets} failed: {r.stderr.strip()[:200]}")
                continue
            for b in bundles(r.stdout):
                if names_tls_key(b):
                    errors.append(f"a Bundle names tls.key in render {sets}")

        # 4. refusals
        must_fail("enabled without a name", ["bundle.secret.enabled=true", "bundle.secret.namespaces={app}"], "bundle.secret.name")
        must_fail("name equal to ca.name", ["bundle.secret.enabled=true", "bundle.secret.name=krateo-private-ca",
                                            "bundle.secret.namespaces={app}"], "bundle.secret.name")
        must_fail("name equal to a custom ca.name", ["bundle.secret.enabled=true", "ca.name=my-ca",
                                                     "bundle.secret.name=my-ca", "bundle.secret.namespaces={app}"], "bundle.secret.name")
        must_fail("name equal to bundle.name", ["bundle.secret.enabled=true", "bundle.name=published",
                                                "bundle.secret.name=published", "bundle.secret.namespaces={app}"], "bundle.secret.name")
        must_fail("name equal to the bootstrap Issuer name", ["bundle.secret.enabled=true",
                                                              "bundle.secret.name=krateo-private-ca-bootstrap",
                                                              "bundle.secret.namespaces={app}"], "bundle.secret.name")
        must_fail("no namespaces", ["bundle.secret.enabled=true", "bundle.secret.name=krateo-ca-cert"], "bundle.secret.namespaces")
        must_fail("the release namespace in the list", ["bundle.secret.enabled=true", "bundle.secret.name=krateo-ca-cert",
                                                        "bundle.secret.namespaces={app,cert-manager}"], "bundle.secret.namespaces")
        must_fail("the release namespace in the list (custom namespace)",
                  ["bundle.secret.enabled=true", "bundle.secret.name=krateo-ca-cert", "trustNamespace=trust",
                   "bundle.secret.namespaces={trust}"], "bundle.secret.namespaces", namespace="trust")
        # the option off must not be bothered by the same values
        off_ok = render(chart, ["bundle.secret.name=krateo-private-ca", "bundle.secret.namespaces={cert-manager}"])
        if off_ok.returncode:
            errors.append("with bundle.secret.enabled=false a unsafe-looking name/namespace was refused: " + off_ok.stderr.strip()[:200])
        # schema refusals
        for label, sets in [("unknown key under bundle.secret", ["bundle.secret.bogus=1"]),
                            ("a name over 253 characters", ["bundle.secret.name=" + "a" * 254])]:
            if render(chart, sets).returncode == 0:
                errors.append(f"schema: {label} was NOT refused")

        # 6. byte identity with the previous release
        if args.baseline:
            Path(work, "base").mkdir()
            base = stage(Path(args.baseline), work + "/base")
            for sets in ([], ["bundle.namespaces={app}"],
                         ["issuance[0].name=a", "issuance[0].namespaces={n}", "issuance[0].dnsNames={a.n.svc}",
                          "maxDuration=2160h", "bundle.namespaces={x,y}"]):
                a, b = render(base, sets), render(chart, sets)
                if a.returncode or b.returncode:
                    errors.append(f"baseline compare {sets}: a render failed: {(a.stderr + b.stderr).strip()[:200]}")
                elif a.stdout != b.stdout:
                    errors.append(f"baseline compare {sets}: the default render CHANGED")

    if errors:
        print("\n".join(errors))
        return 1
    print("bundle.secret: all checks passed" + (" (with baseline compare)" if args.baseline else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""CI gate: text fields are quoted by the templates themselves, not only checked by the schema.

Renders the chart without the schema (--skip-schema-validation), with a text that has line breaks and quotes and with one that has a
control character in every free field, and compares the result with the same render under plain names: the objects must be the
same, apart from the text itself. Every list must keep its items. With the schema on, the same texts must be refused in every list.

Usage: hack/check-text-fields.py [CHART_DIR]   (repo root; needs helm >= 3.16 and pyyaml)
"""
import json, shutil, subprocess, sys, tempfile
from pathlib import Path
import yaml

CHART = Path(sys.argv[1] if len(sys.argv) > 1 else "helm/krateo-private-ca")
MARK = "plaintext"
TEXTS = {"line breaks and quotes": "x\"\n---\ny: 'z'", "a control character": "app\x7f"}


def values(t):
    return {
        "ca": {"name": t + "a", "commonName": t, "duration": t, "renewBefore": t, "privateKey": {"algorithm": t}},
        "certManager": {"serviceAccount": {"name": t, "namespace": t}},
        "maxDuration": t,
        "issuance": [{"name": t, "namespaces": [t], "dnsNames": [t]}],
        "bundle": {"name": t + "b", "key": t, "namespaces": [t],
                   "secret": {"enabled": True, "name": t + "c", "key": t, "namespaces": [t]}},
    }


def put(o, t):
    """The object with the plain name replaced by the text."""
    if isinstance(o, dict):
        return {k: put(v, t) for k, v in o.items()}
    if isinstance(o, list):
        return [put(v, t) for v in o]
    if isinstance(o, str) and o.startswith("self in "):
        return "self in " + json.dumps(put(json.loads(o[len("self in "):]), t), separators=(",", ":"), ensure_ascii=False)
    return o.replace(MARK, t) if isinstance(o, str) else o


LISTS = ["issuance/0/namespaces/0", "issuance/0/dnsNames/0", "bundle/namespaces/0", "bundle/secret/namespaces/0"]
errors = []
with tempfile.TemporaryDirectory() as work:
    chart = Path(work, "chart")
    shutil.copytree(CHART, chart)
    cy = chart / "Chart.yaml"
    cy.write_text(cy.read_text().replace("CHART_VERSION", "0.0.0-ci"))

    def render(t, schema=False):
        f = Path(work, "values.yaml")
        f.write_text(json.dumps(values(t)))
        p = subprocess.run(["helm", "template", "r", str(chart), "-n", "cert-manager", "-f", str(f),
                            *([] if schema else ["--skip-schema-validation"])], capture_output=True, text=True)
        if p.returncode:
            return None, p.stderr.strip()
        # the order follows the names, so it is not compared
        return [d for d in yaml.safe_load_all(p.stdout) if d], ""

    order = lambda ds: sorted(json.dumps(d, sort_keys=True) for d in ds)
    plain, err = render(MARK)
    if plain is None:
        sys.exit(f"::error::the plain render failed: {err[:300]}")
    if sum(MARK in json.dumps(d) for d in plain) < 10:
        sys.exit("::error::self-test: the plain render does not carry the text in its objects")
    for label, t in TEXTS.items():
        got, err = render(t)
        if got is None:
            errors.append(f"{label}: the render is not valid: {err[:300]}")
        elif order(got) != order(put(plain, t)):
            errors.append(f"{label}: the objects differ from the plain render by more than the text")
        got, err = render(t, schema=True)
        missing = [x for x in LISTS if got is not None or f"/{x}'" not in err]
        if missing:
            errors.append(f"{label}: the schema does not refuse it in {missing}")
for e in errors:
    print(f"::error::{e}")
if errors:
    sys.exit(1)
print(f"text fields: {len(TEXTS)} texts stay inside their fields in {len(plain)} objects")

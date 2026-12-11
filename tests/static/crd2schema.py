#!/usr/bin/env python3
"""Convert CustomResourceDefinitions to JSON schemas for kubeconform.

  crd2schema.py OUT_DIR FILE...

Reads every YAML document of every FILE, keeps the CustomResourceDefinitions and writes
OUT_DIR/<group>/<kind>_<version>.json (kind lower-cased). Objects that declare properties and do
not preserve unknown fields get additionalProperties=false, so kubeconform -strict rejects unknown keys.
"""
import json
import os
import sys

import yaml


def strict(node):
    """node is a schema; walk only the keywords that hold sub-schemas (a property may itself be called "properties")."""
    if not isinstance(node, dict):
        return
    if node.pop("x-kubernetes-int-or-string", False) and "anyOf" not in node and "oneOf" not in node:
        node.pop("type", None)
        node["oneOf"] = [{"type": "string"}, {"type": "integer"}]
    props = node.get("properties")
    if isinstance(props, dict):
        if "additionalProperties" not in node and not node.get("x-kubernetes-preserve-unknown-fields"):
            node["additionalProperties"] = False
        for value in props.values():
            strict(value)
    if isinstance(node.get("items"), dict):
        strict(node["items"])
    if isinstance(node.get("additionalProperties"), dict):
        strict(node["additionalProperties"])


def convert(out_dir, files):
    written = 0
    for path in files:
        with open(path, encoding="utf-8") as fh:
            for doc in yaml.safe_load_all(fh):
                if not isinstance(doc, dict) or doc.get("kind") != "CustomResourceDefinition":
                    continue
                group = doc["spec"]["group"]
                kind = doc["spec"]["names"]["kind"].lower()
                for version in doc["spec"]["versions"]:
                    schema = (version.get("schema") or {}).get("openAPIV3Schema")
                    if not schema:
                        continue
                    strict(schema)
                    meta = schema.get("properties", {}).get("metadata")
                    if isinstance(meta, dict):
                        meta.pop("additionalProperties", None)
                    os.makedirs(os.path.join(out_dir, group), exist_ok=True)
                    with open(os.path.join(out_dir, group, "%s_%s.json" % (kind, version["name"])), "w", encoding="utf-8") as out:
                        json.dump(schema, out)
                    written += 1
    return written


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__)
        return 2
    count = convert(argv[1], argv[2:])
    if count == 0:
        print("FAIL: no CustomResourceDefinition found in %d file(s)" % (len(argv) - 2))
        return 1
    print("ok: %d schemas written to %s" % (count, argv[1]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))

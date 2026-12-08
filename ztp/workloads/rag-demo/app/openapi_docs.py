"""OpenAPI (Swagger 2.0 or OpenAPI 3) -> short Markdown documents: one per operation and one per schema.

Chunking matters in RAG: cut every 200 tokens, a YAML spec gives chunks that have lost the operation they belong
to. One document per operation, starting with a line that says what it is, keeps each chunk meaningful.
"""
import yaml

METHODS = ("get", "post", "put", "patch", "delete")


def load_openapi(text):
    """The parsed spec if the text is a Swagger / OpenAPI document, else None."""
    try:
        d = yaml.safe_load(text)
    except Exception:
        return None
    if isinstance(d, dict) and isinstance(d.get("paths"), dict) and ("swagger" in d or "openapi" in d):
        return d
    return None


def _clean(text, limit):
    return " ".join(str(text or "").split())[:limit]


def openapi_documents(d, max_fields=15):
    """[(name, markdown)]: one document per operation, then one per schema."""
    schemas = d.get("definitions") or (d.get("components") or {}).get("schemas") or {}
    base = d.get("basePath") or ((d.get("servers") or [{}])[0].get("url", "") if d.get("servers") else "")
    title = _clean(d.get("info", {}).get("title", "API"), 80)

    def ref(s):
        return s["$ref"].split("/")[-1] if isinstance(s, dict) and "$ref" in s else None

    def kind(s):
        if not isinstance(s, dict):
            return "?"
        if ref(s):
            return ref(s)
        if s.get("type") == "array":
            return f"array of {kind(s.get('items', {}))}"
        if "enum" in s:
            return f"{s.get('type', 'string')}: {' | '.join(map(str, s['enum'][:12]))}"
        return s.get("type", "object")

    def fields(name, limit, width):
        s = schemas.get(name, {})
        required = set(s.get("required", []))
        out = []
        for i, (p, v) in enumerate((s.get("properties") or {}).items()):
            if i >= limit:
                out.append("- ...")
                break
            desc = _clean(v.get("description"), width)
            out.append(f"- `{p}` ({kind(v)}{', required' if p in required else ''}){': ' + desc if desc else ''}")
        return out

    docs = []
    for path, item in d["paths"].items():
        for method in METHODS:
            op = item.get(method)
            if not op:
                continue
            what = _clean(op.get("summary") or op.get("description"), 300)
            lines = [f"{title} API: {method.upper()} {base}{path} (operation {op.get('operationId', '?')}, "
                     f"tags {', '.join(op.get('tags', [])) or '-'}). {what}"]
            if op.get("summary") and op.get("description"):
                lines.append(_clean(op["description"], 600))
            body = None
            for prm in (item.get("parameters") or []) + (op.get("parameters") or []):
                if prm.get("in") == "body":
                    body = ref(prm.get("schema", {}))
                    lines.append(f"- request body: {kind(prm.get('schema', {}))}")
                else:
                    desc = _clean(prm.get("description"), 150)
                    lines.append(f"- {prm.get('in')} parameter `{prm.get('name')}` ({kind(prm.get('schema', prm))}"
                                 f"{', required' if prm.get('required') else ''}){': ' + desc if desc else ''}")
            for ctype, c in ((op.get("requestBody") or {}).get("content") or {}).items():
                body = ref(c.get("schema", {})) or body
                lines.append(f"- request body ({ctype}): {kind(c.get('schema', {}))}")
            if body in schemas:
                lines.append(f"Fields of `{body}`:")
                lines += fields(body, max_fields, 120)
            codes = []
            for code, r in (op.get("responses") or {}).items():
                s = r.get("schema") or next(iter((r.get("content") or {}).values()), {}).get("schema")
                codes.append(f"{code}{' ' + kind(s) if s else ''}")
            if codes:
                lines.append("Responses: " + ", ".join(codes))
            docs.append((f"{method.upper()} {path}", "\n".join(lines)))
    for name, s in schemas.items():
        lines = [f"{title} API: schema {name} (a data type of the requests and responses)."]
        if s.get("description"):
            lines.append(_clean(s["description"], 400))
        if "enum" in s:
            lines.append("Values: " + ", ".join(map(str, s["enum"][:40])))
        lines += fields(name, 40, 160)
        docs.append((f"schema {name}", "\n".join(lines)))
    return docs


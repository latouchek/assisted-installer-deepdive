#!/usr/bin/env bash
# A legal knowledge base through the API: the RAG of OpenShift AI (OGX) step by step, with curl
# (docs/law-rag-api.md). Each step prints the HTTP call, then what it returned.
#
# Usage: scripts/law-rag-demo.sh [--pause] [spoke]     default spoke: spoke03
#   --pause   wait for Enter between the steps (for a live demo)
# Needs: oc, curl, jq; the vector store codes-juridiques filled by the pipeline law-ingest
# (scripts/rag-ingest.sh spoke03 law-ingest).
#
# The LLM is a server shared with a research platform: the steps that call it (6 to 8) are skipped between
# 23:00 and 06:30, Paris time, and they run one request at a time.
set -euo pipefail
PAUSE=false
[ "${1:-}" = "--pause" ] && { PAUSE=true; shift; }
SPOKE=${1:-spoke03}
KUBE=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-$SPOKE
MODEL=${MODEL:-vllm-inference/corpes-local}
EMBEDDING=${EMBEDDING:-vllm-embedding/embeddings-bge-m3}
PORT=${PORT:-18321}
OGX=http://localhost:$PORT/v1

# The OGX server is not exposed outside the cluster (NetworkPolicy of the operator): a port-forward reaches it
oc --kubeconfig "$KUBE" -n rag-demo port-forward svc/law-ogx-service "$PORT:8321" >/dev/null 2>&1 &
PF=$!
trap 'kill $PF 2>/dev/null' EXIT
for _ in $(seq 1 20); do curl -s -o /dev/null "$OGX/health" && break; sleep 1; done

step() {
  echo
  echo "=== Step $1. $2"
  if $PAUSE; then read -r -p "(Enter)" _; fi
}
show() { echo "\$ $*" | sed -E "s#http://localhost:$PORT#\$OGX#g"; }
llm_allowed() {
  local t
  t=$(TZ=Europe/Paris date +%H%M)
  [ "$t" -ge 0630 ] && [ "$t" -lt 2300 ]
}

step 1 "Models of the server: an LLM and an embedding model, both served by vLLM"
show curl -s "$OGX/models"
curl -s "$OGX/models" | jq -r '.data[] | "  \(.id)  (\(.custom_metadata.model_type // .model_type // "?"))"'

step 2 "The vector store: one file per article in force, filled by the pipeline law-ingest"
show curl -s "$OGX/vector_stores"
STORE=$(curl -s "$OGX/vector_stores" | jq -r '.data[] | select(.name=="codes-juridiques") | .id')
[ -n "$STORE" ] || { echo "no vector store codes-juridiques: scripts/rag-ingest.sh $SPOKE law-ingest" >&2; exit 1; }
curl -s "$OGX/vector_stores/$STORE" \
  | jq -r '"  \(.name)  \(.id)\n  file counter of the store: \(.file_counts.completed) (approximate on large stores)\n  embedding model: \(.metadata.embedding_model)"'

step 3 "Add a document by hand: upload a file, attach it to a vector store with attributes"
TMP=$(mktemp -d)
trap 'kill $PF 2>/dev/null; rm -rf "$TMP"' EXIT
cat > "$TMP/note.md" <<'EOF'
Note de service n° 2026-12 (exemple de démonstration)
Accueil du public en préfecture

Les demandes de titre de séjour déposées en ligne font l'objet d'un accusé de réception électronique. Le délai
d'instruction indiqué au demandeur court à compter de la réception d'un dossier complet.
EOF
show curl -s -F purpose=assistants -F "file=@note.md;type=text/markdown" "$OGX/files"
FILE=$(curl -s -F purpose=assistants -F "file=@$TMP/note.md;type=text/markdown" "$OGX/files" | jq -r .id)
echo "  file $FILE"
show curl -s -H 'Content-Type: application/json' -d '{"name": "demo-notes", "embedding_model": "'"$EMBEDDING"'"}' "$OGX/vector_stores"
DEMO=$(curl -s -H 'Content-Type: application/json' -d "{\"name\": \"demo-notes\", \"embedding_model\": \"$EMBEDDING\"}" \
  "$OGX/vector_stores" | jq -r .id)
BODY='{"file_id": "'"$FILE"'", "attributes": {"kind": "note de service", "service": "accueil"},
       "chunking_strategy": {"type": "static", "static": {"max_chunk_size_tokens": 300, "chunk_overlap_tokens": 50}}}'
show curl -s -H 'Content-Type: application/json' -d "'$BODY'" "$OGX/vector_stores/$DEMO/files"
curl -s -H 'Content-Type: application/json' -d "$BODY" "$OGX/vector_stores/$DEMO/files" \
  | jq -r '"  status: \(.status), \(.usage_bytes // 0) bytes, attributes: \(.attributes | tostring)"'

# Results are chunks: a long article can come back twice. Keep the first chunk of each article, in order.
ARTICLES='reduce .data[] as $x ([]; if any(.[]; .attributes.ref == $x.attributes.ref) then . else . + [$x] end)
  | .[:5][] | "  \(.score | . * 100 | round / 100)  \(.attributes.ref)\n        \(.attributes.source)"'

step 4 "Search the store: the nearest articles to a question, without any LLM"
Q="À quel âge la majorité est-elle fixée ?"
BODY=$(jq -n --arg q "$Q" '{query: $q, max_num_results: 8}')
show curl -s -H 'Content-Type: application/json' -d "'$BODY'" "$OGX/vector_stores/$STORE/search"
curl -s -H 'Content-Type: application/json' -d "$BODY" "$OGX/vector_stores/$STORE/search" | jq -r "$ARTICLES"

step 5 "Filtered search: the attributes of the articles restrict the search to one code"
Q="Quelle est la durée maximale de la rétention administrative ?"
FILTER='{"type": "eq", "key": "code", "value": "Code de l'"'"'entrée et du séjour des étrangers et du droit d'"'"'asile"}'
BODY=$(jq -n --arg q "$Q" --argjson f "$FILTER" '{query: $q, max_num_results: 8, filters: $f}')
show curl -s -H 'Content-Type: application/json' -d "'$BODY'" "$OGX/vector_stores/$STORE/search"
curl -s -H 'Content-Type: application/json' -d "$BODY" "$OGX/vector_stores/$STORE/search" | jq -r "$ARTICLES"

INSTRUCTIONS="Tu es l'assistant juridique d'une administration française. Cherche toujours dans les textes avec l'outil \
file_search avant de répondre. Réponds uniquement à partir des articles trouvés, en citant pour chaque affirmation \
l'article (code et numéro). Si les textes trouvés ne permettent pas de répondre, dis-le. Réponds en français, \
brièvement. Tu ne donnes pas de conseil juridique personnalisé."

answer() {  # $1 = JSON of the response: tools called, articles retrieved, answer, citations
  jq -r '
    ([.output[] | select(.type=="file_search_call")] | map("  search by the model: \(.queries | join(" | "))") | .[]),
    ([.output[] | select(.type=="file_search_call") | .results[]?] | unique_by(.attributes.ref) |
       map("  retrieved: \(.attributes.ref)  \(.attributes.source // "")") | .[]),
    "",
    # The model cites with markers <|id|>; the results of file_search say which article each id is
    ((reduce ([.output[] | select(.type=="file_search_call") | .results[]?][]) as $r ({}; .[$r.file_id] = $r.attributes.ref)) as $refs
     | [.output[] | select(.type=="message") | .content[]?.text] | join("")
     | gsub("\\s*<\\|(?<id>[^|>]+)\\|>"; " [\($refs[.id] // "?")]")),
    "",
    "  articles cited: \((reduce ([.output[] | select(.type=="file_search_call") | .results[]?][]) as $r ({}; .[$r.file_id] = $r.attributes.ref)) as $refs
       | [.output[] | select(.type=="message") | .content[]?.text] | join("")
       | ([scan("<\\|([^|>]+)\\|>")[0] | $refs[.] // empty] + [scan("art\\. [A-Za-z]*[0-9][A-Za-z0-9*-]*")]) | unique | join(" ; "))",
    "  tokens: \(.usage.input_tokens) in, \(.usage.output_tokens) out"' <<<"$1"
}

if ! llm_allowed; then
  echo; echo "Steps 6 to 8 call the LLM: not between 23:00 and 06:30 (Paris time)."
else
  step 6 "Ask: the Responses API with the tool file_search, one call for the whole RAG"
  Q="Combien de temps peut durer une garde à vue, et qui peut la prolonger ?"
  BODY=$(jq -n --arg m "$MODEL" --arg q "$Q" --arg i "$INSTRUCTIONS" --arg s "$STORE" \
    '{model: $m, input: $q, instructions: $i, store: true, temperature: 0.1, max_output_tokens: 600,
      tools: [{type: "file_search", vector_store_ids: [$s], max_num_results: 6}]}')
  show curl -s -H 'Content-Type: application/json' -d "'{model, input, instructions, tools: [{type: file_search, vector_store_ids: [...]}]}'" "$OGX/responses"
  R=$(curl -s -H 'Content-Type: application/json' -d "$BODY" "$OGX/responses")
  answer "$R"
  FIRST=$(jq -r .id <<<"$R")

  step 7 "Follow-up question: previous_response_id carries the conversation, the store keeps it"
  Q="Et la personne gardée à vue peut-elle demander à être assistée par un avocat ?"
  BODY=$(jq -n --arg m "$MODEL" --arg q "$Q" --arg i "$INSTRUCTIONS" --arg s "$STORE" --arg p "$FIRST" \
    '{model: $m, input: $q, instructions: $i, previous_response_id: $p, store: true, temperature: 0.1,
      max_output_tokens: 600, tools: [{type: "file_search", vector_store_ids: [$s], max_num_results: 6}]}')
  show curl -s -H 'Content-Type: application/json' -d "'{..., previous_response_id: \"$FIRST\"}'" "$OGX/responses"
  answer "$(curl -s -H 'Content-Type: application/json' -d "$BODY" "$OGX/responses")"

  step 8 "Ask within one code: the same filter, on the tool file_search"
  Q="Quel est l'âge minimum pour être électeur ?"
  FILTER='{"type": "eq", "key": "code", "value": "Code électoral"}'
  BODY=$(jq -n --arg m "$MODEL" --arg q "$Q" --arg i "$INSTRUCTIONS" --arg s "$STORE" --argjson f "$FILTER" \
    '{model: $m, input: $q, instructions: $i, store: false, temperature: 0.1, max_output_tokens: 400,
      tools: [{type: "file_search", vector_store_ids: [$s], max_num_results: 5, filters: $f}]}')
  show curl -s -H 'Content-Type: application/json' -d "'{..., tools: [{type: file_search, filters: {key: code, value: Code électoral}}]}'" "$OGX/responses"
  answer "$(curl -s -H 'Content-Type: application/json' -d "$BODY" "$OGX/responses")"
fi

step 9 "Clean up the demo store of step 3"
show curl -s -X DELETE "$OGX/vector_stores/$DEMO"
curl -s -X DELETE "$OGX/files/$FILE" >/dev/null
curl -s -X DELETE "$OGX/vector_stores/$DEMO" | jq -r '"  deleted: \(.deleted)"'

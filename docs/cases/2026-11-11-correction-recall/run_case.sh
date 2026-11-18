#!/usr/bin/env bash
# Caso Agorà — riproduzione isolata del path Qdrant, con FORWARD-LINK `superseded_by`.
#
# Autosufficiente: nessun Docker, nessuna rete. Usa i binari e il modello inclusi.
# Qdrant su 127.0.0.1:6344 (HTTP) / 6345 (gRPC); Memory Server su 127.0.0.1:3098.
# DB SQLite e storage Qdrant temporanei (creati e cancellati a ogni esecuzione).
#
# Cosa dimostra:
#   1. comportamento di default invariato (la ricerca restituisce la correzione e
#      nasconde l'originale superato);
#   2. collegamento ALL'INDIETRO (correzione -> originale) con with_chain/include_history;
#   3. collegamento IN AVANTI (originale -> correzione) tramite il campo
#      `superseded_by` presente sull'originale superato;
#   4. caso negativo separato;
#   5. nessuna re-indicizzazione: i punteggi di default restano quelli attesi.
#
# Uso:   ./run_case.sh
# Output: data/report.json (e riepilogo a schermo, con verdetto forward_link_ok)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"   # fastembed cerca .fastembed_cache nella cwd

BIN="$HERE/bin/siliceo-memory-rust"
QDRANT="$HERE/bin/qdrant"
SCHEMA="$HERE/data/schema.db"
DB="$HERE/data/case.db"
QSTOR="$HERE/data/qdrant-storage"
OUT="$HERE/data/report.json"
PORT="${PORT:-3098}"
QPORT="${QPORT:-6344}"
QGRPC="${QGRPC:-6345}"
BASE="http://127.0.0.1:$PORT"
QBASE="http://127.0.0.1:$QPORT"
LOG="$HERE/data/instance.log"
QLOG="$HERE/data/qdrant.log"

PID=""; QPID=""
cleanup() {
  [ -n "${PID:-}" ] && kill "$PID" 2>/dev/null || true
  [ -n "${QPID:-}" ] && kill "$QPID" 2>/dev/null || true
  wait "${PID:-}" 2>/dev/null || true
  wait "${QPID:-}" 2>/dev/null || true
}
trap cleanup EXIT

for f in "$BIN" "$QDRANT" "$SCHEMA"; do
  [ -e "$f" ] || { echo "manca $f"; exit 1; }
done

# 1. DB vuoto con schema (copiato fresco dallo schema incluso)
rm -rf "$DB" "$DB-wal" "$DB-shm" "$QSTOR" "$OUT"; mkdir -p "$QSTOR"
cp "$SCHEMA" "$DB"

# 2. Qdrant isolato (telemetria disattivata)
QDRANT__SERVICE__HOST=127.0.0.1 QDRANT__SERVICE__HTTP_PORT="$QPORT" QDRANT__SERVICE__GRPC_PORT="$QGRPC" \
  QDRANT__TELEMETRY_DISABLED=true \
  QDRANT__STORAGE__STORAGE_PATH="$QSTOR" "$QDRANT" >"$QLOG" 2>&1 &
QPID=$!
for i in $(seq 1 60); do curl -sf "$QBASE/healthz" >/dev/null 2>&1 && break; sleep 1; done
curl -sf "$QBASE/healthz" >/dev/null 2>&1 || { echo "Qdrant non parte; vedi $QLOG"; tail -20 "$QLOG"; exit 1; }

# 3. Memory Server isolato su Qdrant, catene ACCESE
DATABASE_URL="sqlite://$DB" PORT="$PORT" STORAGE_ENGINE=qdrant QDRANT_URL="$QBASE" \
  QDRANT_COLLECTION=case-test STATE_CHAINS=on EMBEDDING_MODE=local RUST_LOG=warn \
  "$BIN" >"$LOG" 2>&1 &
PID=$!
H=""
for i in $(seq 1 120); do
  H=$(curl -s --max-time 2 "$BASE/api/health" || true)
  case "$H" in *'"qdrant_ok":true'*'"embedding_ok":true'*) break;; esac
  sleep 1
done
echo "$H" | grep -q '"qdrant_ok":true' || { echo "health qdrant fallito: $H"; tail -30 "$LOG"; exit 1; }
echo "$H" | grep -q '"embedding_ok":true' || { echo "health embedding fallito: $H"; tail -30 "$LOG"; exit 1; }

# 4. store: originale, correzione (supersedes), negativo
post() { curl -s --max-time 120 -X POST "$BASE$1" -H 'Content-Type: application/json' -d "$2"; }
O=$(post /api/memory/store '{"content":"La porta del laboratorio era chiusa.","tier":"working","source":"case-test","identity":"case-test"}')
OID=$(echo "$O" | python3 -c 'import sys,json;print(json.load(sys.stdin)["memory"]["id"])')
C=$(post /api/memory/store "{\"content\":\"La porta del laboratorio era aperta.\",\"tier\":\"working\",\"source\":\"case-test\",\"identity\":\"case-test\",\"supersedes\":[\"$OID\"]}")
CID=$(echo "$C" | python3 -c 'import sys,json;print(json.load(sys.stdin)["memory"]["id"])')
N=$(post /api/memory/store '{"content":"Le maree seguono la luna e il sole.","tier":"working","source":"case-test","identity":"case-test"}')
NID=$(echo "$N" | python3 -c 'import sys,json;print(json.load(sys.stdin)["memory"]["id"])')

# 5. search/retrieve (default, con catena, con history, negativo)
S0=$(post /api/memory/search '{"query":"La porta del laboratorio","limit":5,"tier":"working","identity":"case-test"}')
S1=$(post /api/memory/search '{"query":"La porta del laboratorio","limit":5,"tier":"working","identity":"case-test","with_chain":true}')
S2=$(post /api/memory/search '{"query":"La porta del laboratorio","limit":5,"tier":"working","identity":"case-test","include_history":true,"with_chain":true}')
SN=$(post /api/memory/search '{"query":"Le maree seguono la luna e il sole.","limit":1,"tier":"working","identity":"case-test"}')
R0=$(curl -s --max-time 30 "$BASE/api/memory/retrieve?q=La%20porta%20del%20laboratorio&tier=working&identity=case-test&semantic=true&with_chain=true")
R1=$(curl -s --max-time 30 "$BASE/api/memory/retrieve?q=La%20porta%20del%20laboratorio&tier=working&identity=case-test&semantic=true&include_history=true&with_chain=true")

# 6. report + verdetto forward-link
python3 - "$OID" "$CID" "$NID" "$S0" "$S1" "$S2" "$SN" "$R0" "$R1" "$OUT" <<'PY'
import json,sys
OID,CID,NID=sys.argv[1:4]
def j(s):
    try: return json.loads(s)
    except Exception: return {}
def flat(results):
    out=[]
    for r in results:
        out.append({"id":r.get("id"),"content":r.get("content"),"sim":round(r.get("similarity",0),3),
                    "superseded_by":r.get("superseded_by"),
                    "history":[{"id":h.get("id"),"content":h.get("content")} for h in (r.get("supersedes_history") or [])]})
    return out
S0,S1,S2,SN,R0,R1=[j(x) for x in sys.argv[4:10]]

# elementi per id, dalle viste con history
def by_id(items):
    return {x["id"]:x for x in items}
all_items = by_id(flat(S2.get("results",[])))
orig  = all_items.get(OID, {})
corr  = all_items.get(CID, {})
neg_default = flat(SN.get("results",[]))

forward_link = {
    "original_superseded_by": orig.get("superseded_by"),
    "correction_superseded_by": corr.get("superseded_by"),
    "forward_link_ok": (orig.get("superseded_by") == CID) and (corr.get("superseded_by") is None),
    "default_hides_original": all(x["id"] != OID for x in flat(S0.get("results",[]))),
    "backward_link_ok": any(h.get("id") == OID for h in (corr.get("history") or [])),
    "negative_separate": bool(neg_default) and neg_default[0]["id"] == NID,
}

rep={"environment":{"state_chains":"on","storage_engine":"qdrant","qdrant_url":"http://127.0.0.1:6344","collection":"case-test","embedding_mode":"local"},
 "ids":{"original":OID,"correction":CID,"negative":NID},
 "forward_link":forward_link,
 "search_default":flat(S0.get("results",[])),
 "search_with_chain":flat(S1.get("results",[])),
 "search_include_history":flat(S2.get("results",[])),
 "search_negative_top1":neg_default,
 "retrieve_default":flat(R0.get("memories",[])),
 "retrieve_include_history":flat(R1.get("memories",[]))}
json.dump(rep,open(sys.argv[10],'w'),ensure_ascii=False,indent=1)
print(json.dumps(rep,ensure_ascii=False,indent=1))
print()
print("── VERDETTO ──")
print("forward_link_ok (originale porta superseded_by=correzione, correzione senza campo):", forward_link["forward_link_ok"])
print("default_hides_original (default nasconde l'originale superato):", forward_link["default_hides_original"])
print("backward_link_ok (correzione porta l'originale in history):", forward_link["backward_link_ok"])
print("negative_separate (il negativo resta separato):", forward_link["negative_separate"])
PY

echo
echo "Report scritto in: $OUT"

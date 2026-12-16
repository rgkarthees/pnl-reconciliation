#!/usr/bin/env bash
set -euo pipefail

# --- Argument Parsing ---
DRY_RUN=false
ANCHOR_DATE=""

for arg in "$@"; do
  case "$arg" in
    --dry-run)
      DRY_RUN=true
      ;;
    *)
      if [ -z "$ANCHOR_DATE" ]; then
        ANCHOR_DATE="$arg"
      else
        echo "ERROR: Unexpected argument: $arg" >&2
        echo "Usage: $0 [--dry-run] [YYYY-MM-DD]" >&2
        exit 2
      fi
      ;;
  esac
done

# --- Configuration ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$SCRIPT_DIR/.env}"
[ -f "$ENV_FILE" ] && set -a && source "$ENV_FILE" && set +a

API_URL="${API_URL:-http://localhost:3000/api/snapshot}"
OUTLET_ID="${DEFAULT_OUTLET_ID:?ERROR: DEFAULT_OUTLET_ID is not set}"
ANCHOR_DATE="${ANCHOR_DATE:-$(date +%F)}"
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"
ALERT_EMAIL="${ALERT_EMAIL:-}"

# --- Dependency Check ---
for cmd in curl jq awk sed column; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "ERROR: Missing required dependency: $cmd" >&2; exit 2; }
done

# --- Workspace & Concurrency Lock ---
TMP_DIR="$(mktemp -d)"

if [ "$DRY_RUN" = true ]; then
  OUT_DIR="$TMP_DIR/reports"
  LOCK_DIR="${LOCK_DIR:-/tmp/pnl_reconciliation_dryrun.lock}"
else
  OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/reports}"
  LOCK_DIR="${LOCK_DIR:-/tmp/pnl_reconciliation.lock}"
fi

mkdir -p "$OUT_DIR"

src="$OUT_DIR/pnl_simulation_${ANCHOR_DATE}.csv"
out="$OUT_DIR/pnl_residual_gaps_${ANCHOR_DATE}.csv"
log_file="$OUT_DIR/pnl_reconciliation_${ANCHOR_DATE}.log"

# --- Helpers ---
log() {
  local ts prefix=""
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  [ "$DRY_RUN" = true ] && prefix="[DRY-RUN] "
  printf '[%s] %s%s\n' "$ts" "$prefix" "$1" | tee -a "$log_file" >&2
}

send_alert() {
  local subject="$1"
  local body="$2"
  local payload

  if [ "$DRY_RUN" = true ]; then
    log "Alert suppressed: subject=\"$subject\""
    return 0
  fi

  if [ -n "$SLACK_WEBHOOK_URL" ]; then
    payload="$(jq -n --arg s "$subject" --arg b "$body" '{text: ("*" + $s + "*\n```" + $b + "```")}')"
    curl -fsS --connect-timeout 5 --max-time 10 -X POST \
      -H 'Content-type: application/json' \
      --data "$payload" \
      "$SLACK_WEBHOOK_URL" >/dev/null 2>&1 || log "WARN: Failed to deliver Slack alert"
  fi

  if [ -n "$ALERT_EMAIL" ]; then
    if command -v mail >/dev/null 2>&1; then
      printf '%s\n' "$body" | mail -s "$subject" "$ALERT_EMAIL" || log "WARN: Failed to send email via mail"
    elif command -v sendmail >/dev/null 2>&1; then
      {
        printf 'To: %s\nSubject: %s\n\n%s\n' "$ALERT_EMAIL" "$subject" "$body"
      } | sendmail -t || log "WARN: Failed to send email via sendmail"
    else
      log "WARN: ALERT_EMAIL is set but neither mail nor sendmail is installed"
    fi
  fi
}

if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  log "ERROR: Another reconciliation job is already running ($LOCK_DIR). Exiting."
  rm -rf "$TMP_DIR"
  exit 3
fi

cleanup() {
  rm -rf "$TMP_DIR" "$LOCK_DIR"
}
trap cleanup EXIT

tmp_src="$TMP_DIR/sim.csv"
tmp_out="$TMP_DIR/gaps.csv"

log "START anchor_date=$ANCHOR_DATE outlet_id=$OUTLET_ID api_url=$API_URL out_dir=$OUT_DIR"

# --- 1. Fetch /api/snapshot with Retries, Timeouts & Error Alerts ---
printf 'window,platform,current_net_profit,projected_net_profit,volume_profit_delta,projected_unit_profit,projected_promo_ad_pct,verdict\n' > "$tmp_src"

for win in daily weekly monthly yearly; do
  for plat in all swiggy zomato; do
    if ! resp="$(curl -fsS --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 30 -G "$API_URL" \
      --data-urlencode "outlet_id=$OUTLET_ID" \
      --data-urlencode "platform=$plat" \
      --data-urlencode "window=$win" \
      --data-urlencode "anchor_date=$ANCHOR_DATE" \
      --data-urlencode "phase=next" \
      --data-urlencode "extra_discount_pct=10" \
      --data-urlencode "extra_ad_inr=2000" \
      --data-urlencode "price_hike_pct=25" \
      --data-urlencode "extra_orders=15" 2>&1)"; then
      err_msg="API fetch failed for outlet=$OUTLET_ID date=$ANCHOR_DATE window=$win platform=$plat | detail=$resp"
      log "ERROR: $err_msg"
      send_alert "PnL Reconciliation API Error ($ANCHOR_DATE)" "$err_msg"
      exit 1
    fi

    printf '%s\n' "$resp" | jq -r --arg w "$win" --arg p "$plat" '
      [
        $w,
        $p,
        (.current_net_profit // 0),
        (.projected_net_profit // 0),
        (.volume_profit_delta // 0),
        (.projected_unit_profit // 0),
        (.projected_promo_ad_pct // 0),
        (.verdict // "")
      ] | @csv
    ' >> "$tmp_src"
  done
done

mv "$tmp_src" "$src"

# --- 2. Extract Non-Zero Residual Windows ---
{
  printf 'window,platform,volume_profit_delta,all_volume_profit_delta,pct_of_all_delta,channels_sum,residual_gap,residual_pct_of_all\n'
  jq -R -s '
    def w_rank: {"daily": 1, "weekly": 2, "monthly": 3, "yearly": 4}[.] // 99;
    split("\n")
    | map(select(length > 0))
    | .[1:][]
    | split(",")
    | map(gsub("^\"|\"$"; ""))
    | {window: .[0], platform: .[1], delta: (.[4] | tonumber)}
    | group_by(.window)
    | sort_by(.[0].window | w_rank)[]
    | . as $w_rows
    | ($w_rows[0].window) as $win
    | ([$w_rows[] | select(.platform == "all") | .delta][0] // 0) as $all_delta
    | ([$w_rows[] | select(.platform != "all")] | sort_by(-.delta)) as $channels
    | ($channels | map(.delta) | add // 0) as $channels_sum
    | (($all_delta - $channels_sum) * 100 | round / 100) as $residual
    | select($residual != 0)
    | (if $all_delta == 0 then 0 else (($residual / $all_delta) * 10000 | round / 100) end) as $res_pct
    | (
        $channels[]
        | (if $all_delta == 0 then 0 else ((.delta / $all_delta) * 10000 | round / 100) end) as $pct
        | [$win, .platform, .delta, $all_delta, $pct, $channels_sum, $residual, $res_pct] | @csv
      ),
      ([$win, "residual", $residual, $all_delta, $res_pct, $channels_sum, $residual, $res_pct] | @csv)
  ' "$src"
} > "$tmp_out"

if [ "$(wc -l < "$tmp_out")" -le 1 ]; then
  mv "$tmp_out" "$out"
  log "STATUS: CLEAN (0 non-zero residual windows)"
  exit 0
fi

# --- 3. Append Summary Footer Rows ---
jq -R -s '
  split("\n")
  | map(select(length > 0))
  | .[1:][]
  | split(",")
  | map(gsub("^\"|\"$"; ""))
  | {
      window: .[0],
      platform: .[1],
      delta: (.[2] | tonumber),
      all_delta: (.[3] | tonumber),
      channels_sum: (.[5] | tonumber),
      residual: (.[6] | tonumber)
    }
' "$tmp_out" | jq -s -r '
  . as $rows
  | ([$rows[] | select(.platform == "residual")] | (map(.all_delta) | add // 0) * 100 | round / 100) as $tot_all
  | ([$rows[] | select(.platform == "residual")] | (map(.channels_sum) | add // 0) * 100 | round / 100) as $tot_ch
  | ([$rows[] | select(.platform == "residual")] | (map(.residual) | add // 0) * 100 | round / 100) as $tot_res
  | (if $tot_all == 0 then 0 else (($tot_res / $tot_all) * 10000 | round / 100) end) as $tot_pct
  | (if $tot_all == 0 then 0 else (($tot_ch / $tot_all) * 10000 | round / 100) end) as $ch_pct
  | (
      ["swiggy", "zomato"][] as $p
      | ([$rows[] | select(.platform == $p) | .delta] | add // 0) as $p_raw
      | ($p_raw * 100 | round / 100) as $p_delta
      | (if $tot_all == 0 then 0 else (($p_raw / $tot_all) * 10000 | round / 100) end) as $p_pct
      | ["total", "\($p)_total", $p_delta, $tot_all, $p_pct, $tot_ch, $tot_res, $tot_pct] | @csv
    ),
    ["total", "channels_total", $tot_ch, $tot_all, $ch_pct, $tot_ch, $tot_res, $tot_pct] | @csv,
    ["total", "residual_sum", $tot_res, $tot_all, $tot_pct, $tot_ch, $tot_res, $tot_pct] | @csv
' >> "$tmp_out"

mv "$tmp_out" "$out"

# --- 4. Dual Reconciliation Audit, Timestamped Logging & Mismatch Alert ---
audit_status=0
audit_output="$(
  jq -R -s '
    split("\n")
    | map(select(length > 0))
    | .[1:][]
    | split(",")
    | map(gsub("^\"|\"$"; ""))
    | select(.[0] == "total")
    | {
        platform: .[1],
        delta: (.[2] | tonumber),
        all_delta: (.[3] | tonumber)
      }
  ' "$out" | jq -s -r '
    ([.[] | select(.platform == "swiggy_total") | .delta][0] // 0) as $swiggy_tot
    | ([.[] | select(.platform == "zomato_total") | .delta][0] // 0) as $zomato_tot
    | ([.[] | select(.platform == "channels_total") | .delta][0] // 0) as $ch_total
    | ([.[] | select(.platform == "residual_sum") | .delta][0] // 0) as $res_sum
    | ([.[] | select(.platform == "residual_sum") | .all_delta][0] // 0) as $all_total
    | ((($swiggy_tot + $zomato_tot) * 100 | round) / 100) as $channel_sum
    | ((($channel_sum - $ch_total) * 100 | round) / 100) as $ch_diff
    | ((($ch_total + $res_sum) * 100 | round) / 100) as $reconciled
    | ((($reconciled - $all_total) * 100 | round) / 100) as $res_diff
    | (
        ((((($swiggy_tot + $zomato_tot) - $ch_total) | fabs) < 0.005))
        and
        ((((($ch_total + $res_sum) - $all_total) | fabs) < 0.005))
      ) as $ok
    | "swiggy_total=\($swiggy_tot) zomato_total=\($zomato_tot) channels_total=\($ch_total) residual_sum=\($res_sum) all_volume_profit_delta=\($all_total) (ch_sum=\($channel_sum) ch_diff=\($ch_diff) rec_sum=\($reconciled) res_diff=\($res_diff))",
      (if $ok then "STATUS: RECONCILED" else "STATUS: MISMATCH" end),
      (if $ok then "" else halt_error(1) end)
  ' | sed '/^$/d'
)" || audit_status=$?

ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
prefix=""
[ "$DRY_RUN" = true ] && prefix="[DRY-RUN] "
printf '%s\n' "$audit_output" | awk -v ts="$ts" -v p="$prefix" '{ printf "[%s] %s%s\n", ts, p, $0 }' | tee -a "$log_file" >&2

if [ "$audit_status" -ne 0 ]; then
  send_alert "PnL Reconciliation Mismatch ($ANCHOR_DATE)" "outlet=$OUTLET_ID file=$out\n$audit_output"
  exit 1
fi

# --- 5. Aligned Table Preview to Stdout ---
column -t -s ',' "$out"

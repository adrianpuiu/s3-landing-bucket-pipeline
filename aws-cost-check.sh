#!/usr/bin/env bash
# =============================================================================
# AWS COST DEAD-MAN'S SWITCH — daily spend check
# =============================================================================
# The silent-no-show detector, pointed at dollars: runs daily from cron,
# fetches month-to-date spend from the Cost Explorer API, and alerts when
# it crosses the threshold. Exit codes are machine-checkable:
#   0 = under threshold   1 = could not read data   2 = at/above threshold
#
# Effect-verification discipline applies here too: a missing data point is
# an ERROR (exit 1), not a silent pass — expired credentials should never
# look like "no cost".
# =============================================================================
export PATH="/snap/bin:/usr/local/bin:/usr/bin:/bin:${HOME}/.local/bin"

THRESHOLD="${COST_THRESHOLD:-1.00}"
PROFILE="${AWS_PROFILE:-default}"
LOG="${COST_LOG:-./cost-check.log}"

TODAY=$(date +%F)
MONTH_START=$(date +%Y-%m-01)

SPEND=$(aws ce get-cost-and-usage \
    --time-period "Start=${MONTH_START},End=${TODAY}" \
    --granularity MONTHLY --metrics "UnblendedCost" \
    --query 'ResultsByTime[0].Total.UnblendedCost.Amount' \
    --output text --profile "$PROFILE" 2>/dev/null)

log() { echo "$(date -Is) $*" >> "$LOG"; [ -t 1 ] && echo "$*"; }
popup() { command -v notify-send >/dev/null 2>&1 && notify-send -u "$1" "AWS cost check" "$2"; }

if [ -z "$SPEND" ] || [ "$SPEND" = "None" ]; then
    log "ERROR: no cost data (credentials expired? run: aws login --profile $PROFILE)"
    popup critical "AWS cost check FAILED — no data (credentials?)"
    exit 1
fi

log "month-to-date AWS spend: \$${SPEND} (threshold \$${THRESHOLD})"

SPEND_CENTS=$(python3 -c "print(round(float('$SPEND')*100))" 2>/dev/null)
THRESHOLD_CENTS=$(python3 -c "print(round(float('$THRESHOLD')*100))" 2>/dev/null)

if [ -z "$SPEND_CENTS" ] || [ -z "$THRESHOLD_CENTS" ]; then
    log "ERROR: could not compare values (spend='$SPEND')"
    exit 1
fi

if [ "$SPEND_CENTS" -ge "$THRESHOLD_CENTS" ]; then
    log "ALERT: spend at/above threshold — check AWS Settings > Billing"
    popup critical "AWS spend \$${SPEND} ≥ \$${THRESHOLD} — check billing now"
    exit 2
fi

exit 0

# PnL Reconciliation Pipeline

Automated PnL snapshot fetcher, residual gap exporter, dual-identity reconciler, and Slack/email alerter.

## Setup

```bash
cp .env.example .env
chmod 600 .env
# Edit .env with your API_URL, DEFAULT_OUTLET_ID, and optional SLACK_WEBHOOK_URL / ALERT_EMAIL
```

## Usage

```bash
./run_pnl_reconciliation.sh --dry-run            # Safe test run in temp dir (alerts suppressed)
./run_pnl_reconciliation.sh                      # Live run for today
./run_pnl_reconciliation.sh 2026-12-15           # Backfill for a specific date
```

## Production Deployment (Linux / GCP)

```bash
sudo cp deploy/pnl-api.service deploy/pnl-reconciliation.service deploy/pnl-reconciliation.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now pnl-api pnl-reconciliation.timer
```

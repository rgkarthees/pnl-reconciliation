const express = require('express');
const path = require('path');

const app = express();
const PORT = process.env.PORT || 3003;

app.use(express.static(path.join(__dirname, 'public')));
app.use(express.json());

const OUTLETS = [
  { id: 'outlet_chennai_01', name: 'Chennai Central Kitchen' },
  { id: 'outlet_chennai_02', name: 'Siruseri Cloud Kitchen' }
];

const WINDOW_MULTIPLIER = {
  daily: 1,
  weekly: 7,
  monthly: 30,
  yearly: 365
};

const BASE_DATA = {
  swiggy: { orders: 45, aov: 340, cogsPct: 0.34, commPct: 0.24, baseAd: 450, baseDiscPct: 0.08 },
  zomato: { orders: 38, aov: 360, cogsPct: 0.34, commPct: 0.23, baseAd: 400, baseDiscPct: 0.07 }
};

function round2(n) {
  return Math.round(n * 100) / 100;
}

function simulatePlatform(plat, mult, extraDiscountPct, extraAdInr, priceHikePct, extraOrders) {
  const b = BASE_DATA[plat];
  const baseOrders = b.orders * mult;
  const baseRev = baseOrders * b.aov;
  const baseProfit = baseRev * (1 - b.cogsPct - b.commPct - b.baseDiscPct) - (b.baseAd * mult);

  const newOrders = baseOrders + (extraOrders * mult);
  const newAov = b.aov * (1 + priceHikePct / 100);
  const newRev = newOrders * newAov;
  const newDiscPct = b.baseDiscPct + (extraDiscountPct / 100);
  const newAd = (b.baseAd * mult) + extraAdInr;
  const projProfit = newRev * (1 - b.cogsPct - b.commPct - newDiscPct) - newAd;

  const delta = projProfit - baseProfit;
  const unitProfit = newOrders > 0 ? projProfit / newOrders : 0;
  const promoAdPct = newRev > 0 ? (((newRev * newDiscPct) + newAd) / newRev) * 100 : 0;

  return {
    current_net_profit: round2(baseProfit),
    projected_net_profit: round2(projProfit),
    volume_profit_delta: round2(delta),
    projected_unit_profit: round2(unitProfit),
    projected_promo_ad_pct: round2(promoAdPct),
    verdict: delta >= 0 ? 'PROFITABLE' : 'MARGIN_DILUTIVE'
  };
}

app.get('/api/outlets', (req, res) => {
  res.json({ outlets: OUTLETS });
});

app.get('/api/snapshot', (req, res) => {
  const outletId = req.query.outlet_id || OUTLETS[0].id;
  const platform = (req.query.platform || 'all').toLowerCase();
  const win = (req.query.window || 'daily').toLowerCase();
  const anchorDate = req.query.anchor_date || new Date().toISOString().slice(0, 10);
  const extraDiscountPct = Number(req.query.extra_discount_pct ?? 10);
  const extraAdInr = Number(req.query.extra_ad_inr ?? 2000);
  const priceHikePct = Number(req.query.price_hike_pct ?? 25);
  const extraOrders = Number(req.query.extra_orders ?? 15);

  const mult = WINDOW_MULTIPLIER[win] || 1;

  if (platform === 'swiggy' || platform === 'zomato') {
    const data = simulatePlatform(platform, mult, extraDiscountPct, extraAdInr, priceHikePct, extraOrders);
    return res.json({ outlet_id: outletId, platform, window: win, anchor_date: anchorDate, ...data });
  }

  const sw = simulatePlatform('swiggy', mult, extraDiscountPct, extraAdInr / 2, priceHikePct, extraOrders / 2);
  const zm = simulatePlatform('zomato', mult, extraDiscountPct, extraAdInr / 2, priceHikePct, extraOrders / 2);

  const currentNet = round2(sw.current_net_profit + zm.current_net_profit);
  const projNet = round2(sw.projected_net_profit + zm.projected_net_profit);
  const delta = round2(projNet - currentNet);

  res.json({
    outlet_id: outletId,
    platform: 'all',
    window: win,
    anchor_date: anchorDate,
    current_net_profit: currentNet,
    projected_net_profit: projNet,
    volume_profit_delta: delta,
    projected_unit_profit: round2((sw.projected_unit_profit + zm.projected_unit_profit) / 2),
    projected_promo_ad_pct: round2((sw.projected_promo_ad_pct + zm.projected_promo_ad_pct) / 2),
    verdict: delta >= 0 ? 'PROFITABLE' : 'MARGIN_DILUTIVE'
  });
});

app.listen(PORT, () => {
  console.log(`PnL App running on http://localhost:${PORT}`);
});

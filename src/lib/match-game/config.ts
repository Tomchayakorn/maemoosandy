/**
 * "จับคู่ภาพเหมือน" — client-safe constants. The database is the source of truth (migrations 0022 / 0026: match_flip, match_tier_total); a
 * unit test pins the numbers in the SQL to this file.
 *
 * Rules: 12 face-down cards (6 pairs), 20 coins a round, up to 12 turns (a turn = 2 cards). Each pair found pays 5 at once. 3 rounds per
 * Bangkok calendar day. What finding all six adds depends on the rules version of the round (a round keeps the version it started with):
 *   version 1 — +15 (45 at most)
 *   version 2 — the rest of a ladder by turns used, so the round totals 500 / 150 / 80 / 45 / 40 / 35 / 30 for 6 … 12 turns (new rounds)
 * Economics of version 2 (computed over every strategy): a player with perfect memory averages ≈ 48.7 coins per 20-coin round (≈ 244%),
 * one who remembers the last 4 cards ≈ 45.6, pure luck ≈ 6.6. The 500 needs 6 turns without a miss: about 1 round in 10,400.
 */
export const PAIRS = 6;
export const CARDS = PAIRS * 2;
export const COST = 20;
export const MAX_TURNS = 12;
export const PAIR_REWARD = 5;
/** Version 1: the extra for a cleared board. */
export const CLEAR_BONUS = 15;
export const DAILY_ROUNDS = 3;

export type RulesVersion = 1 | 2;
export const LATEST_RULES: RulesVersion = 2;
/** Version 2: total coins of a cleared board by the number of turns used (6 turns = no miss at all). */
export const TIER_TOTALS: Readonly<Record<number, number>> = { 6: 500, 7: 150, 8: 80, 9: 45, 10: 40, 11: 35, 12: 30 };

/** What finding the sixth pair adds on top of the pair rewards, after `turns` turns. */
export function clearBonus(turns: number, version: RulesVersion = LATEST_RULES): number {
  if (version === 1) return CLEAR_BONUS;
  const total = TIER_TOTALS[turns];
  return total === undefined ? 0 : total - PAIRS * PAIR_REWARD;
}

/** The most one round of this version can pay. */
export function maxPayout(version: RulesVersion = LATEST_RULES): number {
  return PAIRS * PAIR_REWARD + clearBonus(PAIRS, version);
}

/** The fewest turns in which a round could still be cleared (every remaining turn a match); null once that is no longer possible. */
export function fastestClear(turnsUsed: number, pairs: number): number | null {
  const turns = turnsUsed + (PAIRS - pairs);
  return pairs < PAIRS && turns <= MAX_TURNS ? turns : null;
}

/** How long two cards that do not match stay face up before they turn back. */
export const REVEAL_MS = 1000;

/** The six auspicious symbols; the number in the layout is the index here. */
export const SYMBOLS = ["ดอกบัวมงคล", "จันทร์เสี้ยว", "ดาวแปดแฉก", "ลูกแก้วทำนาย", "เทียนนำโชค", "ระฆังมงคล"] as const;

/** Coins a round has paid with `pairs` pairs found after `turns` turns. */
export function payoutFor(pairs: number, turns: number = MAX_TURNS, version: RulesVersion = LATEST_RULES): number {
  const p = Math.min(Math.max(Math.floor(pairs), 0), PAIRS);
  return p * PAIR_REWARD + (p === PAIRS ? clearBonus(turns, version) : 0);
}

export const roundsLeft = (roundsToday: number) => Math.max(0, DAILY_ROUNDS - roundsToday);

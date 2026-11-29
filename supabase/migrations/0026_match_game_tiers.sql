-- "จับคู่ภาพเหมือน" reward ladder up to 500 coins. Run once in the Supabase SQL editor (after 0022; safe to run again).
-- If 0022 is ever run again, run this file again afterwards (0022 replaces match_view / match_flip with the old versions).
--
-- Rules for rounds started by match_start_v2 (rules_version = 2):
--   * Each pair still pays 5 at once. Finding all 6 pays the REST of the ladder in the same step, so the round's total is, by turns used:
--       6 -> 500 · 7 -> 150 · 8 -> 80 · 9 -> 45 · 10 -> 40 · 11 -> 35 · 12 -> 30   (6 turns = no miss at all)
--     A round that runs out of turns keeps 5 per pair found (25 at most).
-- Rounds already running keep the old rules (version 1: +5 a pair, +15 for the board, 45 at most) until they end.
-- Unchanged: 20 coins a round, 12 turns, 3 rounds per Bangkok day (both versions count), the hidden layout, the step guard, the ledger
-- reasons (match_bet / match_win / match_bonus) and match_start. Nothing else is touched.
-- The numbers below are pinned to src/lib/match-game/config.ts by a unit test.

alter table public.match_game_rounds add column if not exists rules_version smallint not null default 1;
alter table public.match_game_rounds drop constraint if exists match_game_rounds_payout_check;
alter table public.match_game_rounds drop constraint if exists match_game_rounds_rules_check;
alter table public.match_game_rounds add constraint match_game_rounds_rules_check
  check (rules_version in (1, 2) and payout between 0 and (case when rules_version = 2 then 500 else 45 end));

-- total coins of a round that found all six pairs in p_turns turns; null for an impossible number of turns
create or replace function public.match_tier_total(p_turns integer)
returns integer
language sql
immutable
set search_path = ''
as $$
  select case p_turns
           when 6 then 500
           when 7 then 150
           when 8 then 80
           when 9 then 45
           when 10 then 40
           when 11 then 35
           when 12 then 30
         end;
$$;

-- -----------------------------------------------------------------------------
-- match_view: as in 0022, plus the round's rules version
-- -----------------------------------------------------------------------------
create or replace function public.match_view(p_round_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'round_id', r.id,
    'status', r.status,
    'rules_version', r.rules_version,
    'turns_used', r.turns_used,
    'pairs', r.pairs,
    'payout', r.payout,
    'step', r.turns_used * 2 + (case when r.first_pick is null then 0 else 1 end),
    'matched', coalesce((
        select jsonb_agg(jsonb_build_object('position', g.i, 'symbol', r.layout[g.i + 1]) order by g.i)
        from generate_series(0, 11) as g(i)
        where (r.matched & (1 << g.i)) <> 0), '[]'::jsonb),
    'open', case when r.first_pick is null then null
                 else jsonb_build_object('position', r.first_pick, 'symbol', r.layout[r.first_pick + 1]) end,
    'layout', case when r.status = 'finished' then to_jsonb(r.layout) else null end,
    'balance', (select w.balance from public.wallets w where w.user_id = r.user_id),
    'rounds_today', (select count(*) from public.match_game_rounds d where d.user_id = r.user_id and d.play_date = public.bangkok_today())
  )
  from public.match_game_rounds r
  where r.id = p_round_id;
$$;

-- -----------------------------------------------------------------------------
-- match_start_v2: exactly match_start (same checks, daily limit and charge) and mark the new round version 2, in one transaction
-- -----------------------------------------------------------------------------
create or replace function public.match_start_v2(p_user_id uuid, p_layout integer[])
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_round uuid;
begin
  v_round := (public.match_start(p_user_id, p_layout) ->> 'round_id')::uuid;
  update public.match_game_rounds set rules_version = 2 where id = v_round;
  return public.match_view(v_round);
end;
$$;

-- -----------------------------------------------------------------------------
-- match_flip: as in 0022; only the clear bonus now depends on the round's version
-- -----------------------------------------------------------------------------
create or replace function public.match_flip(p_user_id uuid, p_round_id uuid, p_position integer, p_step integer)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_r       public.match_game_rounds%rowtype;
  v_symbol  integer;
  v_first   integer;
  v_match   boolean;
  v_matched integer;
  v_pairs   integer;
  v_turns   integer;
  v_pair    integer := 0;
  v_bonus   integer := 0;
  v_done    boolean;
begin
  select * into v_r from public.match_game_rounds where id = p_round_id and user_id = p_user_id for update;
  if not found then raise exception 'ROUND_NOT_FOUND'; end if;
  if v_r.status <> 'active' then raise exception 'ROUND_NOT_ACTIVE'; end if;
  if p_position is null or p_position not between 0 and 11 then raise exception 'INVALID_CARD'; end if;
  if p_step is distinct from (v_r.turns_used * 2 + (case when v_r.first_pick is null then 0 else 1 end)) then
    raise exception 'STALE_ROUND_STATE';
  end if;
  if (v_r.matched & (1 << p_position)) <> 0 then raise exception 'CARD_ALREADY_MATCHED'; end if;
  if v_r.first_pick is not null and v_r.first_pick = p_position then raise exception 'CARD_ALREADY_OPEN'; end if;

  v_symbol := v_r.layout[p_position + 1];

  if v_r.first_pick is null then
    update public.match_game_rounds set first_pick = p_position where id = v_r.id;
    return public.match_view(v_r.id)
      || jsonb_build_object('flip', jsonb_build_object('position', p_position, 'symbol', v_symbol, 'second', false));
  end if;

  v_first   := v_r.first_pick;
  v_match   := v_r.layout[v_first + 1] = v_symbol;
  v_turns   := v_r.turns_used + 1;
  v_matched := v_r.matched;
  v_pairs   := v_r.pairs;
  if v_match then
    v_matched := v_matched | (1 << v_first) | (1 << p_position);
    v_pairs := v_pairs + 1;
    v_pair := public.match_pair_reward();
    if v_pairs = 6 then
      -- version 2: the ladder's total for the turns used, minus what the six pairs have already paid (0 at 12 turns); version 1: +15
      v_bonus := case when v_r.rules_version = 2
                      then public.match_tier_total(v_turns) - 6 * public.match_pair_reward()
                      else public.match_clear_bonus() end;
    end if;
  end if;
  v_done := v_pairs = 6 or v_turns >= public.match_max_turns();

  if v_pair > 0 then
    perform 1 from public.wallets where user_id = p_user_id for update;
    if not found then raise exception 'WALLET_NOT_FOUND'; end if;
    update public.wallets set balance = balance + v_pair + v_bonus where user_id = p_user_id;
    insert into public.wallet_ledger (user_id, reason, coins_delta, ref_id) values (p_user_id, 'match_win', v_pair, v_r.id);
    if v_bonus > 0 then
      insert into public.wallet_ledger (user_id, reason, coins_delta, ref_id) values (p_user_id, 'match_bonus', v_bonus, v_r.id);
    end if;
  end if;

  update public.match_game_rounds
     set first_pick = null, turns_used = v_turns, matched = v_matched, pairs = v_pairs, payout = payout + v_pair + v_bonus,
         status = case when v_done then 'finished' else 'active' end,
         finished_at = case when v_done then now() else null end
   where id = v_r.id;

  return public.match_view(v_r.id) || jsonb_build_object('flip', jsonb_build_object(
    'position', p_position, 'symbol', v_symbol, 'second', true,
    'first_position', v_first, 'first_symbol', v_r.layout[v_first + 1],
    'match', v_match, 'pair_reward', v_pair, 'bonus', v_bonus));
end;
$$;

revoke all on function public.match_tier_total(integer) from public, anon, authenticated;
revoke all on function public.match_view(uuid) from public, anon, authenticated;
revoke all on function public.match_start_v2(uuid, integer[]) from public, anon, authenticated;
revoke all on function public.match_flip(uuid, uuid, integer, integer) from public, anon, authenticated;
grant execute on function public.match_tier_total(integer) to service_role;
grant execute on function public.match_view(uuid) to service_role;
grant execute on function public.match_start_v2(uuid, integer[]) to service_role;
grant execute on function public.match_flip(uuid, uuid, integer, integer) to service_role;

notify pgrst, 'reload schema';
